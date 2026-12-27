# uv run --python 3.12 --with pgserver --with "psycopg[binary]" python local_test.py schema.sql
import hashlib, sys, tempfile, uuid, pgserver, psycopg

server = pgserver.get_server(tempfile.mkdtemp(), cleanup_mode="delete")
db = psycopg.connect(server.get_uri(), autocommit=True)
db.execute("""
create role anon; create role authenticated;
create schema auth; create schema storage; create schema extensions;
create table auth.users(id uuid primary key);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true),'')::uuid $$;
create function extensions.gen_random_bytes(n int) returns bytea language sql volatile as
  $$ select substr(decode(md5(random()::text)||md5(random()::text),'hex'),1,n) $$;
create table storage.buckets(id text primary key, name text, public bool, file_size_limit int, allowed_mime_types text[]);
create table storage.objects(bucket_id text, name text, metadata jsonb, unique(bucket_id,name));
create function storage.foldername(name text) returns text[] language sql immutable as $$ select (string_to_array(name,'/'))[1:array_length(string_to_array(name,'/'),1)-1] $$;
alter table storage.objects enable row level security;
grant usage on schema public, auth, storage, extensions to anon, authenticated;
grant select, insert, update, delete on storage.objects to authenticated, anon;
alter default privileges in schema public grant all on tables to anon, authenticated;
alter default privileges in schema public grant execute on functions to anon, authenticated;
""")
db.execute(open(sys.argv[1]).read())
if len(sys.argv) > 2:
    db.execute(open(sys.argv[2]).read())
failures = 0

def user():
    u = str(uuid.uuid4())
    db.execute("insert into auth.users values (%s)", [u])
    return u

def run(u, sql, args=(), role="authenticated"):
    db.execute("select set_config('test.uid', %s, false)", [u or ""])
    db.execute(f"set role {role}")
    try:
        cur = db.execute(sql, args)
        return cur.fetchall() if cur.description else cur.rowcount
    except psycopg.Error as e:
        return "ERR " + e.sqlstate
    finally:
        db.execute("reset role")

def rpc(u, call, *args, role="authenticated"):
    r = run(u, f"select public.{call}", args, role)
    return r if isinstance(r, str) else r[0][0]

def check(label, ok, detail=""):
    global failures
    failures += not ok
    print(("PASS " if ok else "FAIL ") + label + ("" if ok else f"  {detail}"))

h = lambda s: hashlib.sha256(s.encode()).hexdigest()
a, b, c = user(), user(), user()
st = lambda r: r.get("status") if isinstance(r, dict) else r
owner_sql = open(sys.argv[1].replace("schema.sql", "owner_code.sql")).read()
def owner_code():
    return db.execute(owner_sql).fetchone()[0]
check("no couple yet", st(rpc(a, "pull()")) == "not_member")
make = lambda u, key, code: st(rpc(u, "create_couple(%s,%s)", h(key), code))
check("no owner code, no first seat", make(c, "x", "") == "not_owner")
stale = owner_code(); fresh = owner_code()
check("only the newest owner code", make(c, "x", stale) == "not_owner")
db.execute("update public.owner_codes set expires_at = now() - interval '1 second'")
check("expired owner code", make(c, "x", fresh) == "not_owner")
for _ in range(5): make(c, "x", "0000")
check("owner code guessing locks", make(c, "x", "0000") == "locked")
check("owner codes hidden", run(a, "select * from public.owner_codes") == "ERR 42501")
check("client cannot add owner code", run(a, "insert into public.owner_codes values ('x', now())") == "ERR 42501")
real = owner_code()
check("create", make(a, "ka", real.lower()) == "ok")
check("create again is idempotent", make(a, "ka", "") == "ok")
check("owner code used up", db.execute("select count(*) from public.owner_codes").fetchone()[0] == 0)
check("second couple refused", make(c, "x", owner_code()) == "exists")
code = rpc(a, "create_invite()")["code"]
check("code shape", len(code) == 8, code)
check("own code", st(rpc(a, "redeem(%s,%s)", code, h("ka"))) == "own_code")
check("join", st(rpc(b, "redeem(%s,%s)", code.lower(), h("kb"))) == "ok")
check("single use", st(rpc(c, "redeem(%s,%s)", code, h("c"))) == "invalid")
for _ in range(5): rpc(c, "redeem(%s,%s)", "AAAAAAAA", h("c"))
check("locks", st(rpc(c, "redeem(%s,%s)", "AAAAAAAA", h("c"))) == "locked")

p, sha = str(uuid.uuid4()), h("photo")
claim = lambda u, i, s, year=2026: rpc(u, "claim_photo(%s,%s,%s,%s,%s,%s)", i, year, "", s, 100, 1.7e9)
r = claim(a, p, sha); check("claim", st(r) == "ok" and r["uploaded"] is False, r)
couple = rpc(a, "pull()")["couple"]; name = f"{couple}/{p}.jpg"
ins = "insert into storage.objects values ('memories', %s, '{\"size\": 100}')"
count = "select count(*) from storage.objects where name = %s"
check("outsider cannot upload", run(c, ins, [name]) == "ERR 42501")
check("mark before upload", st(rpc(a, "mark_uploaded(%s)", p)) == "missing")
check("member uploads", run(a, ins, [name]) == 1)
check("mark", st(rpc(a, "mark_uploaded(%s)", p)) == "ok")
check("partner reads", run(b, count, [name]) == [(1,)])
check("outsider reads nothing", run(c, count, [name]) == [(0,)])
check("member rows", len(run(b, "select id from public.photos")) == 1)
check("outsider rows", run(c, "select id from public.photos") == [])
for t in ("members", "invites", "attempts", "couples"):
    check(f"{t} hidden", run(a, f"select * from public.{t}") == "ERR 42501")
check("no direct insert", run(a, "insert into public.years values (%s,2000,'x')", [couple]) == "ERR 42501")
check("no direct update", run(a, "update public.photos set deleted_at = null") == "ERR 42501")
check("helper hidden", run(c, "select public.too_many('x')") == "ERR 42501")
check("anon cannot call", rpc(None, "pull()", role="anon") == "ERR 42501")
check("outsider pull", st(rpc(c, "pull()")) == "not_member")
check("outsider delete", st(rpc(c, "delete_photo(%s,%s)", p, 2026)) == "not_member")
twin = str(uuid.uuid4())
check("same picture one row", claim(b, twin, sha)["id"] == p)
check("aliases hidden", run(a, "select * from public.aliases") == "ERR 42501")
check("live file cannot be removed", run(b, "delete from storage.objects where name = %s", [name]) == 0)
check("title", st(rpc(b, "set_title(%s,%s)", 2026, "함께")) == "ok" and rpc(a, "pull()")["years"][0]["title"] == "함께")
check("seed keeps chosen title", st(rpc(a, "seed_year(%s,%s,%s)", 2026, "다른", p)) == "ok")
pulled = rpc(a, "pull()")
check("seed fills cover only", pulled["years"][0] == {"year": 2026, "title": "함께", "cover": p}, pulled["years"])
check("title waits", st(rpc(a, "set_title(%s,%s)", 1999, "x")) == "pending")
check("cover waits", st(rpc(a, "set_cover(%s,%s)", 2026, str(uuid.uuid4()))) == "pending")
q = str(uuid.uuid4()); claim(a, q, h("q"))
legacy_order = "set_order(%s,%s::uuid[])"
guarded_order = "set_order_if_current(%s,%s::uuid[],%s::uuid[])"
check("order through guarded RPC", st(rpc(a, guarded_order, 2026, [p, q], [q, p])) == "ok"
      and [x["id"] for x in rpc(a, "pull()")["photos"]] == [q, p])
check("internal order helper denied to anon", rpc(None, legacy_order, 2026, [p, q], role="anon") == "ERR 42501")
check("internal order helper denied to member", rpc(a, legacy_order, 2026, [p, q]) == "ERR 42501")
check("internal order helper denied to outsider", rpc(c, legacy_order, 2026, [p, q]) == "ERR 42501")
check("guarded order denied to outsider", st(rpc(c, guarded_order, 2026, [q, p], [p, q])) == "not_member")
check("guarded order denied to anon", rpc(None, guarded_order, 2026, [q, p], [p, q], role="anon") == "ERR 42501")
check("guarded order rejects incomplete list", st(rpc(a, guarded_order, 2026, [q, p], [q])) == "invalid")
check("guarded order rejects duplicate", st(rpc(a, guarded_order, 2026, [q, p], [q, q])) == "invalid")
check("guarded order accepts current snapshot", st(rpc(a, guarded_order, 2026, [q, p], [p, q])) == "ok")
check("late legacy request cannot overwrite guarded order", rpc(b, legacy_order, 2026, [q, p]) == "ERR 42501"
      and [x["id"] for x in rpc(a, "pull()")["photos"]] == [p, q])
check("lost order reply cannot apply twice", st(rpc(a, guarded_order, 2026, [q, p], [p, q])) == "conflict"
      and [x["id"] for x in rpc(a, "pull()")["photos"]] == [p, q])
check("stale device cannot undo partner order", st(rpc(b, guarded_order, 2026, [q, p], [q, p])) == "conflict"
      and [x["id"] for x in rpc(a, "pull()")["photos"]] == [p, q])
# The answer to the twin's claim was lost, then the user removed it.
check("delete by the requested id", st(rpc(b, "delete_photo(%s,%s)", twin, 2026)) == "ok"
      and next(x for x in rpc(a, "pull()")["photos"] if x["id"] == p)["deleted"])
check("twin claim stays deleted", st(claim(b, twin, sha)) == "deleted")
check("delete", st(rpc(b, "delete_photo(%s,%s)", p, 2026)) == "ok")
check("deleted stays deleted", st(claim(a, p, sha)) == "deleted")
early = str(uuid.uuid4()); rpc(a, "delete_photo(%s,%s)", early, 2026)
check("delete before claim holds", st(claim(a, early, h("late"))) == "deleted")
check("upload after delete refused", run(a, ins, [f"{couple}/{early}.jpg"]) == "ERR 42501")
check("outsider cannot remove", run(c, "delete from storage.objects where name = %s", [name]) == 0)
check("reclaim", run(a, "delete from storage.objects where name = %s", [name]) == 1)
stale_code = rpc(a, "create_invite()")["code"]
d = user()
check("recover", st(rpc(d, "recover(%s,%s)", "kb", h("kd"))) == "ok")
check("used key dead", st(rpc(b, "recover(%s,%s)", "kb", h("kb"))) == "invalid")
check("old session out", st(rpc(b, "pull()")) == "not_member")
check("earlier invite revoked by recovery", st(rpc(b, "redeem(%s,%s)", stale_code, h("kb2"))) == "invalid")
code = rpc(a, "create_invite()")["code"]; e = user()
check("replace partner", st(rpc(e, "redeem(%s,%s)", code, h("ke"))) == "ok" and st(rpc(d, "pull()")) == "not_member")
check("replaced key dead", st(rpc(d, "recover(%s,%s)", "kd", h("kd"))) == "invalid")
db.execute("delete from auth.users where id = %s", [a])
check("removing a user keeps the seat", st(rpc(user(), "recover(%s,%s)", "ka", h("ka2"))) == "ok")
db.execute("insert into storage.objects values ('memories','x/big', '{\"size\": 943718400}')")
m = user(); code = rpc(e, "create_invite()")["code"]; rpc(m, "redeem(%s,%s)", code, h("m"))
check("full", st(claim(m, str(uuid.uuid4()), h("z"))) == "full")
# A year emptied and filled again keeps waiting for its new title until a photo is really there.
old = str(uuid.uuid4())
db.execute("delete from storage.objects where name = 'x/big'")
claim(e, old, h("old"), 2001)
rpc(e, "set_title(%s,%s)", 2001, "old title")
rpc(e, "delete_photo(%s,%s)", old, 2001)
check("seed waits for a live photo", st(rpc(e, "seed_year(%s,%s,%s)", 2001, "new", None)) == "pending")
check("title of an emptied year waits", st(rpc(e, "set_title(%s,%s)", 2001, "newer")) == "pending")

# All writes queued behind a seat change must check the membership after the lock.
import threading
def check_replaced(label, call, *args):
    old_device = db.execute("select user_id::text from public.members where slot = 2").fetchone()[0]
    replacement = user()
    answer = []
    with psycopg.connect(server.get_uri()) as mover:
        mover.execute("select 1 from public.couples for update")
        mover.execute("update public.members set user_id = %s where user_id = %s", [replacement, old_device])
        asking = threading.Thread(target=lambda: answer.append(rpc(old_device, call, *args)))
        asking.start()
        asking.join(0.2)
        waiting = asking.is_alive()
    asking.join(10)
    check(label, waiting and answer and st(answer[0]) == "not_member", answer)

check_replaced("no code for a device replaced meanwhile", "create_invite()")
check_replaced("no claim after replacement", "claim_photo(%s,%s,%s,%s,%s,%s)",
               str(uuid.uuid4()), 2026, "", h("late claim"), 100, 1.7e9)
check_replaced("no deletion after replacement", "delete_photo(%s,%s)", q, 2026)
check("the photo survived replacement", db.execute("select deleted_at from public.photos where id = %s", [q]).fetchone()[0] is None)
check_replaced("no title change after replacement", "set_title(%s,%s)", 2026, "late title")
check_replaced("no cover change after replacement", "set_cover(%s,%s)", 2026, q)
check("no direct order change after replacement", rpc(b, legacy_order, 2026, [q]) == "ERR 42501")
check_replaced("no guarded order change after replacement", guarded_order, 2026, [q], [q])
check_replaced("no seed after replacement", "seed_year(%s,%s,%s)", 2026, "late seed", q)
check_replaced("no upload confirmation after replacement", "mark_uploaded(%s)", q)
print(f"{failures} failure(s)")
sys.exit(bool(failures))
