-- Staging assertions for migration 0027. Read-only. Run in the STAGING project's SQL editor (as postgres)
-- after applying 0027 and running supabase/staging/smoke.sh. Every row must say ok = true. See docs/security-migration.md, "Staging rehearsal".
--
-- Before running: replace the three placeholder lines below (smoke_uploader, smoke_objects, staging_ref) with
-- the three "for checks.sql:" lines smoke.sh printed: the smoke account's id, the exact names of the 10 objects
-- it stored, and this staging project's ref (STAGING_PROJECT_REF).

with smoke_uploader(id) as (values (null::uuid)),
smoke_objects(name) as (values (null::text)),
staging_ref(ref) as (values (null::text)),
smoke as (
    select s.name, o.id, kova_private.storage_owner(to_jsonb(o)) as stored_owner, u.object_id as quota_object, u.owner_id as quota_owner
      from smoke_objects s
      left join storage.objects o on o.bucket_id = 'feedback-screenshots' and o.name = s.name
      left join kova_private.screenshot_uploads u on u.object_id = o.id
     where s.name is not null
),
smoke_quota as (
    select u.object_id as id from kova_private.screenshot_uploads u
     where u.owner_id = (select id from smoke_uploader) and u.uploaded_at > now() - interval '1 hour'
),
granted as (
    select r.role, p.oid::regprocedure::text as routine from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     cross join (values ('anon'), ('authenticated')) r(role)
     where n.nspname in ('public', 'kova_private', 'kova_policy') and has_function_privilege(r.role, p.oid, 'execute')
       and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
),
expected as (
    select r.role, to_regprocedure(g.sig)::text as routine from kova_private.api_grants() g
     cross join (values ('anon'), ('authenticated')) r(role)
     where to_regprocedure(g.sig) is not null and r.role = any(string_to_array(replace(g.grantees, ' ', ''), ','))
),
grant_diff as (
    (select '+ ' || role || ' ' || routine as d from granted except select '+ ' || role || ' ' || routine from expected)
    union all
    (select '- ' || role || ' ' || routine from expected except select '- ' || role || ' ' || routine from granted)
),
checks(name, ok, detail) as (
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
    -- The smoke run's uploads, one by one: each stored with the smoke account as uploader and charged to that
    -- account in the quota table. A stored object without its quota row fails.
    select 'the smoke uploader id is filled in at the top', (select id from smoke_uploader) is not null, null
    union all
    select 'ten distinct smoke object names are filled in',
           (select count(*) from smoke) = 10 and (select count(distinct name) from smoke) = 10,
           (select count(*) || ' pasted, ' || count(distinct name) || ' distinct' from smoke)
    union all
    select 'every smoke object is stored', not exists (select 1 from smoke where id is null),
           (select string_agg(name, ', ') from smoke where id is null)
    union all
    select 'every smoke upload records the smoke account as uploader',
           not exists (select 1 from smoke where stored_owner is distinct from (select id::text from smoke_uploader)),
           (select string_agg(name || ' → ' || coalesce(stored_owner, 'none'), ', ') from smoke
             where stored_owner is distinct from (select id::text from smoke_uploader))
    union all
    select 'every smoke upload has its quota row, charged to the smoke account',
           not exists (select 1 from smoke where quota_object is null or quota_owner is distinct from (select id from smoke_uploader)),
           (select string_agg(name || ' → ' || coalesce(quota_owner::text, 'no quota row'), ', ') from smoke
             where quota_object is null or quota_owner is distinct from (select id from smoke_uploader))
    union all
    -- Both directions, by object id: the account's quota rows in the last hour are exactly the smoke objects.
    select 'the smoke account''s last-hour quota rows are exactly the smoke objects (both ways)',
           not exists ((select id from smoke_quota except select id from smoke where id is not null)
                           union all (select id from smoke where id is not null except select id from smoke_quota)),
           (select string_agg(d, ', ') from (
               (select 'extra quota row ' || id::text as d from (select id from smoke_quota except select id from smoke where id is not null) x)
               union all (select 'no quota row for ' || id::text from (select id from smoke where id is not null except select id from smoke_quota) y)) z)
    union all
    select 'the smoke account was held to 10 uploads an hour',
           (select count(*) from kova_private.screenshot_uploads where owner_id = (select id from smoke_uploader)
                                                              and uploaded_at > now() - interval '1 hour') <= 10, null
    union all
    -- request.headers provenance: the smoke script's forged cf-connecting-ip produced no new per-IP key.
    select 'the IP header is configured', coalesce((select value from kova_private.settings where key = 'ip_header') in ('cf-connecting-ip', 'x-real-ip'), false),
           (select value from kova_private.settings where key = 'ip_header')
    union all
    -- A reviewed signature that does not resolve here (renamed, dropped or a changed argument list) is
    -- reported by name rather than silently left out of the comparison below. 0028's heatmap and hourly check-in may be
    -- absent only while 0028 itself is (its table missing): a rehearsal of 0027 alone.
    select 'every reviewed API signature exists', not exists (select 1 from kova_private.api_grants() g where to_regprocedure(g.sig) is null
                   and not (g.sig in ('public.admin_usage_heatmap(integer,text)', 'public.report_client_hour(uuid,text,text,text,text,text,text[],integer)') and to_regclass('kova_private.app_client_hours') is null)),
           (select string_agg(g.sig, ', ') from kova_private.api_grants() g where to_regprocedure(g.sig) is null
                   and not (g.sig in ('public.admin_usage_heatmap(integer,text)', 'public.report_client_hour(uuid,text,text,text,text,text,text[],integer)') and to_regclass('kova_private.app_client_hours') is null))
    union all
    select 'nothing in the API schemas is waiting for review', not exists (select 1 from kova_private.unreviewed_routines()),
           (select string_agg(routine, ', ') from kova_private.unreviewed_routines())
    union all
    -- Effective EXECUTE (direct, through PUBLIC or role membership) for anon and authenticated equals
    -- api_grants() exactly: nothing extra (+), nothing missing (-).
    select 'API roles execute exactly the reviewed signatures', not exists (select 1 from grant_diff),
           (select string_agg(d, ', ' order by d) from grant_diff)
    union all
    select 'kova_policy is not an exposed API schema',
           coalesce(current_setting('pgrst.db_schemas', true), '') !~ 'kova_policy'
           and not exists (select 1 from pg_db_role_setting s, unnest(s.setconfig) c where c ~ '^pgrst\.db_schemas=.*kova_policy'),
           coalesce(current_setting('pgrst.db_schemas', true), '(not set here; check Settings → API → Exposed schemas)')
    union all
    select 'two-factor approvals are confirmed while it is required',
           coalesce((select value from kova_private.settings where key = 'require_admin_mfa') is distinct from 'true'
                    or not exists (select 1 from kova_private.admin_mfa_approvals where confirmed_at is null), false),
           (select string_agg(user_id::text, ', ') from kova_private.admin_mfa_approvals where confirmed_at is null)
    union all
    -- 0027 has no default digest URL: staging must name its own function (this project's ref, as smoke.sh
    -- printed it), never production's or another project's.
    select 'the digest posts to this staging project, not production',
           coalesce((select ref from staging_ref) ~ '^[a-z0-9]{20}$' and (select ref from staging_ref) <> 'fbumdslhguoytlhlrkyr'
                    and kova_private.digest_url() = 'https://' || (select ref from staging_ref) || '.supabase.co/functions/v1/tower-digest', false),
           coalesce(kova_private.digest_url(), 'digest_url is not set') || ' (this project: ' || coalesce((select ref from staging_ref), 'staging_ref placeholder not replaced') || ')'
    union all
    -- The smoke script refuses any project without this marker. It must exist here and nowhere else.
    select 'this project is marked as staging',
           coalesce((select value #>> '{}' from public.app_config where key = 'kova_environment') = 'staging', false),
           coalesce((select value::text from public.app_config where key = 'kova_environment'), 'no kova_environment row')
)
select name, ok, detail from checks order by ok, name;
