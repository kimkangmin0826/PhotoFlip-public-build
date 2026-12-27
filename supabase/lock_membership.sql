-- For a project already using the original schema.sql. Retains the existing grants.
begin;

create or replace function public.redeem(p_code text, p_hash text) returns jsonb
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

create or replace function public.claim_photo(p_id uuid, p_year int, p_title text, p_sha text, p_size int, p_registered double precision)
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

create or replace function public.mark_uploaded(p_id uuid) returns jsonb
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

create or replace function public.delete_photo(p_id uuid, p_year int) returns jsonb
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

create or replace function public.set_title(p_year int, p_title text) returns jsonb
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

create or replace function public.set_cover(p_year int, p_id uuid) returns jsonb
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

create or replace function public.seed_year(p_year int, p_title text, p_cover uuid) returns jsonb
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
create or replace function public.set_order(p_year int, p_ids uuid[]) returns jsonb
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
revoke execute on function public.set_order(int, uuid[]) from public, anon, authenticated;
revoke execute on function public.set_order_if_current(int, uuid[], uuid[]) from public, anon, authenticated;
grant execute on function public.set_order_if_current(int, uuid[], uuid[]) to authenticated;

commit;
