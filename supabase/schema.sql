-- PhotoFlip couple sharing. Applied once to the dedicated project `photoflip`.
-- Clients never write tables: every change goes through a SECURITY DEFINER function that
-- answers with a status instead of raising, so that failed attempts stay recorded.

create table public.couples (
    id uuid primary key default gen_random_uuid(),
    -- One couple per project: a stranger holding the public app key cannot open a second one.
    singleton boolean not null default true unique check (singleton),
    created_at timestamptz not null default now()
);

create table public.members (
    couple_id uuid not null references public.couples on delete cascade,
    slot smallint not null check (slot in (1, 2)),
    user_id uuid unique references auth.users on delete set null,
    recovery_hash text not null,
    primary key (couple_id, slot)
);

create table public.invites (
    code_hash text primary key,
    couple_id uuid not null references public.couples on delete cascade,
    slot smallint not null check (slot in (1, 2)),
    expires_at timestamptz not null,
    used_at timestamptz
);

-- Only someone with the dashboard can open the first seat: the owner runs owner_code.sql there.
create table public.owner_codes (
    code_hash text primary key,
    expires_at timestamptz not null
);

create table public.attempts (
    user_id uuid not null,
    kind text not null,
    at timestamptz not null default now()
);
create index on public.attempts (at);

create table public.years (
    couple_id uuid not null references public.couples on delete cascade,
    year int not null check (year between 1900 and 2200),
    title text not null check (char_length(title) between 1 and 200),
    cover_id uuid,
    primary key (couple_id, year)
);

create table public.photos (
    id uuid primary key,
    couple_id uuid not null references public.couples on delete cascade,
    year int not null,
    position double precision not null,
    content_sha256 text not null check (content_sha256 ~ '^[0-9a-f]{64}$'),
    size_bytes int not null check (size_bytes between 1 and 5242880),
    registered_at timestamptz not null default now(),
    uploaded_at timestamptz,
    deleted_at timestamptz
);
create unique index photos_live_content on public.photos (couple_id, year, content_sha256) where deleted_at is null;

-- The id a device asked for when the album already had the picture, so that its deletion finds it
-- even if the answer never arrived.
create table public.aliases (
    id uuid primary key,
    couple_id uuid not null references public.couples on delete cascade,
    photo_id uuid not null
);

alter table public.couples enable row level security;
alter table public.members enable row level security;
alter table public.invites enable row level security;
alter table public.attempts enable row level security;
alter table public.owner_codes enable row level security;
alter table public.years enable row level security;
alter table public.photos enable row level security;
alter table public.aliases enable row level security;
revoke all on public.couples, public.members, public.invites, public.attempts, public.owner_codes,
    public.years, public.photos, public.aliases from anon, authenticated;

create function public.my_couple() returns uuid
language sql stable security definer set search_path = '' as $$
    select couple_id from public.members where user_id = auth.uid()
$$;

grant select on public.years, public.photos to authenticated;
create policy years_member on public.years for select to authenticated using (couple_id = public.my_couple());
create policy photos_member on public.photos for select to authenticated using (couple_id = public.my_couple());

create function public.hash_text(value text) returns text
language sql immutable set search_path = '' as $$
    select encode(sha256(convert_to(value, 'UTF8')), 'hex')
$$;

-- Records nothing once locked, so a flood cannot grow the table.
create function public.too_many(p_kind text) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
    -- Parallel requests from one account queue up here, so they cannot all see the same count.
    perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
    delete from public.attempts where at < now() - interval '10 minutes';
    return (select count(*) from public.attempts where user_id = auth.uid() and kind = p_kind) >= 5;
end $$;

create function public.create_couple(p_hash text, p_code text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_couple uuid := public.my_couple(); v_code text;
begin
    if auth.uid() is null or p_hash is null or p_hash !~ '^[0-9a-f]{64}$' then return jsonb_build_object('status', 'invalid'); end if;
    if v_couple is not null then
        update public.members set recovery_hash = p_hash where user_id = auth.uid();
        return jsonb_build_object('status', 'ok');
    end if;
    if exists (select 1 from public.couples) then return jsonb_build_object('status', 'exists'); end if;
    if public.too_many('create') then return jsonb_build_object('status', 'locked'); end if;
    v_code := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
    delete from public.owner_codes where code_hash = public.hash_text(v_code) and expires_at > now();
    if not found then
        insert into public.attempts (user_id, kind) values (auth.uid(), 'create');
        return jsonb_build_object('status', 'not_owner');
    end if;
    insert into public.couples default values on conflict (singleton) do nothing returning id into v_couple;
    if v_couple is null then return jsonb_build_object('status', 'exists'); end if;
    insert into public.members (couple_id, slot, user_id, recovery_hash) values (v_couple, 1, auth.uid(), p_hash);
    return jsonb_build_object('status', 'ok');
end $$;

-- The code is for the other side only: a first join, or replacing the partner's lost device.
create function public.create_invite() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
    alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    v_couple uuid; v_slot smallint; v_code text := ''; v_bytes bytea; i int;
begin
    -- Locked first: a device that is being replaced must not get a code after it lost the seat.
    perform 1 from public.couples for update;
    select couple_id, slot into v_couple, v_slot from public.members where user_id = auth.uid();
    if v_couple is null then return jsonb_build_object('status', 'not_member'); end if;
    v_bytes := extensions.gen_random_bytes(8);
    for i in 0..7 loop
        v_code := v_code || substr(alphabet, get_byte(v_bytes, i) % 32 + 1, 1);
    end loop;
    delete from public.invites where couple_id = v_couple;
    insert into public.invites (code_hash, couple_id, slot, expires_at)
        values (public.hash_text(v_code), v_couple, 3 - v_slot, now() + interval '10 minutes');
    return jsonb_build_object('status', 'ok', 'code', v_code);
end $$;

create function public.redeem(p_code text, p_hash text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_invite public.invites; v_mine uuid; v_slot smallint; v_code text;
begin
    if auth.uid() is null or p_hash is null or p_hash !~ '^[0-9a-f]{64}$' then return jsonb_build_object('status', 'invalid'); end if;
    if public.too_many('redeem') then return jsonb_build_object('status', 'locked'); end if;
    v_code := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
    -- Every join and replacement is serialised on the one couple row.
    perform 1 from public.couples for update;
    v_mine := public.my_couple();
    select * into v_invite from public.invites where code_hash = public.hash_text(v_code);
    if v_mine is not null then
        select slot into v_slot from public.members where user_id = auth.uid();
        if v_invite.code_hash is not null and v_invite.used_at is null and v_invite.slot <> v_slot then
            return jsonb_build_object('status', 'own_code');
        end if;
        -- A retry after a lost answer.
        update public.members set recovery_hash = p_hash where user_id = auth.uid();
        return jsonb_build_object('status', 'ok');
    end if;
    if v_invite.code_hash is null or v_invite.used_at is not null or v_invite.expires_at <= now() then
        insert into public.attempts (user_id, kind) values (auth.uid(), 'redeem');
        return jsonb_build_object('status', 'invalid');
    end if;
    insert into public.members (couple_id, slot, user_id, recovery_hash)
        values (v_invite.couple_id, v_invite.slot, auth.uid(), p_hash)
        on conflict (couple_id, slot) do update set user_id = excluded.user_id, recovery_hash = excluded.recovery_hash;
    update public.invites set used_at = now() where code_hash = v_invite.code_hash;
    return jsonb_build_object('status', 'ok');
end $$;

-- No limit shared between accounts: strangers must not be able to lock the couple out.
-- The seat takes the calling device's own key, so the key that was used stops working on any other device.
create function public.recover(p_key text, p_hash text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_member public.members;
begin
    if auth.uid() is null or p_hash is null or p_hash !~ '^[0-9a-f]{64}$' then return jsonb_build_object('status', 'invalid'); end if;
    if public.too_many('recover') then return jsonb_build_object('status', 'locked'); end if;
    perform 1 from public.couples for update;
    select * into v_member from public.members where recovery_hash = public.hash_text(coalesce(p_key, ''));
    if v_member.couple_id is null then
        insert into public.attempts (user_id, kind) values (auth.uid(), 'recover');
        return jsonb_build_object('status', 'invalid');
    end if;
    if v_member.user_id is distinct from auth.uid() then
        if public.my_couple() is not null then return jsonb_build_object('status', 'own_code'); end if;
    end if;
    update public.members set user_id = auth.uid(), recovery_hash = p_hash
        where couple_id = v_member.couple_id and slot = v_member.slot;
    -- A code made before the seat moved must not move it again.
    delete from public.invites where couple_id = v_member.couple_id;
    return jsonb_build_object('status', 'ok');
end $$;

create function public.claim_photo(p_id uuid, p_year int, p_title text, p_sha text, p_size int, p_registered double precision)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_couple uuid; v_row public.photos; v_used bigint; v_title text;
begin
    -- Check the seat after any in-progress replacement has committed.
    perform 1 from public.couples for update;
    v_couple := public.my_couple();
    if v_couple is null then return jsonb_build_object('status', 'not_member'); end if;
    select * into v_row from public.photos where id = p_id;
    if v_row.id is not null then
        if v_row.couple_id <> v_couple then return jsonb_build_object('status', 'invalid'); end if;
        if v_row.deleted_at is not null then return jsonb_build_object('status', 'deleted'); end if;
        return jsonb_build_object('status', 'ok', 'id', v_row.id, 'uploaded', v_row.uploaded_at is not null);
    end if;
    select p.* into v_row from public.aliases a join public.photos p on p.id = a.photo_id
        where a.id = p_id and a.couple_id = v_couple;
    if v_row.id is not null then
        if v_row.deleted_at is not null then return jsonb_build_object('status', 'deleted'); end if;
        return jsonb_build_object('status', 'ok', 'id', v_row.id, 'uploaded', v_row.uploaded_at is not null);
    end if;
    select * into v_row from public.photos
        where couple_id = v_couple and year = p_year and content_sha256 = p_sha and deleted_at is null;
    if v_row.id is not null then
        insert into public.aliases (id, couple_id, photo_id) values (p_id, v_couple, v_row.id)
            on conflict (id) do nothing;
        return jsonb_build_object('status', 'ok', 'id', v_row.id, 'uploaded', v_row.uploaded_at is not null);
    end if;
    -- Real bytes in the bucket, not what clients reported.
    select coalesce(sum((metadata ->> 'size')::bigint), 0) into v_used from storage.objects where bucket_id = 'memories';
    if v_used + p_size > 900 * 1024 * 1024 or pg_database_size(current_database()) > 450 * 1024 * 1024 then
        return jsonb_build_object('status', 'full');
    end if;
    v_title := coalesce(nullif(left(btrim(p_title), 200), ''), format('우리의 %s년', p_year));
    -- A year whose photos are all gone starts over with the new title.
    insert into public.years (couple_id, year, title) values (v_couple, p_year, v_title)
        on conflict (couple_id, year) do update set title = excluded.title, cover_id = null
        where not exists (select 1 from public.photos p
                          where p.couple_id = v_couple and p.year = p_year and p.deleted_at is null);
    insert into public.photos (id, couple_id, year, position, content_sha256, size_bytes, registered_at)
        values (p_id, v_couple, p_year,
                coalesce((select max(position) from public.photos where couple_id = v_couple and year = p_year), 0) + 1,
                p_sha, p_size, coalesce(to_timestamp(p_registered), now()));
    return jsonb_build_object('status', 'ok', 'id', p_id, 'uploaded', false);
end $$;

create function public.mark_uploaded(p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_couple uuid; v_row public.photos;
begin
    -- Check the seat after any in-progress replacement has committed.
    perform 1 from public.couples for update;
    v_couple := public.my_couple();
    if v_couple is null then return jsonb_build_object('status', 'not_member'); end if;
    select * into v_row from public.photos where id = p_id and couple_id = v_couple for update;
    if v_row.id is null or v_row.deleted_at is not null then return jsonb_build_object('status', 'deleted'); end if;
    if not exists (select 1 from storage.objects
                   where bucket_id = 'memories' and name = v_couple::text || '/' || p_id::text || '.jpg') then
        return jsonb_build_object('status', 'missing');
    end if;
    update public.photos set uploaded_at = coalesce(uploaded_at, now()) where id = p_id;
    return jsonb_build_object('status', 'ok');
end $$;

-- There is no way back: nothing ever clears deleted_at.
-- The mark is written even for an unknown id, so a claim still on its way cannot bring the photo back.
create function public.delete_photo(p_id uuid, p_year int) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_couple uuid;
begin
    -- Check the seat after any in-progress replacement has committed.
    perform 1 from public.couples for update;
    v_couple := public.my_couple();
    if v_couple is null then return jsonb_build_object('status', 'not_member'); end if;
    insert into public.photos as p (id, couple_id, year, position, content_sha256, size_bytes, deleted_at)
        values (p_id, v_couple, p_year, 0, repeat('0', 64), 1, now())
        on conflict (id) do update set deleted_at = coalesce(p.deleted_at, now()) where p.couple_id = v_couple;
    update public.photos set deleted_at = coalesce(deleted_at, now()) where couple_id = v_couple
        and id = (select photo_id from public.aliases where id = p_id and couple_id = v_couple);
    update public.years set cover_id = null where couple_id = v_couple
        and (cover_id = p_id or cover_id = (select photo_id from public.aliases where id = p_id and couple_id = v_couple));
    return jsonb_build_object('status', 'ok');
end $$;

create function public.set_title(p_year int, p_title text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_couple uuid;
begin
    -- Check the seat after any in-progress replacement has committed.
    perform 1 from public.couples for update;
    v_couple := public.my_couple();
    if v_couple is null then return jsonb_build_object('status', 'not_member'); end if;
    -- The next photo of an emptied year resets its title, so a change waits for one.
    update public.years set title = left(btrim(p_title), 200)
        where couple_id = v_couple and year = p_year and btrim(p_title) <> ''
        and exists (select 1 from public.photos where couple_id = v_couple and year = p_year and deleted_at is null);
    -- 'pending' keeps the change on the device until the photos it belongs to have arrived.
    if not found and btrim(p_title) <> '' then return jsonb_build_object('status', 'pending'); end if;
    return jsonb_build_object('status', 'ok');
end $$;

create function public.set_cover(p_year int, p_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_couple uuid;
begin
    -- Check the seat after any in-progress replacement has committed.
    perform 1 from public.couples for update;
    v_couple := public.my_couple();
    if v_couple is null then return jsonb_build_object('status', 'not_member'); end if;
    if not exists (select 1 from public.photos where id = p_id) then return jsonb_build_object('status', 'pending'); end if;
    update public.years set cover_id = p_id where couple_id = v_couple and year = p_year
        and exists (select 1 from public.photos where id = p_id and couple_id = v_couple
                    and year = p_year and deleted_at is null);
    return jsonb_build_object('status', 'ok');
end $$;

-- What a device had before it connected: fills only what nobody has chosen yet.
create function public.seed_year(p_year int, p_title text, p_cover uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_couple uuid;
begin
    -- Check the seat after any in-progress replacement has committed.
    perform 1 from public.couples for update;
    v_couple := public.my_couple();
    if v_couple is null then return jsonb_build_object('status', 'not_member'); end if;
    -- A year whose photos are all gone still has its old title until a new photo arrives.
    if not exists (select 1 from public.photos where couple_id = v_couple and year = p_year and deleted_at is null)
       or (p_cover is not null and not exists (select 1 from public.photos where id = p_cover)) then
        return jsonb_build_object('status', 'pending');
    end if;
    update public.years set title = left(btrim(p_title), 200)
        where couple_id = v_couple and year = p_year and title = format('우리의 %s년', p_year) and btrim(p_title) <> '';
    update public.years set cover_id = p_cover where couple_id = v_couple and year = p_year and cover_id is null
        and exists (select 1 from public.photos where id = p_cover and couple_id = v_couple
                    and year = p_year and deleted_at is null);
    return jsonb_build_object('status', 'ok');
end $$;

-- Internal helper. Only set_order_if_current is callable by app clients.
create function public.set_order(p_year int, p_ids uuid[]) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_couple uuid; v_count int := coalesce(array_length(p_ids, 1), 0);
begin
    -- Check the seat after any in-progress replacement has committed.
    perform 1 from public.couples for update;
    v_couple := public.my_couple();
    if v_couple is null then return jsonb_build_object('status', 'not_member'); end if;
    update public.photos set position = coalesce(array_position(p_ids, id)::double precision, v_count + position)
        where couple_id = v_couple and year = p_year and deleted_at is null;
    if exists (select 1 from unnest(p_ids) as listed where not exists (select 1 from public.photos where id = listed)) then
        return jsonb_build_object('status', 'pending');
    end if;
    return jsonb_build_object('status', 'ok');
end $$;

-- Compare the complete live order under the same lock as claims, deletes and seat changes.
create or replace function public.set_order_if_current(p_year int, p_expected uuid[], p_ids uuid[]) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_couple uuid; v_current uuid[];
begin
    perform 1 from public.couples for update;
    v_couple := public.my_couple();
    if v_couple is null then return jsonb_build_object('status', 'not_member'); end if;
    select coalesce(array_agg(id order by position, id), array[]::uuid[]) into v_current
        from public.photos where couple_id = v_couple and year = p_year and deleted_at is null;
    if v_current is distinct from p_expected then return jsonb_build_object('status', 'conflict'); end if;
    if p_ids is null or cardinality(p_ids) <> cardinality(v_current)
        or not (p_ids @> v_current and v_current @> p_ids) then
        return jsonb_build_object('status', 'invalid');
    end if;
    if p_ids = v_current then return jsonb_build_object('status', 'ok'); end if;
    return public.set_order(p_year, p_ids);
end $$;

-- One jsonb value: a consistent snapshot that the REST row limit cannot cut short.
create function public.pull() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_couple uuid; v_slot smallint;
begin
    select couple_id, slot into v_couple, v_slot from public.members where user_id = auth.uid();
    if v_couple is null then return jsonb_build_object('status', 'not_member'); end if;
    return jsonb_build_object(
        'status', 'ok',
        'couple', v_couple,
        'partner', exists (select 1 from public.members where couple_id = v_couple and slot <> v_slot),
        'years', coalesce((select jsonb_agg(jsonb_build_object('year', year, 'title', title, 'cover', cover_id))
                           from public.years where couple_id = v_couple), '[]'::jsonb),
        'photos', coalesce((select jsonb_agg(jsonb_build_object(
                                'id', p.id, 'year', p.year, 'position', p.position,
                                'registered', extract(epoch from p.registered_at),
                                'uploaded', p.uploaded_at is not null,
                                'deleted', p.deleted_at is not null,
                                'stored', o.name is not null) order by p.position, p.id)
                            from public.photos p
                            left join storage.objects o
                              on o.bucket_id = 'memories' and o.name = v_couple::text || '/' || p.id::text || '.jpg'
                            where p.couple_id = v_couple), '[]'::jsonb));
end $$;

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function
    public.my_couple(), public.create_couple(text, text), public.create_invite(), public.redeem(text, text),
    public.recover(text, text), public.claim_photo(uuid, int, text, text, int, double precision),
    public.mark_uploaded(uuid), public.delete_photo(uuid, int), public.set_title(int, text),
    public.set_cover(int, uuid), public.seed_year(int, text, uuid),
    public.set_order_if_current(int, uuid[], uuid[]), public.pull()
    to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values ('memories', 'memories', false, 5242880, array['image/jpeg']);

create policy memories_read on storage.objects for select to authenticated
    using (bucket_id = 'memories' and (storage.foldername(name))[1] = public.my_couple()::text);
create policy memories_add on storage.objects for insert to authenticated
    with check (bucket_id = 'memories' and exists (
        select 1 from public.photos p where p.couple_id = public.my_couple() and p.deleted_at is null
        and storage.objects.name = p.couple_id::text || '/' || p.id::text || '.jpg'));
create policy memories_remove on storage.objects for delete to authenticated
    using (bucket_id = 'memories' and exists (
        select 1 from public.photos p where p.couple_id = public.my_couple() and p.deleted_at is not null
        and storage.objects.name = p.couple_id::text || '/' || p.id::text || '.jpg'));
