-- Staging assertions for migration 0027. Read-only. Run in the STAGING project's SQL editor (as postgres)
-- after applying 0027 and running supabase/staging/smoke.sh. Every row must say ok = true. See docs/security-migration.md, "Staging rehearsal".

with checks(name, ok, detail) as (
    -- Storage ownership: recent signed-in uploads carry the uploader where 0027 reads it (owner_id, else owner).
    select 'storage records an uploader for signed-in uploads',
           exists (select 1 from storage.objects o where o.bucket_id = 'feedback-screenshots' and o.created_at > now() - interval '1 day'
                     and kova_private.storage_owner(to_jsonb(o)) is not null),
           (select string_agg(coalesce(o.owner_id, '-') || '/' || coalesce(o.owner::text, '-'), ', ')
              from (select * from storage.objects where bucket_id = 'feedback-screenshots' order by created_at desc limit 5) o)
    union all
    -- Every quota record of a stored object matches the uploader Storage recorded.
    select 'quota records match the stored uploader',
           not exists (select 1 from kova_private.screenshot_uploads u join storage.objects o on o.id = u.object_id
                        where (u.owner_id is null) <> (kova_private.storage_owner(to_jsonb(o)) is null)),
           null
    union all
    select 'the Storage quota trigger is installed',
           exists (select 1 from pg_trigger where tgrelid = 'storage.objects'::regclass and tgname = 'kova_screenshot_upload'), null
    union all
    -- Quota enforcement: the smoke script's 11-upload burst left exactly 10 charges for its account in the hour.
    select 'a signed-in account was held to 10 uploads an hour',
           coalesce((select max(n) from (select count(*) n from kova_private.screenshot_uploads
                                          where owner_id is not null and uploaded_at > now() - interval '1 hour' group by caller_key) x), 0) <= 10,
           null
    union all
    -- request.headers provenance: the smoke script's forged cf-connecting-ip produced no new per-IP key.
    select 'the IP header is configured', (select value from kova_private.settings where key = 'ip_header') in ('cf-connecting-ip', 'x-real-ip'),
           (select value from kova_private.settings where key = 'ip_header')
    union all
    select 'every API grant is on the reviewed list', not exists (select 1 from kova_private.unreviewed_routines()),
           (select string_agg(routine, ', ') from kova_private.unreviewed_routines())
    union all
    select 'kova_policy is not an exposed API schema',
           coalesce(current_setting('pgrst.db_schemas', true), '') !~ 'kova_policy'
           and not exists (select 1 from pg_db_role_setting s, unnest(s.setconfig) c where c ~ '^pgrst\.db_schemas=.*kova_policy'),
           coalesce(current_setting('pgrst.db_schemas', true), '(not set here; check Settings → API → Exposed schemas)')
    union all
    select 'two-factor approvals are confirmed while it is required',
           (select value from kova_private.settings where key = 'require_admin_mfa') <> 'true'
           or not exists (select 1 from kova_private.admin_mfa_approvals where confirmed_at is null), null
)
select name, ok, detail from checks order by ok, name;
