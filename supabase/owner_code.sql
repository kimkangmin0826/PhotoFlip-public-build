-- Run by the owner in the SQL Editor just before making the couple. Shows a code that works once, for one hour.
with code as (select upper(encode(extensions.gen_random_bytes(8), 'hex')) as value),
     cleared as (delete from public.owner_codes),
     saved as (insert into public.owner_codes select public.hash_text(value), now() + interval '1 hour' from code)
select value as "앱에 입력할 소유자 코드" from code;
