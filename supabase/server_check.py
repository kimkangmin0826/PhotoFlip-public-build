"""Access rules against the real project. Run only while no couple exists; reset afterwards (README)."""
import hashlib, json, secrets, sys, urllib.error, urllib.request, uuid

URL = "https://uvjgxhqxkkyxetxwoqrr.supabase.co"
KEY = "sb_publishable_3teWJq4qcRMBxAuMQ4Dx1w_uh78RNIK"
JPEG = bytes.fromhex("ffd8ffe000104a46494600010100000100010000ffd9")
failures = []


def call(path, token=None, body=None, method="POST", raw=None):
    headers = {"apikey": KEY, "Content-Type": "image/jpeg" if raw else "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    data = raw if raw else (json.dumps(body).encode() if body is not None else None)
    request = urllib.request.Request(f"{URL}/{path}", data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(request, timeout=30) as answer:
            code, content = answer.status, answer.read()
    except urllib.error.HTTPError as error:
        code, content = error.code, error.read()
    try:
        return code, json.loads(content)
    except ValueError:
        return code, content


def rpc(name, token, **values):
    return call(f"rest/v1/rpc/{name}", token, values)[1]


def check(label, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + label + ("" if ok else f"  {detail}"))
    if not ok:
        failures.append(label)


def signup():
    code, body = call("auth/v1/signup", body={})
    assert code == 200, f"anonymous sign-in failed (enable it in the dashboard): {code} {body}"
    return body["access_token"]


def main():
    a, b, c = signup(), signup(), signup()
    key_a, key_b = secrets.token_hex(32), secrets.token_hex(32)
    digest = lambda text: hashlib.sha256(text.encode()).hexdigest()

    if len(sys.argv) != 2:
        sys.exit("usage: server_check.py <owner code from owner_code.sql>")
    check("stranger cannot take the first seat",
          rpc("create_couple", c, p_hash=digest("x"), p_code="")["status"] in ("not_owner", "exists"))
    first = rpc("create_couple", a, p_hash=digest(key_a), p_code=sys.argv[1])
    assert first.get("status") == "ok", f"a couple already exists, not touching it: {first}"
    check("second couple refused", rpc("create_couple", c, p_hash=digest("x"), p_code="")["status"] == "exists")
    code = rpc("create_invite", a)["code"]
    check("own code refused", rpc("redeem", a, p_code=code, p_hash=digest(key_a))["status"] == "own_code")
    check("partner joins", rpc("redeem", b, p_code=code.lower(), p_hash=digest(key_b))["status"] == "ok")
    check("code single use", rpc("redeem", c, p_code=code, p_hash=digest("c"))["status"] == "invalid")
    for _ in range(5):
        rpc("redeem", c, p_code="AAAAAAAA", p_hash=digest("c"))
    check("guessing locks", rpc("redeem", c, p_code="AAAAAAAA", p_hash=digest("c"))["status"] == "locked")

    photo = str(uuid.uuid4())
    sha = digest("photo")
    claim = rpc("claim_photo", a, p_id=photo, p_year=2026, p_title="t", p_sha=sha, p_size=len(JPEG), p_registered=1.7e9)
    check("claim", claim["status"] == "ok" and claim["uploaded"] is False, claim)
    couple = rpc("pull", a)["couple"]
    path = f"storage/v1/object/memories/{couple}/{photo}.jpg"
    read = f"storage/v1/object/authenticated/memories/{couple}/{photo}.jpg"
    check("outsider cannot upload", call(path, c, raw=JPEG)[0] >= 400)
    check("mark before upload", rpc("mark_uploaded", a, p_id=photo)["status"] == "missing")
    status, body = call(path, a, raw=JPEG)
    check("member uploads", status == 200, body)
    print("     duplicate upload answers", call(path, a, raw=JPEG)[0])
    check("mark after upload", rpc("mark_uploaded", a, p_id=photo)["status"] == "ok")
    check("partner reads", call(read, b, method="GET")[0] == 200)
    check("outsider cannot read", call(read, c, method="GET")[0] >= 400)
    check("no login cannot read", call(read, method="GET")[0] >= 400)
    check("outsider sees no rows", call("rest/v1/photos?select=id", c, method="GET")[1] == [])
    for table in ("members", "invites", "attempts", "couples"):
        check(f"{table} hidden", call(f"rest/v1/{table}?select=*", a, method="GET")[0] >= 400)
    check("no direct insert", call("rest/v1/photos", a, {"id": str(uuid.uuid4())})[0] >= 400)
    check("outsider pull", rpc("pull", c)["status"] == "not_member")
    check("outsider delete", rpc("delete_photo", c, p_id=photo, p_year=2026)["status"] == "not_member")
    check("helper hidden", call("rest/v1/rpc/too_many", c, {"p_kind": "x"})[0] >= 400)
    again = rpc("claim_photo", b, p_id=str(uuid.uuid4()), p_year=2026, p_title="t", p_sha=sha,
                p_size=len(JPEG), p_registered=1.7e9)
    check("same picture one row", again["id"] == photo, again)

    bucket = "storage/v1/object/memories"
    prefixes = {"prefixes": [f"{couple}/{photo}.jpg"]}
    call(bucket, b, prefixes, "DELETE")
    check("live file cannot be removed", call(read, a, method="GET")[0] == 200)
    check("partner deletes", rpc("delete_photo", b, p_id=photo, p_year=2026)["status"] == "ok")
    early = str(uuid.uuid4())
    rpc("delete_photo", a, p_id=early, p_year=2026)
    late = rpc("claim_photo", a, p_id=early, p_year=2026, p_title="t", p_sha=digest("late"), p_size=len(JPEG),
               p_registered=1.7e9)
    check("delete before claim holds", late["status"] == "deleted", late)
    check("cover waits for its photo", rpc("set_cover", a, p_year=2026, p_id=str(uuid.uuid4()))["status"] == "pending")
    check("title waits for its year", rpc("set_title", a, p_year=1999, p_title="x")["status"] == "pending")
    revived = rpc("claim_photo", a, p_id=photo, p_year=2026, p_title="t", p_sha=sha, p_size=len(JPEG), p_registered=1.7e9)
    check("deleted stays deleted", revived["status"] == "deleted", revived)
    call(bucket, c, prefixes, "DELETE")
    stored = lambda: next(row for row in rpc("pull", a)["photos"] if row["id"] == photo)["stored"]
    check("outsider cannot remove", stored() is True)
    call(bucket, a, prefixes, "DELETE")
    check("storage reclaimed", stored() is False)
    check("upload after delete refused", call(path, a, raw=JPEG)[0] >= 400)

    d = signup()
    key_d = secrets.token_hex(32)
    check("recovery key takes the seat back", rpc("recover", d, p_key=key_b, p_hash=digest(key_d))["status"] == "ok")
    check("used recovery key dead", rpc("recover", b, p_key=key_b, p_hash=digest(key_b))["status"] == "invalid")
    check("replaced session is out", rpc("pull", b)["status"] == "not_member")
    replacement = rpc("create_invite", a)["code"]
    e = signup()
    check("partner replaced", rpc("redeem", e, p_code=replacement, p_hash=digest("e"))["status"] == "ok")
    check("replaced recovery key dead", rpc("recover", d, p_key=key_d, p_hash=digest(key_d))["status"] == "invalid")
    print(f"\n{len(failures)} failure(s)")
    raise SystemExit(1 if failures else 0)


if __name__ == "__main__":
    main()
