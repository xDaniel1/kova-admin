-- Tests for migration 0027 (security hardening). Run by supabase/tests/run.sh against a throwaway local
-- Postgres with supabase/tests/stubs.sql standing in for Supabase. Everything happens in one transaction
-- that is rolled back, so the file can run again (e.g. after the rollback and a re-apply).
-- Callers are simulated with SET ROLE plus request.jwt.claims / request.headers, as PostgREST sets them.
\set ON_ERROR_STOP 1
\o /dev/null
begin;

create schema test;
grant usage on schema test to anon, authenticated, service_role;
create table test.results (n serial primary key, ok boolean not null, msg text not null);
grant all on test.results to anon, authenticated, service_role;
grant usage on sequence test.results_n_seq to anon, authenticated, service_role;

-- Act as someone: 'postgres' (the owner), 'anon', 'service', or a user id (authenticated).
-- An aal2 session records the factor that made it (default: the account's oldest verified factor), as Supabase does.
create function test.as_(who text, aal text default 'aal1', ip text default '203.0.113.9', factor uuid default null) returns void language plpgsql as $$
begin
    execute 'reset role';
    perform set_config('request.headers', json_build_object('cf-connecting-ip', ip)::text, true);
    if who = 'postgres' then
        perform set_config('request.jwt.claims', '', true);
    elsif who = 'anon' then
        perform set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
        execute 'set local role anon';
    elsif who = 'service' then
        perform set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
        execute 'set local role service_role';
    else
        insert into auth.sessions (id, user_id, aal, factor_id)
        values (md5(who || ':session')::uuid, who::uuid, aal,
                case when aal = 'aal2' then coalesce(factor, (select f.id from auth.mfa_factors f where f.user_id = who::uuid and f.status = 'verified' order by f.created_at, f.id limit 1)) end)
        on conflict (id) do update set aal = excluded.aal, factor_id = excluded.factor_id;
        perform set_config('request.jwt.claims', json_build_object('sub', who, 'role', 'authenticated', 'aal', aal, 'session_id', md5(who || ':session')::uuid)::text, true);
        execute 'set local role authenticated';
    end if;
end $$;
create function test.ok(cond boolean, msg text) returns void language plpgsql as $$
begin
    insert into test.results (ok, msg) values (coalesce(cond, false), msg);
    if not coalesce(cond, false) then raise warning 'FAIL: %', msg; end if;
end $$;
create function test.err(sql text, state text, msg text) returns void language plpgsql as $$
begin
    execute sql;
    perform test.ok(false, msg || ' (expected ' || state || ', no error)');
exception when others then
    perform test.ok(sqlstate = state, msg || case when sqlstate = state then '' else ' (expected ' || state || ', got ' || sqlstate || ': ' || sqlerrm || ')' end);
end $$;
create function test.count(sql text) returns bigint language plpgsql as $$
declare n bigint; begin execute 'select count(*) from (' || sql || ') x' into n; return n; end $$;
grant execute on all functions in schema test to anon, authenticated, service_role;

-- People. a1 owner, a2 editor, a3 viewer; b1..b4 ordinary drivers (a few days old), b5 brand new, b6 blocked.
insert into auth.users (id, email, phone, created_at) values
    ('00000000-0000-0000-0000-0000000000a1', 'owner@kova.test', null, now() - interval '30 days'),
    ('00000000-0000-0000-0000-0000000000a2', 'editor@kova.test', null, now() - interval '30 days'),
    ('00000000-0000-0000-0000-0000000000a3', 'viewer@kova.test', null, now() - interval '30 days'),
    ('00000000-0000-0000-0000-0000000000b1', 'alice@example.com', '+15550001', now() - interval '3 days'),
    ('00000000-0000-0000-0000-0000000000b2', 'bob@example.com', null, now() - interval '3 days'),
    ('00000000-0000-0000-0000-0000000000b3', 'carol@example.com', null, now() - interval '3 days'),
    ('00000000-0000-0000-0000-0000000000b4', 'dave@example.com', null, now() - interval '3 days'),
    ('00000000-0000-0000-0000-0000000000b5', 'newbie@example.com', null, now() - interval '1 hour'),
    ('00000000-0000-0000-0000-0000000000b6', 'blocked@example.com', null, now() - interval '3 days');
insert into public.admin_users (user_id, role) values
    ('00000000-0000-0000-0000-0000000000a1', 'owner'), ('00000000-0000-0000-0000-0000000000a2', 'editor'),
    ('00000000-0000-0000-0000-0000000000a3', 'viewer');
insert into public.blocked_reporters (user_id, reason) values ('00000000-0000-0000-0000-0000000000b6', 'test');
insert into public.sync_snapshots (user_id, favorites, recents) values ('00000000-0000-0000-0000-0000000000b1', '[{"title":"Home"}]', '[]');

-- =====================================================================================================
-- 0. Existing data (fixtures/before_0027.sql)
-- =====================================================================================================
select test.ok((select details ->> 'email' from public.admin_audit_log where target_id = '00000000-0000-0000-0000-0000000000e9') = 'g•••@example.org',
               'old audit rows have their e-mail masked');
select test.ok(exists (select 1 from public.push_subscriptions where endpoint like '%legacy-ok')
               and not exists (select 1 from public.push_subscriptions where endpoint like '%legacy-bad-host' or endpoint like '%legacy-orphan'),
               'push devices on unknown hosts or without admin access are removed, others kept');
select test.ok(exists (select 1 from public.feedback where id = 'dddddddd-0000-0000-0000-000000000001' and screenshot_path = 'Legacy-Name.JPG'),
               'existing feedback is kept even when its screenshot name predates the rule');

select test.ok((select value from kova_private.settings where key = 'ip_header') = 'none', 'per-IP limits are off until the owner checks the header');
update kova_private.settings set value = 'cf-connecting-ip' where key = 'ip_header';

-- =====================================================================================================
-- 1. Traffic reports
-- =====================================================================================================
select test.as_('anon');
select test.ok(test.count('select * from public.traffic_reports') = 0, 'anon reads no reports');
select test.err($$insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 1, 1)$$, '42501', 'anon cannot file a report');
select test.err($$select * from kova_private.traffic_reports$$, '42501', 'anon has no access to kova_private');

select test.as_('00000000-0000-0000-0000-0000000000b1');
insert into public.traffic_reports (id, user_id, kind, latitude, longitude, created_at)
values ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-0000000000b1', 'Hazard', 38.9, -77.0, now() + interval '3 days');
select test.ok(not exists (select 1 from public.traffic_reports where id = '11111111-1111-1111-1111-111111111111'), 'client-supplied report id is ignored');
select test.ok((select count(*) = 1 and bool_and(created_at <= now() + interval '1 second') and bool_and(user_id = '00000000-0000-0000-0000-0000000000b1')
                from public.traffic_reports), 'report gets server time and the caller as reporter');
select test.err($$insert into public.traffic_reports (user_id, kind, latitude, longitude) values ('00000000-0000-0000-0000-0000000000b2', 'Hazard', 1, 1)$$, '42501', 'cannot file as someone else');
select test.err($$insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 'NaN', 1)$$, '22023', 'non-finite latitude refused');
select test.err($$insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 91, 1)$$, '22023', 'out-of-range latitude refused');
select test.err($$select * from kova_private.traffic_reports$$, '42501', 'signed-in user has no access to kova_private');
select test.err($$update public.traffic_reports set kind = 'x'$$, '42501', 'reports cannot be updated');

select test.as_('00000000-0000-0000-0000-0000000000b6');
select test.err($$insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 1, 1)$$, '42501', 'blocked reporter cannot file');

select test.as_('00000000-0000-0000-0000-0000000000b2');
select test.ok((select count(*) = 1 and bool_and(user_id = '00000000-0000-0000-0000-000000000000') from public.traffic_reports), 'others see the report with the reporter hidden');
delete from public.traffic_reports;
select test.as_('postgres');
select test.ok((select count(*) from kova_private.traffic_reports where id <> 'dddddddd-0000-0000-0000-00000000f001') = 1, 'a stranger cannot delete someone else''s report');

-- Older and hidden reports.
insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at) values
    ('22222222-2222-2222-2222-222222222222', '00000000-0000-0000-0000-0000000000b3', 'Accident', 40, -74, now() - interval '3 hours'),
    ('33333333-3333-3333-3333-333333333333', '00000000-0000-0000-0000-0000000000b3', 'Accident', 40, -74, now() - interval '10 minutes');
update kova_private.traffic_reports set hidden_at = now() where id = '33333333-3333-3333-3333-333333333333';
select test.as_('00000000-0000-0000-0000-0000000000b2');
select test.ok(not exists (select 1 from public.traffic_reports where id in ('22222222-2222-2222-2222-222222222222', '33333333-3333-3333-3333-333333333333')),
               'others do not see reports older than two hours or hidden ones');
select test.as_('00000000-0000-0000-0000-0000000000b3');
select test.ok((select count(*) from public.traffic_reports where user_id = '00000000-0000-0000-0000-0000000000b3') = 1
               and not exists (select 1 from public.traffic_reports where id = '33333333-3333-3333-3333-333333333333'), 'a reporter sees their own old reports but not one hidden for review');
delete from public.traffic_reports where id = '33333333-3333-3333-3333-333333333333';
select test.as_('postgres');
select test.ok(exists (select 1 from kova_private.traffic_reports where id = '33333333-3333-3333-3333-333333333333'), 'the author cannot withdraw a report hidden for review');
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.ok((select count(*) from public.traffic_reports where id <> 'dddddddd-0000-0000-0000-00000000f001') = 3 and exists (select 1 from public.traffic_reports where id = 'dddddddd-0000-0000-0000-00000000f001'), 'admins see every report');
select test.ok(exists (select 1 from public.traffic_reports where user_id = '00000000-0000-0000-0000-0000000000b3'), 'admins see real reporter ids');
delete from public.traffic_reports where id = '22222222-2222-2222-2222-222222222222';
select test.as_('postgres');
select test.ok(exists (select 1 from kova_private.traffic_reports where id = '22222222-2222-2222-2222-222222222222'), 'a viewer cannot delete reports');
select test.as_('00000000-0000-0000-0000-0000000000a2');
delete from public.traffic_reports where id = '22222222-2222-2222-2222-222222222222';
select test.as_('00000000-0000-0000-0000-0000000000b1');
delete from public.traffic_reports where user_id = '00000000-0000-0000-0000-0000000000b1';
select test.as_('postgres');
select test.ok(not exists (select 1 from kova_private.traffic_reports where id = '22222222-2222-2222-2222-222222222222'), 'an editor can delete any report');
select test.ok(not exists (select 1 from kova_private.traffic_reports where user_id = '00000000-0000-0000-0000-0000000000b1'), 'a reporter can delete their own report');
select test.ok(exists (select 1 from public.admin_audit_log where action = 'report_deleted' and actor = '00000000-0000-0000-0000-0000000000a2'), 'editor deletion is audited');

-- Ten reports an hour.
select test.as_('00000000-0000-0000-0000-0000000000b4');
do $$ declare i integer; got text := null; begin
    for i in 1..11 loop
        begin
            insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 10 + i * 0.01, 10);
        exception when others then got := i || ':' || sqlstate; exit;
        end;
    end loop;
    perform test.ok(got = '11:PT429', 'eleventh report in an hour is refused with PT429 (got ' || coalesce(got, 'none') || ')');
end $$;
-- An account in its first day files at most three an hour.
select test.as_('00000000-0000-0000-0000-0000000000b5');
do $$ declare i integer; got text := null; begin
    for i in 1..4 loop
        begin
            insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 20 + i * 0.01, 10);
        exception when others then got := i || ':' || sqlstate; exit;
        end;
    end loop;
    perform test.ok(got = '4:PT429', 'a day-old account''s fourth report in an hour is refused (got ' || coalesce(got, 'none') || ')');
end $$;
select test.as_('postgres');
select test.ok(exists (select 1 from kova_private.rate_hits where key = 'report:global:auth') and not exists (select 1 from kova_private.rate_hits where key = 'report:global:anon'),
               'signed-in reports spend the signed-in ceiling, not the signed-out one');
select test.ok(exists (select 1 from kova_private.rate_hits where key = 'report:global:new'),
               'accounts in their first day spend their own ceiling, apart from established accounts');
update kova_private.rate_hits set hits = 5000 where key = 'report:global:new';
select test.as_('00000000-0000-0000-0000-0000000000b2');
insert into public.traffic_reports (kind, latitude, longitude) values ('Hazard', 30, 10);
select test.as_('postgres');
select test.ok(exists (select 1 from kova_private.traffic_reports where user_id = '00000000-0000-0000-0000-0000000000b2' and latitude = 30),
               'a batch of fresh sign-ups filling their ceiling does not stop established accounts');

select test.as_('postgres');
select test.ok((select relkind = 'v' and coalesce(array_to_string(reloptions, ','), '') like '%security_barrier=true%'
                       and coalesce(array_to_string(reloptions, ','), '') like '%security_invoker=false%'
                  from pg_class where oid = 'public.traffic_reports'::regclass), 'traffic_reports is an owner-run security-barrier view');
select test.ok(not has_schema_privilege('authenticated', 'kova_private', 'usage') and not has_schema_privilege('anon', 'kova_private', 'usage'), 'no usage on kova_private for API roles');
select test.ok(not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime'
                           and (schemaname = 'kova_private' or tablename in ('feedback', 'traffic_reports'))), 'private tables are out of the realtime publication');

-- =====================================================================================================
-- 2. Flags
-- =====================================================================================================
insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at) values
    ('44444444-4444-4444-4444-444444444444', '00000000-0000-0000-0000-0000000000b1', 'Road Closed', 41, -73, now());
select test.as_('00000000-0000-0000-0000-0000000000b5');
select test.err($$insert into public.traffic_report_flags (report_id, flagged_by) values ('44444444-4444-4444-4444-444444444444', '00000000-0000-0000-0000-0000000000b5')$$, '42501', 'accounts under a day old cannot flag');
select test.as_('00000000-0000-0000-0000-0000000000b1');
select test.err($$insert into public.traffic_report_flags (report_id, flagged_by) values ('44444444-4444-4444-4444-444444444444', '00000000-0000-0000-0000-0000000000b1')$$, '42501', 'cannot flag your own report');
select test.as_('00000000-0000-0000-0000-0000000000b6');
select test.err($$insert into public.traffic_report_flags (report_id, flagged_by) values ('44444444-4444-4444-4444-444444444444', '00000000-0000-0000-0000-0000000000b6')$$, '42501', 'blocked accounts cannot flag');
select test.as_('00000000-0000-0000-0000-0000000000b2');
select test.err($$insert into public.traffic_report_flags (report_id, flagged_by) values ('44444444-4444-4444-4444-444444444444', '00000000-0000-0000-0000-0000000000b3')$$, '42501', 'cannot flag as someone else');
insert into public.traffic_report_flags (report_id, flagged_by) values ('44444444-4444-4444-4444-444444444444', '00000000-0000-0000-0000-0000000000b2');
insert into public.traffic_report_flags (report_id, flagged_by) values ('44444444-4444-4444-4444-444444444444', '00000000-0000-0000-0000-0000000000b2');
-- Android sends flags as an upsert with ignoreDuplicates (ON CONFLICT DO NOTHING).
insert into public.traffic_report_flags (report_id, flagged_by) values ('44444444-4444-4444-4444-444444444444', '00000000-0000-0000-0000-0000000000b2') on conflict do nothing;
select test.ok(true, 'a repeated flag (plain or upsert) is accepted silently');
select test.as_('00000000-0000-0000-0000-0000000000b3');
insert into public.traffic_report_flags (report_id, flagged_by) values ('44444444-4444-4444-4444-444444444444', '00000000-0000-0000-0000-0000000000b3');
select test.as_('postgres');
select test.ok((select hidden_at is null from kova_private.traffic_reports where id = '44444444-4444-4444-4444-444444444444'), 'two flags do not hide a report');
select test.as_('00000000-0000-0000-0000-0000000000b4');
insert into public.traffic_report_flags (report_id, flagged_by) values ('44444444-4444-4444-4444-444444444444', '00000000-0000-0000-0000-0000000000b4');
select test.as_('postgres');
select test.ok((select hidden_at is not null from kova_private.traffic_reports where id = '44444444-4444-4444-4444-444444444444'), 'three flags hide the report (not deleted)');
select test.as_('00000000-0000-0000-0000-0000000000b2');
select test.ok(not exists (select 1 from public.traffic_reports where id = '44444444-4444-4444-4444-444444444444'), 'a hidden report leaves other people''s maps');
select test.ok(test.count('select * from public.traffic_report_flags') = 0, 'flags are not readable');
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.err($$select public.admin_moderation()$$, '42501', 'a viewer cannot read the moderation queue (reporter ids, hidden report locations)');
select test.err($$select public.admin_moderation(0, 2)$$, '42501', 'nor a page of it');
select test.as_('00000000-0000-0000-0000-0000000000b1');
select test.err($$select public.admin_moderation()$$, '42501', 'a signed-in driver cannot read the moderation queue');
select test.as_('00000000-0000-0000-0000-0000000000a1');
select test.ok(json_array_length(public.admin_moderation() -> 'pending') >= 1, 'an owner reads the moderation queue');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.ok(exists (select 1 from json_array_elements(public.admin_moderation() -> 'pending') f
                       where f ->> 'report_id' = '44444444-4444-4444-4444-444444444444' and f ->> 'hidden_at' is not null and (f ->> 'flags')::int = 3),
               'moderation lists the hidden report with its flags');
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.err($$select public.admin_resolve_flagged_report('44444444-4444-4444-4444-444444444444', 'restore')$$, '42501', 'viewers cannot resolve flags');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select public.admin_resolve_flagged_report('44444444-4444-4444-4444-444444444444', 'restore');
select test.as_('postgres');
select test.ok((select hidden_at is null from kova_private.traffic_reports where id = '44444444-4444-4444-4444-444444444444')
               and not exists (select 1 from public.traffic_report_flags where report_id = '44444444-4444-4444-4444-444444444444'), 'restore unhides and clears flags');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select public.admin_resolve_flagged_report('44444444-4444-4444-4444-444444444444', 'remove');
select test.as_('postgres');
select test.ok(not exists (select 1 from kova_private.traffic_reports where id = '44444444-4444-4444-4444-444444444444')
               and exists (select 1 from public.admin_audit_log where action = 'report_flags_confirmed'), 'remove deletes and audits');
select test.ok(not exists (select 1 from kova_private.held_reports where report_id = '44444444-4444-4444-4444-444444444444'), 'an editor''s removal is a decision: nothing is held for review');

-- The queue starts from what waits: hidden reports (even once every flagger has left) and held records, oldest first, paged.
insert into auth.users (id, email, created_at) values ('00000000-0000-0000-0000-0000000000b7', 'leaver@example.com', now() - interval '3 days');
insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at, hidden_at, hidden_reason) values
    ('47474747-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000b7', 'Hazard', 41, -73, now() - interval '1 hour', now() - interval '50 minutes', 'flags'),
    ('47474747-0000-0000-0000-000000000002', '00000000-0000-0000-0000-0000000000b1', 'Hazard', 41, -73, now() - interval '1 hour', now() - interval '40 minutes', 'flags'),
    ('47474747-0000-0000-0000-000000000003', '00000000-0000-0000-0000-0000000000b1', 'Hazard', 41, -73, now() - interval '1 hour', now() - interval '30 minutes', 'flags');
insert into public.traffic_report_flags (report_id, flagged_by) values
    ('47474747-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000b2'), ('47474747-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000b3'),
    ('47474747-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000b4');
-- Older reports flagged long ago, and a burst of recent flags on live reports, must not push hidden ones out.
insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at)
select ('48484848-0000-0000-0000-' || lpad(g::text, 12, '0'))::uuid, '00000000-0000-0000-0000-0000000000b1', 'Hazard', 30, 30, now() from generate_series(1, 120) g;
insert into public.traffic_report_flags (report_id, flagged_by, created_at)
select ('48484848-0000-0000-0000-' || lpad(g::text, 12, '0'))::uuid, '00000000-0000-0000-0000-0000000000b2', now() from generate_series(1, 120) g;
-- The author withdraws by deleting their account: the hidden report is kept for review, without them.
delete from auth.users where id = '00000000-0000-0000-0000-0000000000b7';
select test.ok((select flags = 3 and kind = 'Hazard' from kova_private.held_reports where report_id = '47474747-0000-0000-0000-000000000001'),
               'deleting the author''s account keeps an anonymous moderation record of their hidden report');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.ok((select count(*) from json_array_elements(public.admin_moderation() -> 'pending') f where f ->> 'report_id' like '47474747-%') = 3
               and (select count(*) from json_array_elements(public.admin_moderation() -> 'pending')) = (public.admin_moderation() ->> 'hidden_count')::int,
               'every waiting item is in the queue, whatever the recent flag traffic');
select test.ok((select bool_and((a ->> 'hidden_at')::timestamptz <= (b ->> 'hidden_at')::timestamptz)
                  from json_array_elements(public.admin_moderation() -> 'pending') with ordinality as x(a, n)
                  join json_array_elements(public.admin_moderation() -> 'pending') with ordinality as y(b, m) on m = n + 1), 'the queue is oldest first');
select test.ok((select string_agg(f ->> 'report_id', ',' order by n) from (
                    select f, n from json_array_elements(public.admin_moderation(0, 2) -> 'pending') with ordinality as x(f, n)
                    union all select f, n + 2 from json_array_elements(public.admin_moderation(2, 200) -> 'pending') with ordinality as y(f, n)) z)
               = (select string_agg(f ->> 'report_id', ',' order by n) from json_array_elements(public.admin_moderation() -> 'pending') with ordinality as x(f, n)),
               'pages of two plus the rest give the whole queue in order');
select test.ok((select (f ->> 'removed')::boolean and f ->> 'reporter' is null from json_array_elements(public.admin_moderation() -> 'pending') f
                 where f ->> 'report_id' = '47474747-0000-0000-0000-000000000001'), 'a held record shows as removed, with no reporter');
select test.ok((select (f ->> 'flags')::int = 0 from json_array_elements(public.admin_moderation() -> 'pending') f
                 where f ->> 'report_id' = '47474747-0000-0000-0000-000000000002'), 'a hidden report whose flags are gone still waits');
select test.ok((select count(*) from json_array_elements(public.admin_moderation() -> 'flagged')) = 100, 'live flagged reports are listed separately (latest 100)');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.err($$select public.admin_resolve_flagged_report('47474747-0000-0000-0000-000000000001', 'restore')$$, '22023', 'a held record cannot be restored');
select public.admin_resolve_flagged_report('47474747-0000-0000-0000-000000000001', 'remove');
select test.ok(public.admin_purge_reports(1) >= 0, 'purge runs');
select test.as_('postgres');
select test.ok(not exists (select 1 from kova_private.held_reports where report_id = '47474747-0000-0000-0000-000000000001')
               and exists (select 1 from public.admin_audit_log where action = 'report_flags_confirmed' and target_id = '47474747-0000-0000-0000-000000000001'),
               'an editor closes a held record, audited');
update kova_private.traffic_reports set created_at = now() - interval '3 days' where id = '47474747-0000-0000-0000-000000000003';
select test.as_('00000000-0000-0000-0000-0000000000a2');
select public.admin_purge_reports(1);
select test.as_('postgres');
select test.ok(exists (select 1 from kova_private.traffic_reports where id = '47474747-0000-0000-0000-000000000003'), 'purging old reports leaves hidden ones for review');
-- The author cannot withdraw a hidden report; an editor's delete through the view is a decision.
select test.as_('00000000-0000-0000-0000-0000000000b1');
delete from public.traffic_reports where id = '47474747-0000-0000-0000-000000000002';
select test.as_('postgres');
select test.ok(exists (select 1 from kova_private.traffic_reports where id = '47474747-0000-0000-0000-000000000002'), 'the author''s delete skips their hidden report');
select test.as_('00000000-0000-0000-0000-0000000000a2');
delete from public.traffic_reports where id = '47474747-0000-0000-0000-000000000002';
select test.as_('postgres');
select test.ok(not exists (select 1 from kova_private.traffic_reports where id = '47474747-0000-0000-0000-000000000002')
               and not exists (select 1 from kova_private.held_reports where report_id = '47474747-0000-0000-0000-000000000002'), 'an editor''s delete removes it without holding it');
delete from kova_private.traffic_reports where id in ('47474747-0000-0000-0000-000000000003') or id::text like '48484848-%';
select test.ok(exists (select 1 from kova_private.held_reports where report_id = '47474747-0000-0000-0000-000000000003'), 'any other delete of a hidden report (here the owner role) holds it');
delete from kova_private.held_reports;

-- Ten flags an hour.
insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at)
select gen_random_uuid(), '00000000-0000-0000-0000-0000000000b1', 'Hazard', 20 + g * 0.01, 20, now() from generate_series(1, 12) g;
select test.as_('00000000-0000-0000-0000-0000000000b3');
do $$ declare r record; i integer := 0; got text := null; begin
    for r in select id from public.traffic_reports where latitude >= 20 and latitude < 21 order by latitude loop
        i := i + 1;
        begin
            insert into public.traffic_report_flags (report_id, flagged_by) values (r.id, '00000000-0000-0000-0000-0000000000b3');
        exception when others then got := i || ':' || sqlstate; exit;
        end;
    end loop;
    -- b3 already flagged once this hour above.
    perform test.ok(got = '10:PT429', 'flags beyond ten an hour are refused (got ' || coalesce(got, 'none') || ')');
end $$;

select test.as_('postgres');
select test.ok((select created_at < now() - interval '2 hours' from kova_private.traffic_reports where id = 'dddddddd-0000-0000-0000-00000000f001'), 'a pre-0027 report dated in the future is moved out of the fresh window');
select test.ok((select convalidated from pg_constraint where conname = 'traffic_reports_not_future'), 'no report is dated in the future any more (constraint validated)');
select test.as_('00000000-0000-0000-0000-0000000000b1');
select test.ok(not exists (select 1 from public.traffic_reports where id = 'dddddddd-0000-0000-0000-00000000f001'), 'drivers no longer see it');

-- =====================================================================================================
-- 3. Rate limiter, feedback, client_errors
-- =====================================================================================================
select test.as_('postgres');
select test.ok(kova_private.take('t:x', 2, interval '1 hour') and kova_private.take('t:x', 2, interval '1 hour') and not kova_private.take('t:x', 2, interval '1 hour'), 'take() allows the limit then refuses');

select test.as_('anon', 'aal1', '198.51.100.1');
do $$ declare i integer; got text := null; begin
    for i in 1..11 loop
        begin
            insert into public.feedback (id, kind, message) values (gen_random_uuid(), 'bug', 'msg ' || i);
        exception when others then got := i || ':' || sqlstate; exit;
        end;
    end loop;
    perform test.ok(got = '11:PT429', 'eleventh feedback an hour from one IP is refused (got ' || coalesce(got, 'none') || ')');
end $$;
-- No IP header at all: no shared per-IP bucket, only the global ceiling.
select test.as_('anon', 'aal1', '198.51.100.9');
select set_config('request.headers', '{}', true);
do $$ declare i integer; got text := null; begin
    for i in 1..12 loop
        begin
            insert into public.feedback (id, kind, message) values (gen_random_uuid(), 'bug', 'no header ' || i);
        exception when others then got := i || ':' || sqlstate; exit;
        end;
    end loop;
    perform test.ok(got is null, 'signed-out callers without an IP header are not pooled into one bucket (got ' || coalesce(got, 'none') || ')');
end $$;
select test.as_('00000000-0000-0000-0000-0000000000a1');
select test.ok(public.admin_request_ip_source() ~ '^using cf-connecting-ip · cf-connecting-ip [0-9a-f]{8} · x-real-ip -$', 'owners see the trusted header and fingerprints, not addresses (got ' || public.admin_request_ip_source() || ')');
select test.ok(public.admin_request_ip_source() not like '%203.0.113%', 'the probe never returns the address');
select public.admin_set_ip_header('x-real-ip');
select test.ok(public.admin_request_ip_source() like 'using x-real-ip %', 'owners switch the trusted header');
select public.admin_set_ip_header('cf-connecting-ip');
select test.err($$select public.admin_set_ip_header('x-forwarded-for')$$, '22023', 'x-forwarded-for cannot be chosen');
select test.as_('postgres');
select set_config('request.jwt.claims', '{"role": "anon"}', true);
select set_config('request.headers', '{"x-forwarded-for": "1.2.3.4"}', true);
select test.ok(kova_private.enforce('probe', 1, interval '1 hour', 1000) and kova_private.enforce('probe', 1, interval '1 hour', 1000), 'no per-IP key without the configured header (only the global ceiling)');
select test.as_('postgres');
update kova_private.settings set value = 'x-real-ip' where key = 'ip_header';
select set_config('request.headers', '{"x-real-ip": "192.0.2.5", "cf-connecting-ip": "192.0.2.6"}', true);
select test.ok((kova_private.client_ip()).source = 'x-real-ip' and (kova_private.client_ip()).ip = '192.0.2.5', 'the owner can switch the trusted header');
update kova_private.settings set value = 'none' where key = 'ip_header';
select test.ok((kova_private.client_ip()).ip is null, 'ip_header none turns per-IP keys off');
update kova_private.settings set value = 'cf-connecting-ip' where key = 'ip_header';
select test.as_('00000000-0000-0000-0000-0000000000a1');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.err($$select public.admin_request_ip_source()$$, '42501', 'only owners probe the limiter header');
select test.err($$select public.admin_set_ip_header('none')$$, '42501', 'only owners choose the limiter header');
select test.as_('anon', 'aal1', '198.51.100.2');
insert into public.feedback (id, kind, message, created_at) values ('55555555-5555-5555-5555-555555555555', 'idea', 'from another IP', now() + interval '1 day');
select test.err($$insert into public.feedback (id, kind, message, status) values (gen_random_uuid(), 'bug', 'x', 'done')$$, '42501', 'feedback cannot set triage status');
select test.err($$insert into public.feedback (id, kind, message, screenshot_path) values ('66666666-6666-6666-6666-666666666666', 'bug', 'x', 'other.jpg')$$, '23514', 'feedback screenshot must be <id>.jpg');
select test.err($$insert into public.feedback (id, kind, message, user_id) values (gen_random_uuid(), 'bug', 'x', '00000000-0000-0000-0000-0000000000b1')$$, '42501', 'anonymous feedback cannot claim a user');
select test.err($$insert into public.feedback (id, kind, message) values (gen_random_uuid(), 'bug', repeat('x', 4001))$$, '22023', 'feedback over 4,000 characters is refused');
select test.err($$insert into public.feedback (id, kind, message, contact) values (gen_random_uuid(), 'bug', 'x', repeat('c', 255))$$, '22023', 'feedback contact over 254 characters is refused');
select test.err($$insert into public.feedback (id, kind, message, diagnostics) values (gen_random_uuid(), 'bug', 'x', jsonb_build_object('blob', repeat(md5(random()::text), 300)))$$, '22023', 'feedback diagnostics over 4 KB are refused');
select test.err($$select id from public.feedback$$, '42501', 'anon cannot read feedback');
select test.as_('00000000-0000-0000-0000-0000000000a2');
update public.feedback set status = 'seen', admin_note = 'triaged' where id = 'dddddddd-0000-0000-0000-000000000001';
select test.as_('postgres');
select test.ok((select status = 'seen' and screenshot_path = 'Legacy-Name.JPG' from public.feedback where id = 'dddddddd-0000-0000-0000-000000000001'), 'feedback with a pre-rule screenshot name can still be triaged');
select test.err($$update public.feedback set screenshot_path = 'Other.JPG' where id = 'dddddddd-0000-0000-0000-000000000001'$$, '23514', 'a new binding must follow the <id>.jpg rule');
select test.ok((select created_at <= now() from public.feedback where id = '55555555-5555-5555-5555-555555555555'), 'future feedback time is clamped');
update public.feedback set contact = 'alice@example.com', user_id = '00000000-0000-0000-0000-0000000000b1' where id = '55555555-5555-5555-5555-555555555555';
select test.as_('00000000-0000-0000-0000-0000000000b2');
select test.ok(test.count('select id from public.feedback') = 0, 'drivers read no feedback');
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.ok(test.count('select id, message from public.feedback') > 0, 'viewers read feedback');
select test.err($$select contact from public.feedback$$, '42501', 'viewers cannot read feedback.contact directly');
select test.ok((select contact from public.admin_feedback_contacts(array['55555555-5555-5555-5555-555555555555']::uuid[])) = 'a•••@example.com', 'viewers get masked contacts');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.ok((select contact from public.admin_feedback_contacts(array['55555555-5555-5555-5555-555555555555']::uuid[])) = 'alice@example.com', 'editors get full contacts');
select test.as_('postgres');
update public.feedback set contact = 'alice@example.com or call 555-0100' where id = '55555555-5555-5555-5555-555555555555';
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.ok((select contact from public.admin_feedback_contacts(array['55555555-5555-5555-5555-555555555555']::uuid[])) = '•••', 'a contact that is not exactly one address is fully redacted for viewers');
select test.ok(public.admin_digest()::text not like '%555-0100%', 'the viewers'' digest does not carry it either');
select test.as_('postgres');
update public.feedback set contact = 'alice@example.com' where id = '55555555-5555-5555-5555-555555555555';

select test.as_('anon', 'aal1', '198.51.100.3');
insert into public.client_errors (app, message, url, user_agent) values ('web', 'boom', 'https://app.kovamaps.com/', 'UA');
select test.err($$insert into public.client_errors (app, message) values ('evil', 'boom')$$, '42501', 'client_errors app must be web/ios/android');
select test.err($$insert into public.client_errors (app, message, url) values ('web', 'boom', repeat('u', 2001))$$, '42501', 'client_errors url is capped');
select test.err($$insert into public.client_errors (app, message, user_agent) values ('web', 'boom', repeat('u', 501))$$, '42501', 'client_errors user_agent is capped');
select test.err($$insert into public.client_errors (app, message, user_id) values ('web', 'boom', '00000000-0000-0000-0000-0000000000b1')$$, '42501', 'anon error reports cannot claim a user');
select test.err($$insert into public.client_errors (app, message, created_at) values ('web', 'boom', now())$$, '42501', 'client_errors created_at is server-set');
select test.err($$select * from public.client_errors$$, '42501', 'anon cannot read client_errors');
do $$ declare i integer; begin for i in 1..40 loop insert into public.client_errors (app, message) values ('web', 'loop ' || i); end loop; end $$;
select test.as_('postgres');
select test.ok((select count(*) from public.client_errors) = 30, 'client_errors over 30 an hour per IP are dropped silently (kept ' || (select count(*) from public.client_errors) || ')');
select test.as_('00000000-0000-0000-0000-0000000000b1');
select test.err($$insert into public.client_errors (app, message, user_id) values ('ios', 'boom', '00000000-0000-0000-0000-0000000000b2')$$, '42501', 'error reports cannot claim another user');
insert into public.client_errors (app, message, user_id) values ('ios', 'mine', '00000000-0000-0000-0000-0000000000b1');
select test.ok(true, 'error reports may name the caller');

-- =====================================================================================================
-- 4. Screenshots
-- =====================================================================================================
select test.as_('postgres');
-- Start from an empty upload quota: charges are kept for a day, and run.sh runs this file more than once on
-- the same database (with the concurrency tests in between on the full-iOS databases).
truncate kova_private.screenshot_uploads;
insert into storage.buckets (id, name, public) values ('feedback-screenshots', 'feedback-screenshots', true) on conflict (id) do update set public = true, file_size_limit = null, allowed_mime_types = null;
-- The migration ran before this bucket row existed in the stubs; run its bucket update again here.
update storage.buckets set public = false, file_size_limit = 5242880, allowed_mime_types = array['image/jpeg'] where id = 'feedback-screenshots';
select test.as_('anon', 'aal1', '198.51.100.4');
select test.err($$insert into storage.objects (bucket_id, name) values ('feedback-screenshots', '../evil.jpg')$$, '42501', 'arbitrary screenshot names are refused');
select test.err($$insert into storage.objects (bucket_id, name) values ('feedback-screenshots', '77777777-7777-7777-7777-777777777777.png')$$, '42501', 'only .jpg screenshots');
insert into storage.objects (bucket_id, name, user_metadata)
values ('feedback-screenshots', '77777777-7777-7777-7777-777777777777.jpg',
        jsonb_build_object('kova_feedback_proof', encode(sha256('1234567890abcdef1234567890abcdef'::bytea), 'hex')));
select set_config('request.headers', '{"x-kova-screenshot-proof":"1234567890abcdef1234567890abcdef"}', true);
insert into public.feedback (id, kind, message, screenshot_path) values ('77777777-7777-7777-7777-777777777777', 'bug', 'with shot', '77777777-7777-7777-7777-777777777777.jpg');
select test.err($$insert into storage.objects (bucket_id, name) values ('feedback-screenshots', '77777777-7777-7777-7777-777777777777.jpg')$$, '23505', 'a retried upload of the same report fails as a duplicate, as before');
select test.err($$insert into storage.objects (bucket_id, name) values ('feedback-screenshots', '55555555-5555-5555-5555-555555555555.jpg')$$, '42501', 'cannot attach a screenshot to someone else''s existing feedback');
update storage.objects set name = 'x.jpg';
select test.as_('postgres');
select test.ok(test.count($$select 1 from storage.objects where name = 'x.jpg'$$) = 0, 'screenshots cannot be renamed or overwritten');
select test.as_('00000000-0000-0000-0000-0000000000a2');
delete from storage.objects where name = '77777777-7777-7777-7777-777777777777.jpg';
select test.as_('postgres');
select test.ok(exists (select 1 from storage.objects where name = '77777777-7777-7777-7777-777777777777.jpg'), 'a screenshot still attached to feedback cannot be deleted');
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.err($$select public.admin_delete_feedback(array['77777777-7777-7777-7777-777777777777']::uuid[])$$, '42501', 'viewers cannot delete feedback');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.err($$delete from public.feedback where id = '77777777-7777-7777-7777-777777777777'$$, '42501', 'editors cannot delete feedback through REST (only admin_delete_feedback tombstones)');
select test.as_('postgres');
select test.ok(not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'feedback' and cmd = 'DELETE'), 'feedback has no delete policy');
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.ok(public.admin_delete_feedback(array['77777777-7777-7777-7777-777777777777']::uuid[]) = array['77777777-7777-7777-7777-777777777777.jpg'], 'admin_delete_feedback returns the bound screenshot');
delete from storage.objects where name = '77777777-7777-7777-7777-777777777777.jpg';
select test.as_('postgres');
select test.ok(not exists (select 1 from storage.objects where name = '77777777-7777-7777-7777-777777777777.jpg'), 'the screenshot can be deleted once its feedback is gone');
select test.ok(exists (select 1 from public.admin_audit_log where action = 'feedback_deleted'), 'feedback deletion is audited');
select test.ok(not exists (select 1 from public.admin_audit_log where action = 'feedback_deleted' and details ? 'preview')
               and (select details from public.admin_audit_log where action = 'feedback_deleted' and target_id = '77777777-7777-7777-7777-777777777777' order by at desc limit 1)
                   = '{"kind": "bug", "screenshot": true}'::jsonb,
               'an editor''s feedback delete is audited with its kind only, never a preview of the message');
select test.ok(not exists (select 1 from public.admin_audit_log where details::text like '%pre-0027 private feedback text%'),
               'previews logged before 0027 are removed from the audit log');
select test.as_('anon', 'aal1', '198.51.100.5');
select test.err($$insert into storage.objects (bucket_id, name) values ('feedback-screenshots', '77777777-7777-7777-7777-777777777777.jpg')$$, '42501', 'a deleted screenshot name cannot be uploaded again');
insert into public.feedback (id, kind, message, screenshot_path) values ('77777777-7777-7777-7777-777777777777', 'bug', 'late retry', '77777777-7777-7777-7777-777777777777.jpg');
select test.as_('postgres');
select test.ok((select screenshot_path is null from public.feedback where id = '77777777-7777-7777-7777-777777777777'), 'a late retry keeps the feedback but not the deleted screenshot');
-- Someone else's pending upload cannot be claimed by reusing its id.
insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', 'aeaeaeae-aeae-aeae-aeae-aeaeaeaeaeae.jpg', '00000000-0000-0000-0000-0000000000b2');
select test.as_('anon', 'aal1', '198.51.100.8');
insert into public.feedback (id, kind, message, screenshot_path) values ('aeaeaeae-aeae-aeae-aeae-aeaeaeaeaeae', 'bug', 'claim', 'aeaeaeae-aeae-aeae-aeae-aeaeaeaeaeae.jpg');
select test.as_('00000000-0000-0000-0000-0000000000b2');
insert into public.feedback (id, kind, message, user_id, screenshot_path) values ('afafafaf-afaf-afaf-afaf-afafafafafaf', 'bug', 'mine', '00000000-0000-0000-0000-0000000000b2', null);
select test.as_('postgres');
select test.ok((select screenshot_path is null from public.feedback where id = 'aeaeaeae-aeae-aeae-aeae-aeaeaeaeaeae'), 'a screenshot uploaded by another account cannot be attached');
delete from storage.objects where name = 'aeaeaeae-aeae-aeae-aeae-aeaeaeaeaeae.jpg';
insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', 'a0a0a0a0-a0a0-a0a0-a0a0-a0a0a0a0a0a0.jpg', '00000000-0000-0000-0000-0000000000b2');
select test.as_('00000000-0000-0000-0000-0000000000b2');
insert into public.feedback (id, kind, message, user_id, screenshot_path) values ('a0a0a0a0-a0a0-a0a0-a0a0-a0a0a0a0a0a0', 'bug', 'own shot', '00000000-0000-0000-0000-0000000000b2', 'a0a0a0a0-a0a0-a0a0-a0a0-a0a0a0a0a0a0.jpg');
select test.as_('postgres');
select test.ok((select screenshot_path = 'a0a0a0a0-a0a0-a0a0-a0a0-a0a0a0a0a0a0.jpg' from public.feedback where id = 'a0a0a0a0-a0a0-a0a0-a0a0-a0a0a0a0a0a0'), 'the uploader attaches their own screenshot');
-- Newer Storage may record the uploader only in owner_id (text).
insert into storage.objects (bucket_id, name, owner_id, user_metadata) values ('feedback-screenshots', 'a2a2a2a2-a2a2-a2a2-a2a2-a2a2a2a2a2a2.jpg', '00000000-0000-0000-0000-0000000000b2',
        jsonb_build_object('kova_feedback_proof', encode(sha256('1234567890abcdef1234567890abcdef'::bytea), 'hex')));
select test.as_('anon', 'aal1', '198.51.100.9');
select set_config('request.headers', '{"x-kova-screenshot-proof":"1234567890abcdef1234567890abcdef"}', true);
insert into public.feedback (id, kind, message, screenshot_path) values ('a2a2a2a2-a2a2-a2a2-a2a2-a2a2a2a2a2a2', 'bug', 'claim by owner_id', 'a2a2a2a2-a2a2-a2a2-a2a2-a2a2a2a2a2a2.jpg');
select test.as_('postgres');
select test.ok((select screenshot_path is null from public.feedback where id = 'a2a2a2a2-a2a2-a2a2-a2a2-a2a2a2a2a2a2'), 'an object owned only through owner_id is not anonymous');
delete from public.feedback where id = 'a2a2a2a2-a2a2-a2a2-a2a2-a2a2a2a2a2a2';
select test.as_('00000000-0000-0000-0000-0000000000b2');
insert into public.feedback (id, kind, message, user_id, screenshot_path) values ('a2a2a2a2-a2a2-a2a2-a2a2-a2a2a2a2a2a2', 'bug', 'owner_id shot', '00000000-0000-0000-0000-0000000000b2', 'a2a2a2a2-a2a2-a2a2-a2a2-a2a2a2a2a2a2.jpg');
select test.as_('postgres');
select test.ok((select screenshot_path = 'a2a2a2a2-a2a2-a2a2-a2a2-a2a2a2a2a2a2.jpg' from public.feedback where id = 'a2a2a2a2-a2a2-a2a2-a2a2-a2a2a2a2a2a2'), 'the uploader recorded only in owner_id attaches their screenshot');
select test.ok((select u.owner_id = '00000000-0000-0000-0000-0000000000b2' and u.caller_key = 'u:00000000-0000-0000-0000-0000000000b2'
                  from kova_private.screenshot_uploads u join storage.objects o on o.id = u.object_id where o.name = 'a2a2a2a2-a2a2-a2a2-a2a2-a2a2a2a2a2a2.jpg'),
               'an owner_id-only upload is charged to that account');
select test.as_('00000000-0000-0000-0000-0000000000b2');
insert into public.feedback (id, kind, message, user_id, screenshot_path) values ('a1a1a1a1-a1a1-a1a1-a1a1-a1a1a1a1a1a1', 'bug', 'no file', '00000000-0000-0000-0000-0000000000b2', 'a1a1a1a1-a1a1-a1a1-a1a1-a1a1a1a1a1a1.jpg');
select test.as_('postgres');
select test.ok((select screenshot_path is null from public.feedback where id = 'a1a1a1a1-a1a1-a1a1-a1a1-a1a1a1a1a1a1'), 'a screenshot name with no stored object is not attached');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.err($$update public.feedback set screenshot_path = null where id = 'a0a0a0a0-a0a0-a0a0-a0a0-a0a0a0a0a0a0'$$, '42501', 'editors can only change status and note');
select test.as_('postgres');
-- A fresh upload whose feedback row is still on its way cannot be deleted by an editor.
select test.as_('anon', 'aal1', '198.51.100.6');
insert into storage.objects (bucket_id, name) values ('feedback-screenshots', '99999999-9999-9999-9999-999999999999.jpg');
select test.as_('00000000-0000-0000-0000-0000000000a2');
delete from storage.objects where name = '99999999-9999-9999-9999-999999999999.jpg';
select test.ok(test.count($$select 1 from storage.objects where name = '99999999-9999-9999-9999-999999999999.jpg'$$) = 0, 'an editor cannot read a pending upload');
select test.as_('postgres');
select test.ok(exists (select 1 from storage.objects where name = '99999999-9999-9999-9999-999999999999.jpg'), 'an editor cannot delete a pending upload (no tombstone)');
-- A signed-out sender cannot attach an anonymous object without the corresponding proof.
select test.as_('anon', 'aal1', '198.51.100.6');
insert into storage.objects (bucket_id, name, user_metadata)
values ('feedback-screenshots', 'a7a7a7a7-a7a7-a7a7-a7a7-a7a7a7a7a7a7.jpg',
        jsonb_build_object('kova_feedback_proof', encode(sha256('1234567890abcdef1234567890abcdef'::bytea), 'hex')));
select set_config('request.headers', '{"x-kova-screenshot-proof":"11111111111111111111111111111111"}', true);
insert into public.feedback (id, kind, message, screenshot_path)
values ('a7a7a7a7-a7a7-a7a7-a7a7-a7a7a7a7a7a7', 'bug', 'wrong proof', 'a7a7a7a7-a7a7-a7a7-a7a7-a7a7a7a7a7a7.jpg');
insert into public.feedback (id, kind, message, screenshot_path)
values ('99999999-9999-9999-9999-999999999999', 'bug', 'legacy feedback', '99999999-9999-9999-9999-999999999999.jpg');
select test.as_('postgres');
select test.ok((select screenshot_path is null from public.feedback where id = 'a7a7a7a7-a7a7-a7a7-a7a7-a7a7a7a7a7a7'), 'wrong proof leaves only text');
select test.ok((select screenshot_path is null from public.feedback where id = '99999999-9999-9999-9999-999999999999'), 'older anonymous clients still file text');
truncate kova_private.screenshot_uploads;
-- Per account: 10 an hour even when the Storage commit has no end-user JWT.
insert into storage.objects (bucket_id, name, owner)
select 'feedback-screenshots', gen_random_uuid()::text || '.jpg', '00000000-0000-0000-0000-0000000000b3' from generate_series(1, 10);
select test.err($$insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', 'abababab-abab-abab-abab-abababababab.jpg', '00000000-0000-0000-0000-0000000000b3')$$, '42501', 'an account gets 10 screenshot uploads an hour');
delete from storage.objects where bucket_id = 'feedback-screenshots' and owner = '00000000-0000-0000-0000-0000000000b3';
select test.err($$insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', 'abababab-abab-abab-abab-abababababab.jpg', '00000000-0000-0000-0000-0000000000b3')$$, '42501', 'deleting screenshots does not return quota');
select test.as_('anon', 'aal1', '198.51.100.7');
insert into storage.objects (bucket_id, name) select 'feedback-screenshots', gen_random_uuid()::text || '.jpg' from generate_series(1, 10);
select test.err($$insert into storage.objects (bucket_id, name) values ('feedback-screenshots', 'adadadad-adad-adad-adad-adadadadadad.jpg')$$, '42501', 'a trusted IP gets 10 screenshot uploads an hour');
select test.as_('postgres');
-- Reserve capacity for signed-in users even when Storage lacks a trusted IP.
insert into kova_private.screenshot_uploads (object_id, uploaded_at, owner_id)
select gen_random_uuid(), now(), null from generate_series(1, 20);
select test.err($$insert into storage.objects (bucket_id, name) values ('feedback-screenshots', 'adadadad-adad-adad-adad-adadadadadad.jpg')$$, '42501', 'anonymous pool stops at 30 an hour');
insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', 'acacacac-acac-acac-acac-acacacacacac.jpg', '00000000-0000-0000-0000-0000000000b4');
select test.ok(exists (select 1 from storage.objects where name = 'acacacac-acac-acac-acac-acacacacacac.jpg'), 'a full signed-out pool leaves signed-in uploads open');
insert into kova_private.screenshot_uploads (object_id, uploaded_at, owner_id)
select gen_random_uuid(), now(), gen_random_uuid() from generate_series(1, 60 - (select count(*) from kova_private.screenshot_uploads where owner_id is not null));
select test.err($$insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', 'adadadad-adad-adad-adad-adadadadadad.jpg', '00000000-0000-0000-0000-0000000000b4')$$, '42501', 'signed-in uploads stop at 60 an hour');
update kova_private.screenshot_uploads set uploaded_at = now() - interval '2 hours';
insert into kova_private.screenshot_uploads (object_id, uploaded_at, owner_id)
select gen_random_uuid(), now() - interval '2 hours', gen_random_uuid() from generate_series(1, 240);
select test.err($$insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', 'adadadad-adad-adad-adad-adadadadadad.jpg', '00000000-0000-0000-0000-0000000000b4')$$, '42501', 'signed-in uploads stop at 300 per rolling day');
truncate kova_private.screenshot_uploads;
insert into kova_private.screenshot_uploads (object_id, uploaded_at, owner_id)
select gen_random_uuid(), now() - interval '2 hours', null from generate_series(1, 150);
select test.as_('anon', 'aal1', '198.51.100.10');
select test.err($$insert into storage.objects (bucket_id, name) values ('feedback-screenshots', 'adadadad-adad-adad-adad-adadadadadad.jpg')$$, '42501', 'signed-out uploads stop at 150 per rolling day');
select test.as_('postgres');
insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', 'a5a5a5a5-a5a5-a5a5-a5a5-a5a5a5a5a5a5.jpg', '00000000-0000-0000-0000-0000000000b4');
select test.ok(exists (select 1 from storage.objects where name = 'a5a5a5a5-a5a5-a5a5-a5a5-a5a5a5a5a5a5.jpg'), 'and that does not hold back signed-in uploads');
-- Accounts under a day old have their own, smaller pool, filled here through Storage writes by fresh accounts.
truncate kova_private.screenshot_uploads;
insert into auth.users (id, email, created_at)
select ('00000000-0000-0000-0000-0000000f' || lpad(i::text, 4, '0'))::uuid, 'fresh' || i || '@kova.test', now() - interval '2 hours' from generate_series(1, 3) i;
insert into storage.objects (bucket_id, name, owner)
select 'feedback-screenshots', gen_random_uuid()::text || '.jpg', ('00000000-0000-0000-0000-0000000f' || lpad((1 + i / 10)::text, 4, '0'))::uuid
  from generate_series(0, 19) i;
select test.ok((select count(*) from kova_private.screenshot_uploads where pool = 'new') = 20, 'uploads by accounts under a day old count in their own pool');
select test.err($$insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', 'afafafaf-afaf-afaf-afaf-afafafafafaf.jpg', '00000000-0000-0000-0000-0000000f0003')$$,
                '42501', 'fresh accounts together stop at 20 an hour');
insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', '9e9e9e9e-9e9e-9e9e-9e9e-9e9e9e9e9e9e.jpg', '00000000-0000-0000-0000-0000000000b4');
select test.as_('anon', 'aal1', '198.51.100.11');
insert into storage.objects (bucket_id, name) values ('feedback-screenshots', 'a4a4a4a4-a4a4-a4a4-a4a4-a4a4a4a4a4a4.jpg');
select test.as_('postgres');
select test.ok((select count(*) from storage.objects where name in ('9e9e9e9e-9e9e-9e9e-9e9e-9e9e9e9e9e9e.jpg', 'a4a4a4a4-a4a4-a4a4-a4a4-a4a4a4a4a4a4.jpg')) = 2,
               'a full fresh-account pool leaves established accounts and signed-out uploads open');
update kova_private.screenshot_uploads set uploaded_at = now() - interval '2 hours' where pool = 'new';
insert into kova_private.screenshot_uploads (object_id, uploaded_at, owner_id, pool)
select gen_random_uuid(), now() - interval '2 hours', gen_random_uuid(), 'new' from generate_series(1, 40);
select test.err($$insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', 'afafafaf-afaf-afaf-afaf-afafafafafaf.jpg', '00000000-0000-0000-0000-0000000f0003')$$,
                '42501', 'fresh accounts together stop at 60 per rolling day');
-- The caller's own 10 an hour spans pools: an account that turns a day old mid-hour gets no second allowance.
truncate kova_private.screenshot_uploads;
insert into auth.users (id, email, created_at) values ('00000000-0000-0000-0000-0000000f0010', 'turning@kova.test', now() - interval '23 hours 30 minutes');
insert into storage.objects (bucket_id, name, owner)
select 'feedback-screenshots', gen_random_uuid()::text || '.jpg', '00000000-0000-0000-0000-0000000f0010' from generate_series(1, 10);
update auth.users set created_at = now() - interval '25 hours' where id = '00000000-0000-0000-0000-0000000f0010';
select test.err($$insert into storage.objects (bucket_id, name, owner) values ('feedback-screenshots', 'a3a3a3a3-a3a3-a3a3-a3a3-a3a3a3a3a3a3.jpg', '00000000-0000-0000-0000-0000000f0010')$$,
                '42501', 'an account turning a day old keeps one 10-an-hour allowance across pools');
truncate kova_private.screenshot_uploads;
delete from storage.objects where bucket_id = 'feedback-screenshots' and created_at > now() - interval '1 minute';
insert into storage.objects (bucket_id, name, created_at) values ('feedback-screenshots', '88888888-8888-8888-8888-888888888888.jpg', now() - interval '2 days');
select test.as_('service');
select test.ok('88888888-8888-8888-8888-888888888888.jpg' in (select public.storage_orphan_screenshots()), 'orphaned screenshots are listed for cleanup');
select test.as_('postgres');
select test.ok(exists (select 1 from kova_private.screenshot_tombstones where name = '88888888-8888-8888-8888-888888888888.jpg'), 'listing an orphan claims it');
insert into public.feedback (id, kind, message, screenshot_path) values ('88888888-8888-8888-8888-888888888888', 'bug', 'very late', '88888888-8888-8888-8888-888888888888.jpg');
select test.ok((select screenshot_path is null from public.feedback where id = '88888888-8888-8888-8888-888888888888'), 'a claimed orphan cannot be bound afterwards');
select test.as_('00000000-0000-0000-0000-0000000000a2');
delete from storage.objects where name = '88888888-8888-8888-8888-888888888888.jpg';
select test.as_('postgres');
select test.ok(not exists (select 1 from storage.objects where name = '88888888-8888-8888-8888-888888888888.jpg'), 'a claimed orphan can be deleted');
select test.as_('service');
select test.as_('anon');
select test.err($$select public.storage_orphan_screenshots()$$, '42501', 'anon cannot list orphans');
select test.as_('postgres');
select test.ok((select not public and file_size_limit = 5242880 and allowed_mime_types = array['image/jpeg'] from storage.buckets where id = 'feedback-screenshots'), 'bucket is private, 5 MB, JPEG only');

-- =====================================================================================================
-- 5. Push
-- =====================================================================================================
select test.as_('00000000-0000-0000-0000-0000000000a1');
select test.err($$insert into public.push_subscriptions (user_id, endpoint, p256dh, auth) values ('00000000-0000-0000-0000-0000000000a1', 'https://evil.example.com/push', 'k', 'a')$$, '23514', 'unknown push hosts are refused');
select test.err($$insert into public.push_subscriptions (user_id, endpoint, p256dh, auth) values ('00000000-0000-0000-0000-0000000000a1', 'https://fcm.googleapis.com@evil.example.com/x', 'k', 'a')$$, '23514', 'userinfo tricks are refused');
select test.err($$insert into public.push_subscriptions (user_id, endpoint, p256dh, auth) values ('00000000-0000-0000-0000-0000000000a1', 'https://push.apple.com.evil.example/x', 'k', 'a')$$, '23514', 'look-alike hosts are refused');
insert into public.push_subscriptions (user_id, endpoint, p256dh, auth) values ('00000000-0000-0000-0000-0000000000a1', 'https://web.push.apple.com/abc', 'k', 'a');
insert into public.push_subscriptions (user_id, endpoint, p256dh, auth) values ('00000000-0000-0000-0000-0000000000a1', 'https://fcm.googleapis.com/fcm/send/abc', 'k', 'a');
insert into public.push_subscriptions (id, user_id, endpoint, p256dh, auth, topics)
values ('00000000-0000-0000-0000-00000000c0a1', '00000000-0000-0000-0000-0000000000a1', 'https://fcm.googleapis.com/send/one', 'k', 'a', '{feedback}');
select test.err($$select public.push_recipient_now('00000000-0000-0000-0000-00000000c0a1', 'feedback')$$, '42501', 'only the push job looks up devices at dispatch');
select test.as_('service');
select test.ok(public.push_recipient_now('00000000-0000-0000-0000-00000000c0a1', 'feedback') ->> 'endpoint' = 'https://fcm.googleapis.com/send/one', 'the current topic subscription is returned');
select test.ok(public.push_recipient_now('00000000-0000-0000-0000-00000000c0a1', 'signups') is null, 'opted-out topics are skipped');
select test.as_('postgres');
update auth.users set banned_until = now() + interval '1 day' where id = '00000000-0000-0000-0000-0000000000a1';
select test.as_('service');
select test.ok(public.push_recipient_now('00000000-0000-0000-0000-00000000c0a1', 'feedback') is null, 'an Auth-side ban is respected before dispatch');
select test.as_('postgres');
update auth.users set banned_until = null where id = '00000000-0000-0000-0000-0000000000a1';

select test.as_('postgres');
delete from public.admin_users where user_id = '00000000-0000-0000-0000-0000000000a1';
select test.ok(not exists (select 1 from public.push_subscriptions where user_id = '00000000-0000-0000-0000-0000000000a1'), 'devices go with admin access');
insert into public.admin_users (user_id, role) values ('00000000-0000-0000-0000-0000000000a1', 'owner');
select test.ok((select role from public.admin_users where user_id = '00000000-0000-0000-0000-0000000000a1') = 'owner', 'owner restored');

insert into kova_private.settings (key, value) values ('push_url', 'https://push.test/fn'), ('push_secret', 'settings-secret'), ('anon_key', 'anon')
on conflict (key) do update set value = excluded.value;
select vault.create_secret('vault-secret', 'tower_push_secret');
delete from kova_private.push_throttle; delete from net.calls;
insert into public.feedback (id, kind, message) values (gen_random_uuid(), 'bug', 'secret message one'), (gen_random_uuid(), 'bug', 'secret message two'), (gen_random_uuid(), 'bug', 'three');
select test.ok((select count(*) from net.calls) = 1, 'three feedback in a minute send one push');
select test.ok((select bool_and(body ->> 'body' not like '%secret message%' and body ->> 'title' = 'New feedback') from net.calls), 'push text is generic');
select test.ok((select bool_and(headers ->> 'x-tower-secret' = 'vault-secret') from net.calls), 'push secret comes from Vault when present');
update kova_private.push_throttle set last_sent_at = now() - interval '2 minutes';
insert into public.feedback (id, kind, message) values (gen_random_uuid(), 'bug', 'four');
select test.ok((select body ->> 'body' from net.calls order by id desc limit 1) like '3 new since%', 'the next push counts what was held back');

-- =====================================================================================================
-- 6. Roles and viewer masking
-- =====================================================================================================
insert into public.admin_users (user_id) values ('00000000-0000-0000-0000-0000000000b4');
select test.ok((select role from public.admin_users where user_id = '00000000-0000-0000-0000-0000000000b4') = 'viewer', 'new admins default to viewer');
delete from public.admin_users where user_id = '00000000-0000-0000-0000-0000000000b4';

select test.as_('00000000-0000-0000-0000-0000000000b1');
select test.err($$select public.admin_log('x', 'user', 'y', null)$$, '42501', 'admin_log is not callable by clients');
select test.err($$select public.admin_stats()$$, '42501', 'non-admins are refused by admin functions');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.err($$select public.admin_sign_out_user('00000000-0000-0000-0000-0000000000b1')$$, '42501', 'editors cannot sign users out');
select test.err($$select public.admin_set_banned('00000000-0000-0000-0000-0000000000a3', now() + interval '1 day')$$, '42501', 'editors cannot disable another admin');
select test.err($$select public.admin_block_reporter('00000000-0000-0000-0000-0000000000a3', 'x')$$, '42501', 'editors cannot block another admin');
select test.ok(test.count($$select * from public.sync_snapshots$$) = 1, 'editors read synced places');
select test.ok((public.admin_user_detail('00000000-0000-0000-0000-0000000000b1') ->> 'email') = 'alice@example.com', 'editors see e-mail');
select test.ok((select count(*) from public.admin_users_page('alice@')) = 1, 'editors search by e-mail');
select test.as_('00000000-0000-0000-0000-0000000000a1');
select test.ok(public.admin_sign_out_user('00000000-0000-0000-0000-0000000000b1') >= 0, 'owners can sign users out');
-- Disabling an admin signs them out and ends their admin access at once.
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.ok(public.is_admin(), 'the viewer is an admin before being disabled');
select test.as_('00000000-0000-0000-0000-0000000000a1');
select public.admin_set_banned('00000000-0000-0000-0000-0000000000a3', now() + interval '1 day');
select test.as_('postgres');
select test.ok(not exists (select 1 from auth.sessions where user_id = '00000000-0000-0000-0000-0000000000a3'), 'disabling an account deletes its sessions');
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.ok(not public.is_admin(), 'a disabled admin is not an admin, even with a session');
select test.as_('00000000-0000-0000-0000-0000000000a1');
select public.admin_set_banned('00000000-0000-0000-0000-0000000000a3', null);
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.ok(public.is_admin(), 'enabling the account again restores access');
-- Error groups clear through the audited function, for editors only.
select test.as_('postgres');
insert into public.client_errors (app, message) values ('web', 'clear me'), ('web', 'clear me');
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.err($$select public.admin_clear_error_group('web', 'clear me', (select array_agg(id) from public.client_errors where message = 'clear me'))$$, '42501', 'viewers cannot clear errors');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.ok(public.admin_clear_error_group('web', 'clear me', (select array_agg(id) from public.client_errors where message = 'clear me')) = 2, 'editors clear an error group through the audited function');
select test.err($$delete from public.client_errors$$, '42501', 'and not with a direct delete');
select test.as_('postgres');
update public.admin_users set role = 'editor' where user_id = '00000000-0000-0000-0000-0000000000d1';  -- a1 is now the only owner
select test.as_('00000000-0000-0000-0000-0000000000a1');
select test.err($$select public.admin_grant('00000000-0000-0000-0000-0000000000a1', 'viewer')$$, '42501', 'the last owner cannot be demoted');
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.ok(public.is_admin(), 'the editor''s token works while its session lives');
select test.as_('00000000-0000-0000-0000-0000000000a1');
select test.ok(public.admin_sign_out_user('00000000-0000-0000-0000-0000000000a2') = 1, 'owners can sign an editor out');
select test.as_('postgres');
select set_config('request.jwt.claims', json_build_object('sub', '00000000-0000-0000-0000-0000000000a2', 'role', 'authenticated', 'aal', 'aal1',
                  'session_id', md5('00000000-0000-0000-0000-0000000000a2:session')::uuid)::text, true);
set local role authenticated;
select test.ok(not public.is_admin() and not public.admin_can_write(), 'an already-issued token stops working once its session is revoked');
select test.err($$select public.admin_stats()$$, '42501', 'a revoked token cannot run admin functions');
select test.as_('postgres');
select set_config('request.jwt.claims', json_build_object('sub', '00000000-0000-0000-0000-0000000000a1', 'role', 'authenticated', 'aal', 'aal1')::text, true);
set local role authenticated;
select test.ok(not public.is_admin(), 'a token without a session id is not an admin');
select test.as_('00000000-0000-0000-0000-0000000000a1');
select test.err($$select public.delete_my_account()$$, '42501', 'the last owner cannot delete their account');
select test.as_('postgres');
select test.err($$delete from auth.users where id = '00000000-0000-0000-0000-0000000000a1'$$, '42501', 'deleting the last owner''s account is refused even directly');
select test.ok(exists (select 1 from public.admin_users where user_id = '00000000-0000-0000-0000-0000000000a1' and role = 'owner'), 'Kova still has an owner');
update public.admin_users set role = 'owner' where user_id = '00000000-0000-0000-0000-0000000000d1';
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.err($$select public.admin_speed_limit_counties(true)$$, '42501', 'viewers cannot force the county recompute');
select test.ok(public.admin_speed_limit_counties(false) is not null, 'viewers read county mileage');
select test.ok(test.count($$select * from public.sync_snapshots$$) = 0, 'viewers cannot read synced places');
select test.ok((public.admin_user_detail('00000000-0000-0000-0000-0000000000b1') ->> 'email') = 'a•••@example.com', 'viewers see masked e-mail');
select test.ok((public.admin_user_detail('00000000-0000-0000-0000-0000000000b1') ->> 'phone') is null, 'viewers do not see phone numbers');
select test.ok((select count(*) from public.admin_users_page('alice@')) = 0, 'viewers cannot search by e-mail');
select test.ok((select bool_and(email like '%•••@%') from public.admin_users_page()), 'user directory masks e-mail for viewers');
select test.ok((select bool_and(email like '%•••@%') from public.admin_list()), 'admin list masks e-mail for viewers');
select test.ok((select bool_and(email like '%•••@%') from public.admin_user_labels(array['00000000-0000-0000-0000-0000000000b1']::uuid[])), 'labels mask e-mail for viewers');
select test.ok((select bool_and(summary not like '%@example.com%' or summary like '%•••@%') from public.admin_activity(null, 200, array['signup'])), 'activity masks e-mail for viewers');
select test.ok(public.admin_search('example.com')::text not like '%alice@example.com%', 'search does not reveal e-mail to viewers');
select test.ok(public.admin_digest()::text not like '%owner@kova.test%', 'digest preview masks recipients for viewers');
select test.ok(public.admin_digest() -> 'recipient_list' is null or json_typeof(public.admin_digest() -> 'recipient_list') = 'null', 'admins never get the recipient list');
select test.as_('service');
select test.ok(json_typeof(public.admin_digest() -> 'feedback_list') = 'null'
               and json_typeof(public.admin_digest() -> 'signups_list') = 'null'
               and json_typeof(public.admin_digest() -> 'recipients') = 'null', 'service digest contains aggregates and no feedback, signup, or recipient personal data');
select test.as_('postgres');
update public.admin_users set digest = true where user_id in ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a3');
update auth.users set email_confirmed_at = now() where id in ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a3');
select test.as_('00000000-0000-0000-0000-0000000000a1');
select test.err($$select public.digest_recipient_now('00000000-0000-0000-0000-0000000000a1')$$, '42501', 'only the digest job asks for a recipient''s current address');
select test.as_('service');
select test.ok(public.digest_recipient_now('00000000-0000-0000-0000-0000000000a1') ->> 'email' = 'owner@kova.test', 'the sender resolves an opted-in confirmed address');
select test.ok((select count(*) from json_array_elements(public.admin_digest() -> 'recipient_list') r
                 where r ->> 'user_id' in ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a3')
                   and r ->> 'email' is null) = 2, 'the digest batch contains eligible recipient IDs only');
select test.as_('postgres');
update auth.users set email = 'new-owner@kova.test' where id = '00000000-0000-0000-0000-0000000000a1';
select test.as_('service');
select test.ok(public.digest_recipient_now('00000000-0000-0000-0000-0000000000a1') ->> 'email' = 'new-owner@kova.test', 'a changed address is read at send time');
select test.as_('postgres');
update auth.users set email = 'owner@kova.test' where id = '00000000-0000-0000-0000-0000000000a1';
update public.admin_users set digest = false where user_id = '00000000-0000-0000-0000-0000000000a3';
select test.as_('service');
select test.ok(public.digest_recipient_now('00000000-0000-0000-0000-0000000000a3') is null, 'an admin who opted out (or lost access) gets nothing');

-- =====================================================================================================
-- 7. MFA gate, with owner-approved authenticators
-- =====================================================================================================
select test.as_('postgres');
-- a1 has an authenticator; the other admins (a2, a3 and the legacy owner d1) do not yet.
insert into auth.mfa_factors (id, user_id, friendly_name, status) values
    ('f0000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a1', 'a1 phone', 'verified'),
    ('f0000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000a2', 'half-done', 'unverified');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal1');
select test.err($$select public.admin_set_require_mfa(true)$$, '42501', 'requiring MFA needs an aal2 session');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.err($$select public.admin_set_require_mfa(true)$$, '42501', 'MFA cannot be required before the owner''s own factor is approved');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal1');
select test.err($$select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000a1')$$, '42501', 'an owner cannot approve their own authenticator from a password-only session');
select test.as_('postgres');
insert into auth.mfa_factors (id, user_id, friendly_name, status) values
    ('f0000000-0000-0000-0000-0000000000a8', '00000000-0000-0000-0000-0000000000a1', 'a1 other', 'verified');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2', '203.0.113.9', 'f0000000-0000-0000-0000-0000000000a8');
select test.err($$select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000a1')$$, '42501', 'a code from one unapproved authenticator does not approve another');
select test.as_('postgres');
delete from auth.mfa_factors where id = 'f0000000-0000-0000-0000-0000000000a8';
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2', '203.0.113.9', 'f0000000-0000-0000-0000-0000000000a1');
select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000a1');
select test.err($$select public.admin_set_require_mfa(true)$$, '42501', 'MFA cannot be required while an admin has not enrolled (they would enrol from a first-factor session)');
select test.as_('postgres');
select test.ok((select value from kova_private.settings where key = 'require_admin_mfa') = 'false', 'the refused switch left MFA optional');
insert into auth.mfa_factors (id, user_id, friendly_name, status) values
    ('f0000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000a2', 'a2 phone', 'verified'),
    ('f0000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-0000000000a3', 'a3 phone', 'verified'),
    ('f0000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d1', 'd1 phone', 'verified');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.err($$select public.admin_set_require_mfa(true)$$, '42501', 'enrolled is not enough: every factor must be approved one by one');
select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000a2');
select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000a3');
select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000d1');
-- A factor added after the owner's review is not approved by switching MFA on.
select test.as_('postgres');
insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('f0000000-0000-0000-0000-0000000000a9', '00000000-0000-0000-0000-0000000000a2', 'late', 'verified');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.err($$select public.admin_set_require_mfa(true)$$, '42501', 'a factor added after the review blocks the switch instead of being approved by it');
select public.admin_reject_mfa_factor('f0000000-0000-0000-0000-0000000000a9');
-- Someone with a1's password, while two-factor is optional, enrols their own phone and approves it from the aal2
-- session it made. That approval does not count until an owner confirms it by name.
select test.as_('postgres');
insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('f0000000-0000-0000-0000-0000000000a7', '00000000-0000-0000-0000-0000000000a1', 'stolen-password phone', 'verified');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2', '203.0.113.9', 'f0000000-0000-0000-0000-0000000000a7');
select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000a7');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.ok((select count(*) from public.admin_mfa_factors() where approved and not confirmed) = 5
               and (select approved_by from public.admin_mfa_factors() where factor_id = 'f0000000-0000-0000-0000-0000000000a7') = '00000000-0000-0000-0000-0000000000a1',
               'Tower sees who approved each authenticator, and that approvals made with two-factor optional are unconfirmed');
select test.as_('postgres');
create temp table approve_log_before as select count(*) n from public.admin_audit_log where action = 'admin_mfa_factor_approved';
grant select on approve_log_before to authenticated;
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000a7');
select test.as_('postgres');
select test.ok((select count(*) from public.admin_audit_log where action = 'admin_mfa_factor_approved') = (select n from approve_log_before)
               and (select confirmed_at is null from kova_private.admin_mfa_approvals where factor_id = 'f0000000-0000-0000-0000-0000000000a7'),
               'approving an already approved authenticator while two-factor is optional changes nothing and logs nothing');
drop table approve_log_before;
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.err($$select public.admin_set_require_mfa(true)$$, '42501', 'approvals made while two-factor was optional must be confirmed by name');
select test.err($$select public.admin_set_require_mfa(true, array['f0000000-0000-0000-0000-0000000000a1', 'f0000000-0000-0000-0000-0000000000a2',
                  'f0000000-0000-0000-0000-0000000000a3', 'f0000000-0000-0000-0000-0000000000d1']::uuid[])$$, '42501',
                'an approval the owner did not confirm (the stolen-password phone) refuses the switch');
select test.err($$select public.admin_set_require_mfa(true, array['f0000000-0000-0000-0000-0000000000a1', 'f0000000-0000-0000-0000-0000000000a2',
                  'f0000000-0000-0000-0000-0000000000a3', 'f0000000-0000-0000-0000-0000000000d1', null]::uuid[])$$, '22023',
                'a null in the confirmed list is refused (it would make "not listed" unknown and skip the check)');
select test.as_('postgres');
select test.ok((select value from kova_private.settings where key = 'require_admin_mfa') = 'false'
               and (select count(*) from kova_private.admin_mfa_approvals where confirmed_at is null) = 5, 'and nothing was switched or confirmed');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
-- The owner removes the phone they do not recognise (System → Security, through Supabase Auth).
select test.as_('postgres');
delete from auth.mfa_factors where id = 'f0000000-0000-0000-0000-0000000000a7';
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select public.admin_set_require_mfa(true, array['f0000000-0000-0000-0000-0000000000a1', 'f0000000-0000-0000-0000-0000000000a2',
                  'f0000000-0000-0000-0000-0000000000a3', 'f0000000-0000-0000-0000-0000000000d1']::uuid[]);
select public.admin_set_require_mfa(true);
select test.ok((select bool_and(confirmed) from public.admin_mfa_factors() where approved), 'switching on confirms the listed approvals');
-- Defence in depth: an unconfirmed approval that reaches the table while two-factor is required (written by hand,
-- or left by an older revision) does not open Tower.
select test.as_('postgres');
update kova_private.admin_mfa_approvals set confirmed_at = null where factor_id = 'f0000000-0000-0000-0000-0000000000a2';
select test.as_('00000000-0000-0000-0000-0000000000a2', 'aal2');
select test.ok(not public.is_admin() and not (public.admin_mfa_status() ->> 'approved')::boolean, 'an unconfirmed approval does not count while two-factor is required');
select test.ok((public.admin_mfa_status() ->> 'unapproved')::int = 1
               and not coalesce((public.admin_mfa_status() -> 'approved_factors')::jsonb ? 'f0000000-0000-0000-0000-0000000000a2', false),
               'admin_mfa_status counts the unconfirmed approval as waiting, the same rule as approved_factors');
select test.as_('postgres');
update kova_private.admin_mfa_approvals set confirmed_at = now() where factor_id = 'f0000000-0000-0000-0000-0000000000a2';
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.as_('postgres');
select test.ok((select value from kova_private.settings where key = 'require_admin_mfa') = 'true', 'an owner with aal2 can require MFA once every admin''s factors are approved');
select test.ok((select count(*) from kova_private.admin_mfa_approvals) = 4
               and not exists (select 1 from kova_private.admin_mfa_approvals where factor_id in ('f0000000-0000-0000-0000-0000000000f1', 'f0000000-0000-0000-0000-0000000000a9')),
               'switching MFA on (twice) approves nothing by itself');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal1');
select test.ok(not public.is_admin() and not public.admin_can_write() and not public.admin_is_owner(), 'with MFA required an aal1 session is not an admin');
select test.ok((public.admin_mfa_status() ->> 'listed')::boolean and (public.admin_mfa_status() ->> 'required')::boolean, 'admin_mfa_status tells Tower to ask for a code');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.ok(public.is_admin() and public.admin_is_owner() and (public.admin_mfa_status() ->> 'approved')::boolean, 'an aal2 session with an approved factor is an admin');
-- An owner adding a second phone under required two-factor is out of Tower until it is approved, but can approve
-- it from a session through their approved phone (otherwise a sole owner would be locked out).
select test.as_('postgres');
insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('f0000000-0000-0000-0000-0000000000a6', '00000000-0000-0000-0000-0000000000a1', 'a1 second phone', 'verified');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2', '203.0.113.9', 'f0000000-0000-0000-0000-0000000000a1');
select test.ok(not public.is_admin(), 'a new unapproved phone holds the owner''s Tower access');
select test.ok((public.admin_mfa_status() ->> 'can_approve')::boolean, 'admin_mfa_status tells Tower the owner can approve it from here');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal1');
select test.ok((public.admin_mfa_status() -> 'approved_factors')::jsonb = '["f0000000-0000-0000-0000-0000000000a1"]'::jsonb,
               'before the code, Tower learns which of the caller''s own factors is approved (so it challenges that one)');
select test.err($$select * from public.admin_mfa_factors()$$, '42501', 'an owner with only a password cannot list authenticators while two-factor is required');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2', '203.0.113.9', 'f0000000-0000-0000-0000-0000000000a6');
select test.err($$select * from public.admin_mfa_factors()$$, '42501', 'nor from a session through the waiting factor itself');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2', '203.0.113.9', 'f0000000-0000-0000-0000-0000000000a1');
select test.ok(exists (select 1 from public.admin_mfa_factors() where factor_id = 'f0000000-0000-0000-0000-0000000000a6' and not approved), 'the owner still sees the waiting phone');
select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000a6');
select test.ok(public.is_admin() and exists (select 1 from public.admin_mfa_factors() where factor_id = 'f0000000-0000-0000-0000-0000000000a6' and approved and confirmed),
               'and approves it from the approved phone''s session (confirmed, since two-factor is required)');
select test.as_('postgres');
create temp table approve_log_required as select count(*) n, (select confirmed_at from kova_private.admin_mfa_approvals where factor_id = 'f0000000-0000-0000-0000-0000000000a6') c
  from public.admin_audit_log where action = 'admin_mfa_factor_approved';
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2', '203.0.113.9', 'f0000000-0000-0000-0000-0000000000a1');
select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000a6');
select test.as_('postgres');
select test.ok((select count(*) from public.admin_audit_log where action = 'admin_mfa_factor_approved') = (select n from approve_log_required)
               and (select confirmed_at from kova_private.admin_mfa_approvals where factor_id = 'f0000000-0000-0000-0000-0000000000a6') = (select c from approve_log_required),
               'approving an already confirmed authenticator while two-factor is required changes nothing and logs nothing');
drop table approve_log_required;
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2', '203.0.113.9', 'f0000000-0000-0000-0000-0000000000a1');
select test.as_('00000000-0000-0000-0000-0000000000a2', 'aal2');
select test.err($$select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000a6')$$, '42501', 'that path is for owners only');
-- An owner granted while two-factor is required, with no factor yet: someone with their password enrols one and
-- reaches aal2 with it, but cannot approve it themselves.
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select public.admin_grant('00000000-0000-0000-0000-0000000000b3', 'owner');
select test.as_('postgres');
insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('f0000000-0000-0000-0000-0000000000b3', '00000000-0000-0000-0000-0000000000b3', 'b3 phone', 'verified');
select test.as_('00000000-0000-0000-0000-0000000000b3', 'aal2', '203.0.113.9', 'f0000000-0000-0000-0000-0000000000b3');
select test.ok(not (public.admin_mfa_status() ->> 'can_approve')::boolean, 'a new owner with no approved factor is not offered self-approval');
select test.err($$select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000b3')$$, '42501', 'nor can they approve their first factor themselves while two-factor is required');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select public.admin_revoke('00000000-0000-0000-0000-0000000000b3');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.as_('00000000-0000-0000-0000-0000000000a3', 'aal1');
select test.err($$select public.delete_my_account()$$, '42501', 'with MFA required an aal1 admin session cannot delete the account');
-- Someone with a3's password enrols their own authenticator (Supabase allows that from aal1 once a3 has none,
-- and here even alongside a3's own) and reaches aal2 with it.
select test.as_('postgres');
insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('f0000000-0000-0000-0000-00000000bad1', '00000000-0000-0000-0000-0000000000a3', 'attacker', 'verified');
select test.as_('00000000-0000-0000-0000-0000000000a3', 'aal2');
select test.ok(not public.is_admin(), 'an authenticator no owner approved does not open Tower, even at aal2');
select test.ok(not (public.admin_mfa_status() ->> 'approved')::boolean and (public.admin_mfa_status() ->> 'unapproved')::int = 1, 'admin_mfa_status says the account waits for approval');
select test.err($$select public.delete_my_account()$$, '42501', 'nor can it delete the admin account');
select test.as_('00000000-0000-0000-0000-0000000000a2', 'aal2');
select test.ok(exists (select 1 from public.admin_mfa_factors() where factor_id = 'f0000000-0000-0000-0000-00000000bad1' and not approved), 'admins see the unapproved authenticator');
select test.err($$select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-00000000bad1')$$, '42501', 'editors cannot approve authenticators');
select test.err($$select public.admin_reject_mfa_factor('f0000000-0000-0000-0000-00000000bad1')$$, '42501', 'editors cannot remove authenticators');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select public.admin_reject_mfa_factor('f0000000-0000-0000-0000-00000000bad1');
select test.as_('postgres');
select test.ok(not exists (select 1 from auth.mfa_factors where id = 'f0000000-0000-0000-0000-00000000bad1')
               and not exists (select 1 from auth.sessions where user_id = '00000000-0000-0000-0000-0000000000a3'),
               'an owner removes the unknown authenticator and signs that admin out everywhere');
select test.ok(exists (select 1 from public.admin_audit_log where action = 'admin_mfa_factor_removed'), 'removal is audited');
select test.as_('00000000-0000-0000-0000-0000000000a3', 'aal2');
select test.ok(public.is_admin(), 'with only the approved authenticator left, the admin is back');
-- A new phone (or a new admin) waits for an owner.
select test.as_('postgres');
insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('f0000000-0000-0000-0000-0000000000a4', '00000000-0000-0000-0000-0000000000a3', 'a3 new phone', 'verified');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.err($$select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000f1')$$, 'P0002', 'unverified factors cannot be approved');
select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000a4');
select test.as_('00000000-0000-0000-0000-0000000000a3', 'aal2');
select test.ok(public.is_admin(), 'an approved new authenticator opens Tower');
-- A token made with a factor that is later removed stops counting, even with another approved factor left.
select test.as_('00000000-0000-0000-0000-0000000000a3', 'aal2', '203.0.113.9', 'f0000000-0000-0000-0000-0000000000a3');
select test.ok(public.is_admin(), 'a session through the first phone works');
select test.as_('postgres');
delete from auth.mfa_factors where id = 'f0000000-0000-0000-0000-0000000000a3';
select set_config('request.jwt.claims', json_build_object('sub', '00000000-0000-0000-0000-0000000000a3', 'role', 'authenticated', 'aal', 'aal2',
                  'session_id', md5('00000000-0000-0000-0000-0000000000a3:session')::uuid)::text, true);
set local role authenticated;
select test.ok(not public.is_admin(), 'once that phone is removed, its aal2 token no longer counts');
select test.as_('00000000-0000-0000-0000-0000000000a3', 'aal2', '203.0.113.9', 'f0000000-0000-0000-0000-0000000000a4');
select test.ok(public.is_admin(), 'a session through the remaining approved phone does');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select public.admin_grant('00000000-0000-0000-0000-0000000000b4', 'viewer');
select test.as_('postgres');
insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('f0000000-0000-0000-0000-0000000000b4', '00000000-0000-0000-0000-0000000000b4', 'b4 phone', 'verified');
select test.as_('00000000-0000-0000-0000-0000000000b4', 'aal2');
select test.ok(not public.is_admin(), 'a new admin granted while MFA is required waits for an owner to approve their authenticator');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select public.admin_approve_mfa_factor('f0000000-0000-0000-0000-0000000000b4');
select test.as_('00000000-0000-0000-0000-0000000000b4', 'aal2');
select test.ok(public.is_admin(), 'then the new admin is in');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select public.admin_revoke('00000000-0000-0000-0000-0000000000b4');
select test.as_('postgres');
select test.ok(not exists (select 1 from kova_private.admin_mfa_approvals where user_id = '00000000-0000-0000-0000-0000000000b4'), 'approvals end with admin access');
select test.ok(exists (select 1 from pg_constraint where conrelid = 'kova_private.admin_mfa_approvals'::regclass and contype = 'f'
                        and confrelid = 'public.admin_users'::regclass and confdeltype = 'c')
               and not exists (select 1 from pg_constraint where conrelid = 'kova_private.admin_mfa_approvals'::regclass and contype = 'f'
                        and confrelid = 'auth.users'::regclass and conkey = (select array_agg(attnum) from pg_attribute
                                where attrelid = 'kova_private.admin_mfa_approvals'::regclass and attname = 'user_id'))
               and not exists (select 1 from pg_trigger where tgrelid = 'public.admin_users'::regclass and tgname = 'drop_mfa_approvals')
               and to_regprocedure('kova_private.drop_mfa_approvals()') is null
               and not exists (select 1 from kova_private.admin_mfa_approvals a where not exists (select 1 from public.admin_users u where u.user_id = a.user_id)),
               'approvals are keyed to admin_users (earlier revisions upgraded, orphans dropped)');
select test.as_('00000000-0000-0000-0000-0000000000b2', 'aal1');
select test.ok(not (public.admin_mfa_status() ->> 'listed')::boolean, 'drivers are unaffected by the admin MFA rule');
select test.as_('00000000-0000-0000-0000-0000000000a2', 'aal2');
select test.err($$select public.admin_set_require_mfa(false)$$, '42501', 'editors cannot change the MFA rule');
select test.as_('postgres');
update kova_private.settings set value = 'false' where key = 'require_admin_mfa';

-- =====================================================================================================
-- 8. Grants
-- =====================================================================================================
-- Effective privileges, per role, equal the reviewed list exactly (and no overload of a listed name sneaks in).
create temp table granted as
    select r.role, p.oid::regprocedure::text as routine from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     cross join (values ('anon'), ('authenticated')) r(role)
     where n.nspname in ('public', 'kova_private', 'kova_policy') and has_function_privilege(r.role, p.oid, 'execute');
create temp table expected as
    select r.role, to_regprocedure(g.sig)::text as routine from kova_private.api_grants() g
     cross join (values ('anon'), ('authenticated')) r(role)
     where to_regprocedure(g.sig) is not null and r.role = any(string_to_array(replace(g.grantees, ' ', ''), ','));
select test.ok(not exists ((select * from granted except select * from expected) union all (select * from expected except select * from granted)),
    'API roles execute exactly the reviewed signatures: ' || coalesce((select string_agg(role || ' ' || routine, ', ')
      from ((select *, '+' from granted except select *, '+' from expected) union all (select *, '-' from expected except select *, '-' from granted)) d), 'ok'));
select test.ok(not has_function_privilege('authenticated', 'public.admin_log(text, text, text, jsonb)', 'execute'), 'admin_log is internal');
select test.ok(not has_function_privilege('authenticated', 'public.admin_ungated_probe()', 'execute'), 'an admin_* function without a role check is not granted');
select test.ok(not has_function_privilege('authenticated', 'public.admin_comment_probe()', 'execute'),
               'an admin_* function whose role check is only in a comment is not granted');
select test.ok(not has_function_privilege('authenticated', 'public.admin_list(integer)', 'execute'),
               'an unreviewed overload of a granted name is not granted');
select test.ok((select array_agg(routine order by routine) from kova_private.unreviewed_routines())
               @> array['public.admin_comment_probe()', 'public.admin_list(integer)', 'public.admin_ungated_probe()'],
               'unreviewed routines are reported for manual review');
create function public.push_test_allowed(who text) returns boolean language sql as $$ select false $$;
select test.ok((select count(*) from kova_private.unreviewed_routines() where routine = 'public.push_test_allowed(text)') = 1
               and (select count(*) from kova_private.unreviewed_routines() where routine = 'public.push_test_allowed(uuid)') = 0,
               'the review list matches exact signatures: a new overload of a reviewed internal name is reported');
drop function public.push_test_allowed(text);
select test.ok(to_regprocedure('public.feedback_screenshot_slot_open(text)') is null and to_regprocedure('public.feedback_screenshot_referenced(text)') is null
               and to_regprocedure('public.feedback_screenshot_deletable(text)') is null, 'Storage policy helpers are not in the API schema');
select test.ok(has_function_privilege('anon', 'kova_policy.feedback_screenshot_slot_open(text)', 'execute')
               and not has_function_privilege('anon', 'kova_policy.feedback_screenshot_referenced(text)', 'execute')
               and not has_function_privilege('anon', 'kova_policy.feedback_screenshot_deletable(text)', 'execute')
               and has_function_privilege('authenticated', 'kova_policy.feedback_screenshot_deletable(text)', 'execute'),
               'signed-out callers can run only the upload policy helper');
select test.ok(not has_function_privilege('authenticated', 'public.push_test_allowed(uuid)', 'execute') and has_function_privilege('service_role', 'public.push_test_allowed(uuid)', 'execute'),
               'only the service role spends push test allowances');
select test.as_('service');
select test.ok((select bool_and(public.push_test_allowed('00000000-0000-0000-0000-0000000000a1')) from generate_series(1, 5))
               and not public.push_test_allowed('00000000-0000-0000-0000-0000000000a1')
               and public.push_test_allowed('00000000-0000-0000-0000-0000000000a2'), 'push tests: five an hour per admin');
select test.ok((select bool_and(public.tiles_check_allowed('00000000-0000-0000-0000-0000000000a1')) from generate_series(1, 60)), 'tile checks: sixty an hour per admin');
select test.ok(not public.tiles_check_allowed('00000000-0000-0000-0000-0000000000a1'), 'the sixty-first is refused');
select test.ok(public.tiles_check_allowed('00000000-0000-0000-0000-0000000000a2') and not public.tiles_check_allowed(null), 'counted per admin; no account, no check');
select test.as_('postgres');
-- A rolling hour, not a clock-hour bucket: sixty checks made 50 minutes ago (in the previous UTC hour, for
-- most of the day) still count, so no second burst of sixty fits around an hour boundary.
delete from kova_private.tile_checks;
insert into kova_private.tile_checks (user_id, at) select '00000000-0000-0000-0000-0000000000a1', now() - interval '50 minutes' from generate_series(1, 60);
select test.as_('service');
select test.ok(not public.tiles_check_allowed('00000000-0000-0000-0000-0000000000a1'), 'tile checks: sixty from 50 minutes ago still fill the rolling hour');
select test.as_('postgres');
update kova_private.tile_checks set at = now() - interval '61 minutes' where user_id = '00000000-0000-0000-0000-0000000000a1';
insert into kova_private.tile_checks (user_id, at) select '00000000-0000-0000-0000-0000000000a1', now() - interval '5 minutes' from generate_series(1, 59);
select test.as_('service');
select test.ok(public.tiles_check_allowed('00000000-0000-0000-0000-0000000000a1') and not public.tiles_check_allowed('00000000-0000-0000-0000-0000000000a1'),
               'checks older than an hour stop counting, each on its own time (59 recent plus one more, then refused)');
select test.as_('postgres');
select test.ok(not exists (select 1 from kova_private.tile_checks where at <= now() - interval '1 hour'), 'expired tile checks are deleted');
select test.ok(not has_table_privilege('authenticated', 'kova_private.tile_checks', 'select') and not has_table_privilege('anon', 'kova_private.tile_checks', 'insert'),
               'the API roles cannot read or write tile checks');
-- tower-tiles needs an aal2 session even while two-factor is optional for the rest of Tower (it is off here).
select test.ok((select value from kova_private.settings where key = 'require_admin_mfa') = 'false', 'two-factor is optional at this point');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal1');
select test.ok(public.is_admin() and not public.admin_tiles_ok(), 'tower-tiles: an owner on a first-factor session is an admin but refused');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.ok(public.admin_tiles_ok(), 'tower-tiles: the owner on an aal2 session is allowed');
-- The same MFA model as the rest of Tower (session_factor_approved): a verified factor no owner approved
-- opens nothing, neither as the session's factor nor beside an approved one.
select test.as_('postgres');
insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('00000000-0000-0000-0000-0000000071e1', '00000000-0000-0000-0000-0000000000a1', 'unapproved tiles phone', 'verified');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2', '203.0.113.9', '00000000-0000-0000-0000-0000000071e1');
select test.ok(public.is_admin() and not public.admin_tiles_ok(), 'tower-tiles: an aal2 session through a verified but unapproved factor is refused');
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.ok(not public.admin_tiles_ok(), 'tower-tiles: an aal2 session through an approved factor is refused while another verified factor is unapproved');
select test.as_('postgres');
delete from auth.mfa_factors where id = '00000000-0000-0000-0000-0000000071e1';
select test.as_('00000000-0000-0000-0000-0000000000a1', 'aal2');
select test.ok(public.admin_tiles_ok(), 'tower-tiles: allowed again once only approved factors remain');
select test.as_('postgres');
update auth.sessions set aal = 'aal1' where id = md5('00000000-0000-0000-0000-0000000000a1:session')::uuid;
select set_config('request.jwt.claims', json_build_object('sub', '00000000-0000-0000-0000-0000000000a1', 'role', 'authenticated', 'aal', 'aal2',
                                                          'session_id', md5('00000000-0000-0000-0000-0000000000a1:session')::uuid)::text, true);
set local role authenticated;
select test.ok(not public.admin_tiles_ok(), 'tower-tiles: an aal2 token whose session has dropped to aal1 is refused');
select test.as_('00000000-0000-0000-0000-0000000000b1', 'aal2');
select test.ok(not public.admin_tiles_ok(), 'tower-tiles: an app user is refused');
select test.as_('postgres');
select test.ok(has_function_privilege('authenticated', 'public.admin_tiles_ok()', 'execute') and not has_function_privilege('anon', 'public.admin_tiles_ok()', 'execute')
               and to_regprocedure('kova_private.session_aal2()') is null
               and pg_get_functiondef('public.admin_tiles_ok()'::regprocedure) like '%kova_private.session_factor_approved()%',
               'admin_tiles_ok is for signed-in callers only and uses session_factor_approved (the any-factor session_aal2 is gone)');
select test.ok(not has_function_privilege('authenticated', 'public.tiles_check_allowed(uuid)', 'execute') and not has_function_privilege('anon', 'public.tiles_check_allowed(uuid)', 'execute')
               and has_function_privilege('service_role', 'public.tiles_check_allowed(uuid)', 'execute')
               and not exists (select 1 from kova_private.unreviewed_routines() where routine = 'public.tiles_check_allowed(uuid)'),
               'only the service role (tower-tiles) spends tile checks, and it is on the reviewed list');
create function public.zz_new_function() returns int language sql as 'select 1';
select test.ok(not has_function_privilege('anon', 'public.zz_new_function()', 'execute') and not has_function_privilege('authenticated', 'public.zz_new_function()', 'execute'),
               'new functions are not executable by API roles by default');
select test.ok(not exists (select 1 from information_schema.role_table_grants g where g.table_schema = 'public' and g.grantee in ('anon', 'authenticated')
                           and g.privilege_type in ('TRUNCATE', 'REFERENCES', 'TRIGGER')), 'API roles hold no TRUNCATE/REFERENCES/TRIGGER in public');
select test.ok(not has_table_privilege('anon', 'public.enforcement_cameras', 'insert') and not has_table_privilege('authenticated', 'public.enforcement_cameras', 'delete')
               and not has_table_privilege('anon', 'public.speed_limit_segments', 'update'), 'tables without write policies grant no writes');
select test.ok(has_table_privilege('authenticated', 'public.venues', 'update') and has_table_privilege('authenticated', 'public.sync_snapshots', 'insert'),
               'tables with write policies keep their grants');
select test.as_('anon');
select test.ok(test.count('select key, value from public.app_config') > 0, 'anon reads app_config key and value');
select test.err($$select description from public.app_config$$, '42501', 'anon cannot read other app_config columns');
select test.err($$select * from public.sync_snapshots$$, '42501', 'anon has no access to sync_snapshots');

-- =====================================================================================================
-- 9. Boxes, sync, check-ins, coverage, account deletion
-- =====================================================================================================
select test.err($$select public.speed_limits_in_box(28, -82, 28.7, -81.9)$$, '22023', 'speed limit boxes over 0.6 degrees are refused');
select test.err($$select public.speed_limits_in_box('NaN', -82, 28.1, -81.9)$$, '22023', 'non-finite corners are refused');
select test.err($$select public.speed_limits_in_box(28.5, -82, 28.1, -81.9)$$, '22023', 'reversed corners are refused');
select test.ok(public.speed_limits_in_box(28, -82, 28.5, -81.5) = '[]'::jsonb, 'a 0.5 degree box works');
select test.err($$select public.cameras_in_box(38, -77.5, 38.7, -77)$$, '22023', 'camera boxes over 0.6 degrees are refused');
select test.ok(public.cameras_in_box(38.8, -77.1, 39, -76.9)::text = '[]', 'a small camera box works');

select test.as_('00000000-0000-0000-0000-0000000000b1');
select test.err($$insert into public.sync_snapshots (user_id, favorites, recents, updated_at) values ('00000000-0000-0000-0000-0000000000b1', '[]', '[]', now() + interval '10 years')
on conflict (user_id) do update set favorites = excluded.favorites, updated_at = excluded.updated_at$$, '23514', 'a sync time from a fast clock is refused (23514), never stored or clamped');
select test.ok((select updated_at <= now() from public.sync_snapshots), 'sync updated_at never lands in the future');
select test.err($$update public.sync_snapshots set favorites = '[]', updated_at = updated_at - interval '1 hour'$$, '40001', 'an older sync write is refused as stale (40001)');
select test.err($$update public.sync_snapshots set favorites = (select jsonb_agg(repeat(md5(g::text), 40)) from generate_series(1, 2000) g), updated_at = now() + interval '1 minute'$$,
                '23514', 'oversized sync snapshots are refused');

select public.report_client('99999999-9999-9999-9999-999999999999', 'ios', '1.0.0', '84', '27.1', 'production', array['features.carplay']);
select test.as_('00000000-0000-0000-0000-0000000000b2');
select public.report_client('99999999-9999-9999-9999-999999999999', 'android', '9.9.9', '1', 'x', 'production', null);
select test.as_('anon');
select public.report_client('99999999-9999-9999-9999-999999999999', 'ios', '1.0.1', '85', '27.1', 'production', null);
select test.as_('postgres');
select test.ok((select user_id = '00000000-0000-0000-0000-0000000000b1' and platform = 'ios' from public.app_clients where install_id = '99999999-9999-9999-9999-999999999999'),
               'another account cannot take over an install');
select test.ok((select bool_and(user_id = '00000000-0000-0000-0000-0000000000b1') from public.app_client_days where install_id = '99999999-9999-9999-9999-999999999999'),
               'daily rows keep the install''s account');
select test.as_('anon', 'aal1', '192.0.2.50');
do $$ declare i integer; begin for i in 1..40 loop perform public.report_client('aaaaaaaa-9999-9999-9999-999999999999', 'web', '1.0.' || i, '90', 'x'); end loop; end $$;
select test.as_('postgres');
-- The first check-in creates the install (no per-install counter yet); 30 more are counted, the rest ignored.
select test.ok((select app_version from public.app_clients where install_id = 'aaaaaaaa-9999-9999-9999-999999999999') = '1.0.31', 'check-ins over 30 an hour per install are ignored');
create temp table global_before as select coalesce(sum(hits), 0) as n from kova_private.rate_hits where key = 'client:global:anon';
select test.as_('anon', 'aal1', '192.0.2.62');
do $$ declare i integer; begin for i in 1..10 loop perform public.report_client('aaaaaaaa-9999-9999-9999-999999999999', 'web', '9.9.' || i, '90', 'x'); end loop; end $$;
select test.as_('postgres');
select test.ok((select coalesce(sum(hits), 0) from kova_private.rate_hits where key = 'client:global:anon') = (select n from global_before),
               'check-ins refused for their install do not spend the shared daily allowance');
-- A caller over its own limit cannot grow the limiter table with made-up install ids.
select test.as_('anon', 'aal1', '192.0.2.60');
do $$ declare i integer; begin for i in 1..60 loop perform public.report_client(gen_random_uuid(), 'web', '1.0.0', '90', 'x'); end loop; end $$;
select test.as_('postgres');
create temp table counters_before as select count(*) as n from kova_private.rate_hits;
select test.as_('anon', 'aal1', '192.0.2.60');
do $$ declare i integer; begin for i in 1..25 loop perform public.report_client(gen_random_uuid(), 'web', '1.0.0', '90', 'x'); end loop; end $$;
select test.as_('postgres');
select test.ok((select count(*) from kova_private.rate_hits) - (select n from counters_before) <= 1,
               'rejected check-ins add no per-install counters (added ' || ((select count(*) from kova_private.rate_hits) - (select n from counters_before)) || ')');
select test.ok((select count(*) from public.app_clients where install_id not in ('99999999-9999-9999-9999-999999999999', 'aaaaaaaa-9999-9999-9999-999999999999')) = 60,
               'and record nothing (60 admitted, 25 refused)');
select test.as_('anon', 'aal1', '192.0.2.61');
do $$ declare i integer; begin for i in 1..60 loop perform public.report_coverage(gen_random_uuid(), 'web', '1.0.0', '[]'::jsonb); end loop; end $$;
select test.as_('postgres');
truncate counters_before; insert into counters_before select count(*) from kova_private.rate_hits;
select test.as_('anon', 'aal1', '192.0.2.61');
do $$ declare i integer; begin for i in 1..25 loop perform public.report_coverage(gen_random_uuid(), 'web', '1.0.0', '[]'::jsonb); end loop; end $$;
select test.as_('postgres');
select test.ok((select count(*) from kova_private.rate_hits) = (select n from counters_before), 'rejected coverage calls add no per-install counters either');
select test.ok(not exists (select 1 from kova_private.rate_hits where key ~ '^(client|coverage):install:'
                             and regexp_replace(key, '^(client|coverage):install:[a-z]+:', '')::uuid not in (select install_id from public.app_clients)),
               'per-install counters exist only for known installs');
-- When the shared ceiling is full, even new caller keys leave no accounting rows.
update kova_private.rate_hits set hits = 500000 where key = 'client:global:anon';
truncate counters_before; insert into counters_before select count(*) from kova_private.rate_hits;
select test.as_('anon', 'aal1', '192.0.2.63');
select public.report_client(gen_random_uuid(), 'web', '1.0.0');
select test.as_('postgres');
select test.ok((select count(*) from kova_private.rate_hits) = (select n from counters_before),
               'a globally refused request cannot allocate a caller counter');
select test.as_('00000000-0000-0000-0000-0000000000b3');
select public.report_client('cccccccc-9999-9999-9999-999999999999', 'ios', '1.0.0');
select test.as_('postgres');
select test.ok(exists (select 1 from public.app_clients where install_id = 'cccccccc-9999-9999-9999-999999999999'),
               'a full signed-out ceiling leaves signed-in check-ins counted');
-- The install that signed-out calls used up above (30 an hour) still takes signed-in check-ins.
select test.as_('00000000-0000-0000-0000-0000000000b3');
select public.report_client('aaaaaaaa-9999-9999-9999-999999999999', 'web', '7.7.7', '90', 'x');
select test.as_('postgres');
select test.ok((select app_version from public.app_clients where install_id = 'aaaaaaaa-9999-9999-9999-999999999999') = '7.7.7',
               'signed-out calls cannot use up an install''s signed-in allowance');
-- The service role has its own class: its calls never spend the signed-out ceiling.
select test.as_('service');
select kova_private.enforce('svcprobe', 100, interval '1 hour', 1000);
select test.as_('postgres');
select test.ok(exists (select 1 from kova_private.rate_hits where key = 'svcprobe:global:service')
               and not exists (select 1 from kova_private.rate_hits where key = 'svcprobe:global:anon'), 'service-role calls are counted apart from signed-out apps');


select test.as_('anon', 'aal1', '192.0.2.51');
select public.report_coverage('bbbbbbbb-9999-9999-9999-999999999999', 'ios', '1.0',
    '[{"lat": 95, "lon": 10, "miles": 5}, {"lat": "x", "lon": 10, "miles": 5}, {"lat": 28.43, "lon": -81.31, "miles": 600, "limit_db": 900, "region": "FL"},
      {"lat": 28.53, "lon": -81.31, "miles": 600}, {"lat": 28.63, "lon": -81.31, "miles": 600}, {"lat": 28.7, "lon": -81.3, "miles": 3, "region": "<script>"}]'::jsonb);
select test.as_('postgres');
select test.ok((select count(*) from public.coverage_cells where install_id = 'bbbbbbbb-9999-9999-9999-999999999999') = 2, 'invalid coverage cells are skipped and a call stops at 1,000 miles');
select test.ok((select max(miles) <= 500 and sum(miles) <= 1000 and bool_and(miles_limit_db <= miles) from public.coverage_cells where install_id = 'bbbbbbbb-9999-9999-9999-999999999999'), 'coverage miles are bounded');
select test.ok((select sum(hits) from kova_private.rate_hits where key = 'coverage:cells:global:anon') >= 6, 'coverage also spends a daily cell allowance (cells sent, not calls)');
select test.err($$select public.report_coverage('bbbbbbbb-9999-9999-9999-999999999999', 'ios', '1.0', (select jsonb_agg(jsonb_build_object('lat', 1, 'lon', 1, 'miles', 1)) from generate_series(1, 101)))$$, '22023', 'more than 100 cells are refused');
-- An install bound to an account (report_client while signed in) takes coverage only from that account.
select test.as_('postgres');
insert into auth.users (id, email, created_at) values ('00000000-0000-0000-0000-0000000c0a01', 'coverage-owner@kova.test', now() - interval '30 days');
select test.as_('00000000-0000-0000-0000-0000000c0a01', 'aal1', '192.0.2.61');
select public.report_client('cccccccc-0000-0000-0000-0000000c0a01', 'ios', '1.0', '1', null, 'production');
select test.as_('anon', 'aal1', '192.0.2.62');
select public.report_coverage('cccccccc-0000-0000-0000-0000000c0a01', 'ios', '1.0',
    (select jsonb_agg(jsonb_build_object('lat', 10 + i / 10.0, 'lon', 10, 'miles', 1)) from generate_series(1, 100) i));
select test.as_('00000000-0000-0000-0000-0000000000a2', 'aal1', '192.0.2.63');
select public.report_coverage('cccccccc-0000-0000-0000-0000000c0a01', 'ios', '1.0', '[{"lat": 20, "lon": 20, "miles": 400}]'::jsonb);
select test.as_('postgres');
select test.ok((select count(*) from public.coverage_cells where install_id = 'cccccccc-0000-0000-0000-0000000c0a01') = 0,
               'signed-out callers and other accounts cannot write coverage for an install bound to an account');
select test.as_('00000000-0000-0000-0000-0000000c0a01', 'aal1', '192.0.2.61');
select public.report_coverage('cccccccc-0000-0000-0000-0000000c0a01', 'ios', '1.0', '[{"lat": 30, "lon": 30, "miles": 4}]'::jsonb);
select test.as_('postgres');
select test.ok((select count(*) = 1 and sum(miles) = 4 from public.coverage_cells where install_id = 'cccccccc-0000-0000-0000-0000000c0a01'),
               'the bound account still reports its own coverage');

select test.ok((select proconfig = array['search_path=""'] from pg_proc where oid = 'public.delete_my_account()'::regprocedure), 'delete_my_account pins search_path');
select test.ok((select proconfig = array['search_path=""'] from pg_proc where oid = 'public.speed_limits_in_box(double precision, double precision, double precision, double precision, integer)'::regprocedure), 'speed_limits_in_box pins search_path');
select test.ok(not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                            where n.nspname in ('public', 'kova_private') and p.prosecdef
                              and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%')),
               'every SECURITY DEFINER function in public and kova_private pins search_path');
select test.ok((select proconfig = array['search_path=public, extensions, pg_temp'] from pg_proc where oid = 'public.legacy_definer_probe()'::regprocedure),
               'a pre-0027 definer function gets the API path with pg_temp last');
select test.ok(not has_schema_privilege('anon', 'public', 'CREATE') and not has_schema_privilege('authenticated', 'public', 'CREATE'),
               'API roles cannot create objects in public');
select test.as_('00000000-0000-0000-0000-0000000000b5');
select test.as_('postgres');
delete from auth.sessions where user_id = '00000000-0000-0000-0000-0000000000b5';
select set_config('request.jwt.claims', json_build_object('sub', '00000000-0000-0000-0000-0000000000b5', 'role', 'authenticated', 'aal', 'aal1',
                  'session_id', md5('00000000-0000-0000-0000-0000000000b5:session')::uuid)::text, true);
set local role authenticated;
select test.err($$select public.delete_my_account()$$, '42501', 'a token whose session was signed out cannot delete the account');
select test.as_('postgres');
select test.ok(exists (select 1 from auth.users where id = '00000000-0000-0000-0000-0000000000b5'), 'the account is still there');
select test.as_('00000000-0000-0000-0000-0000000000b5');
select public.delete_my_account();
select test.as_('postgres');
select test.ok(not exists (select 1 from auth.users where id = '00000000-0000-0000-0000-0000000000b5'), 'delete_my_account still works');

-- A deleted account's feedback goes with it (text, contact, screenshot), on Tower's path and the app's.
select test.as_('postgres');
insert into auth.users (id, email, created_at) values
    ('00000000-0000-0000-0000-0000000000f7', 'gone-by-owner@example.com', now() - interval '20 days'),
    ('00000000-0000-0000-0000-0000000000f8', 'gone-by-self@example.com', now() - interval '20 days'),
    ('00000000-0000-0000-0000-0000000000f9', 'apple-user@example.com', now() - interval '20 days');
-- Rows as the apps leave them (screenshot already bound); the bind trigger is not under test here.
set local session_replication_role = replica;
insert into public.feedback (id, user_id, kind, message, contact, screenshot_path) values
    ('f7f7f7f7-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000f7', 'bug', 'owner-deleted secret text', 'gone-by-owner@example.com', 'f7f7f7f7-0000-0000-0000-000000000001.jpg'),
    ('f7f7f7f7-0000-0000-0000-000000000002', '00000000-0000-0000-0000-0000000000f7', 'idea', 'owner-deleted second text', null, null),
    ('f8f8f8f8-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000f8', 'bug', 'self-deleted secret text', 'gone-by-self@example.com', 'f8f8f8f8-0000-0000-0000-000000000001.jpg'),
    ('f9f9f9f9-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000f9', 'bug', 'apple user text', null, null);
set local session_replication_role = origin;
select test.as_('00000000-0000-0000-0000-0000000000a2');
select test.err($$select public.admin_delete_user('00000000-0000-0000-0000-0000000000f7')$$, '42501', 'only owners delete accounts');
select test.as_('00000000-0000-0000-0000-0000000000a1');
select public.admin_delete_user('00000000-0000-0000-0000-0000000000f7');
select test.as_('postgres');
select test.ok(not exists (select 1 from auth.users where id = '00000000-0000-0000-0000-0000000000f7'), 'admin_delete_user deletes the account');
select test.ok(not exists (select 1 from public.feedback where id::text like 'f7f7f7f7-%') and not exists (select 1 from public.feedback where message like 'owner-deleted%' or contact = 'gone-by-owner@example.com'),
               'admin_delete_user deletes the account''s feedback (text and contact), not just its user_id');
select test.ok(exists (select 1 from public.pending_screenshot_deletions where name = 'f7f7f7f7-0000-0000-0000-000000000001.jpg')
               and exists (select 1 from kova_private.screenshot_tombstones where name = 'f7f7f7f7-0000-0000-0000-000000000001.jpg'),
               'its screenshot is tombstoned and queued for removal from Storage');
select test.ok(not exists (select 1 from public.admin_audit_log where action = 'feedback_deleted' and target_id like 'f7f7f7f7-%')
               and not exists (select 1 from public.admin_audit_log where details::text like '%owner-deleted%'),
               'the audit log keeps no copy of the deleted messages');
select test.ok((select details ->> 'feedback' = '2' and details ->> 'email' like '%•••@%' from public.admin_audit_log where action = 'user_deleted' and target_id = '00000000-0000-0000-0000-0000000000f7'),
               'the deletion is audited with the feedback count and a masked e-mail');
select test.as_('00000000-0000-0000-0000-0000000000f8');
select public.delete_my_account();
select test.as_('postgres');
select test.ok(not exists (select 1 from public.feedback where id::text like 'f8f8f8f8-%' or contact = 'gone-by-self@example.com')
               and exists (select 1 from public.pending_screenshot_deletions where name = 'f8f8f8f8-0000-0000-0000-000000000001.jpg')
               and exists (select 1 from kova_private.screenshot_tombstones where name = 'f8f8f8f8-0000-0000-0000-000000000001.jpg'),
               'delete_my_account deletes the feedback too and queues its screenshot');
-- Where the iOS delete-account function is installed, Sign in with Apple accounts must use it.
insert into auth.identities (user_id, provider) values ('00000000-0000-0000-0000-0000000000f9', 'apple');
-- Stand-ins only where the iOS schema has not installed the real ones (run.sh also runs this file over the full
-- iOS schema, where they exist already and are what is tested).
do $$ begin
    if to_regprocedure('public.delete_account_queuing_revocation(uuid,uuid,text,text,text)') is null then
        create function public.delete_account_queuing_revocation(target uuid, caller_session_id uuid, caller_aal text, apple_client_id text default null, apple_refresh_token text default null)
        returns uuid language sql security definer set search_path = '' as $f$ select null::uuid $f$;
    end if;
    if to_regprocedure('public.authorize_account_deletion(uuid,uuid,text)') is null then
        create function public.authorize_account_deletion(target uuid, caller_session_id uuid, caller_aal text)
        returns void language plpgsql security definer set search_path = '' as $f$ begin end $f$;
    end if;
end $$;
revoke all on function public.authorize_account_deletion(uuid, uuid, text) from public, anon, authenticated;
revoke all on function public.delete_account_queuing_revocation(uuid, uuid, text, text, text) from public, anon, authenticated;
select test.ok(not exists (select 1 from kova_private.unreviewed_routines() where routine in
                   ('public.authorize_account_deletion(uuid,uuid,text)', 'public.delete_account_queuing_revocation(uuid,uuid,text,text,text)')),
               'the iOS delete-account routines are on the reviewed service-role list (no production warning)');
create function public.authorize_account_deletion(target uuid) returns void language sql as $$ select $$;
do $$ begin
    if to_regprocedure('public.queue_orphan_screenshots(integer)') is null then
        create function public.queue_orphan_screenshots(max_rows integer default 500) returns integer language sql security definer set search_path = '' as $f$ select 0 $f$;
    end if;
end $$;
revoke all on function public.queue_orphan_screenshots(integer) from public, anon, authenticated;
select test.ok(not exists (select 1 from kova_private.unreviewed_routines() where routine = 'public.queue_orphan_screenshots(integer)'),
               'the iOS orphan-screenshot sweep (queue_orphan_screenshots) is on the reviewed service-role list');
drop function public.queue_orphan_screenshots(integer);
select test.ok(exists (select 1 from kova_private.unreviewed_routines() where routine = 'public.authorize_account_deletion(uuid)'),
               'a different overload of them is still reported');
drop function public.authorize_account_deletion(uuid);
drop function public.authorize_account_deletion(uuid, uuid, text);
select test.as_('00000000-0000-0000-0000-0000000000f9');
select test.err($$select public.delete_my_account()$$, '42501', 'a Sign in with Apple account is sent to the delete-account function');
select test.as_('postgres');
select test.ok(exists (select 1 from auth.users where id = '00000000-0000-0000-0000-0000000000f9') and exists (select 1 from public.feedback where id = 'f9f9f9f9-0000-0000-0000-000000000001'),
               'and nothing of it is deleted');
select test.as_('00000000-0000-0000-0000-0000000000a1');
select test.err($$select public.admin_delete_user('00000000-0000-0000-0000-0000000000f9')$$, '42501', 'Tower refuses to delete a Sign in with Apple account (it cannot revoke the Apple grant)');
select test.as_('postgres');
select test.ok(exists (select 1 from auth.users where id = '00000000-0000-0000-0000-0000000000f9') and exists (select 1 from public.feedback where id = 'f9f9f9f9-0000-0000-0000-000000000001')
               and not exists (select 1 from public.admin_audit_log where action = 'user_deleted' and target_id = '00000000-0000-0000-0000-0000000000f9'),
               'and nothing of it is deleted or logged as deleted');
drop function public.delete_account_queuing_revocation(uuid, uuid, text, text, text);
select test.as_('00000000-0000-0000-0000-0000000000a1');
select public.admin_delete_user('00000000-0000-0000-0000-0000000000f9');
select test.as_('postgres');
select test.ok(not exists (select 1 from auth.users where id = '00000000-0000-0000-0000-0000000000f9') and not exists (select 1 from public.feedback where id = 'f9f9f9f9-0000-0000-0000-000000000001'),
               'without the iOS delete-account function (no Apple revocation to bypass) Tower deletes it');
select test.ok(exists (select 1 from pg_proc where proname = 'admin_delete_user' and prosrc like '%from auth.users where id = target for update%')
               and exists (select 1 from pg_proc where proname = 'delete_my_account' and prosrc like '%from auth.users where id = auth.uid() for update%'),
               'both deletions lock the account before sweeping its feedback (0027_feedback_delete_race_test.sh races it)');
select test.ok(not has_table_privilege('authenticated', 'public.pending_screenshot_deletions', 'select') and not has_table_privilege('anon', 'public.pending_screenshot_deletions', 'insert')
               and has_table_privilege('service_role', 'public.pending_screenshot_deletions', 'select,insert,update,delete'),
               'the screenshot deletion queue is service-role only');
select test.ok((select prosrc like '%set_config(''request.jwt.claims'', '''', true)%' and prosrc like '%coalesce(saved_claims, '''')%'
                        and prosrc like '%pending_screenshot_deletions%' and proconfig = array['search_path=""']
                   from pg_proc where oid = 'kova_private.forget_account_feedback(uuid)'::regprocedure),
               'an inherited forget_account_feedback that kept the claims (fixtures/before_0027.sql) is replaced by the one that clears and restores them in its body (no superuser-only SET clause)');
-- Clears the caller's claims while it runs (so the audit trigger logs nothing) and puts them back afterwards
-- (delete_my_account deletes `auth.users where id = auth.uid()` right after the sweep; see 'delete_my_account
-- still works' above).
select set_config('request.jwt.claims', '{"sub": "00000000-0000-0000-0000-0000000000a1", "role": "authenticated"}', true),
       set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', true);
select kova_private.forget_account_feedback('00000000-0000-0000-0000-00000000c1a1');
select test.ok(current_setting('request.jwt.claims') = '{"sub": "00000000-0000-0000-0000-0000000000a1", "role": "authenticated"}'
               and current_setting('request.jwt.claim.sub') = '00000000-0000-0000-0000-0000000000a1' and current_setting('request.jwt.claim', true) is not distinct from '',
               'forget_account_feedback puts the caller''s claims back when it returns');
select set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
-- A failure inside the sweep that the caller catches: the cleared claims are undone with the aborted
-- subtransaction, so the caller's come back even though the restore at the end never ran.
create function test.boom() returns trigger language plpgsql as $$ begin raise exception 'boom' using errcode = 'P0001'; end $$;
insert into auth.users (id, email, created_at) values ('00000000-0000-0000-0000-00000000c1a2', 'boom@kova.test', now());
insert into public.feedback (id, user_id, kind, message) values ('c1a2c1a2-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000c1a2', 'bug', 'boom');
create trigger test_boom before delete on public.feedback for each row execute function test.boom();
select set_config('request.jwt.claims', '{"sub": "00000000-0000-0000-0000-0000000000a1", "role": "authenticated"}', true),
       set_config('request.jwt.claim', 'caller-claim', true), set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', true);
do $$ begin
    begin
        perform kova_private.forget_account_feedback('00000000-0000-0000-0000-00000000c1a2');
        raise exception 'the boom trigger did not fire';
    exception when sqlstate 'P0001' then null;
    end;
end $$;
select test.ok(current_setting('request.jwt.claims') = '{"sub": "00000000-0000-0000-0000-0000000000a1", "role": "authenticated"}'
               and current_setting('request.jwt.claim') = 'caller-claim' and current_setting('request.jwt.claim.sub') = '00000000-0000-0000-0000-0000000000a1'
               and exists (select 1 from public.feedback where id = 'c1a2c1a2-0000-0000-0000-000000000001'),
               'a caught failure inside forget_account_feedback leaves the caller''s three claims (and the feedback) as they were');
drop trigger test_boom on public.feedback;
select set_config('request.jwt.claims', '', true), set_config('request.jwt.claim', '', true), set_config('request.jwt.claim.sub', '', true);
select test.ok(not has_function_privilege('authenticated', 'kova_private.forget_account_feedback(uuid)', 'execute') and not has_function_privilege('anon', 'kova_private.forget_account_feedback(uuid)', 'execute'),
               'the API roles cannot call forget_account_feedback');

-- Tower's own feedback insert policy, whatever an earlier schema left (the iOS schema's called a kova_policy
-- helper that section 9 revokes, refusing every signed-in report with a screenshot).
select test.ok((select count(*) = 1 and bool_and(polname = 'Anyone can send feedback'
                       and pg_get_expr(polwithcheck, polrelid) like '%kova_policy.feedback_screenshot_owned_by_caller(screenshot_path, id)%')
                  from pg_policy where polrelid = 'public.feedback'::regclass and polcmd in ('a', '*')),
               'public.feedback has exactly one insert-capable policy (insert or FOR ALL), Tower''s, with the screenshot-ownership check');
select test.ok(not exists (select 1 from pg_policy where polrelid = 'public.feedback'::regclass and polname = 'Legacy feedback access'),
               'an inherited FOR ALL feedback policy (fixtures/before_0027.sql) is dropped, not OR''ed with Tower''s');
select test.ok(to_regprocedure('kova_policy.feedback_screenshot_uploaded_by_caller(text)') is null
               and not exists (select 1 from pg_policy where pg_get_expr(polwithcheck, polrelid) like '%uploaded_by_caller%'),
               'the iOS policy helper and any policy calling it are gone');
select test.ok(has_function_privilege('anon', 'kova_policy.feedback_screenshot_owned_by_caller(text,uuid)', 'execute')
               and has_function_privilege('authenticated', 'kova_policy.feedback_screenshot_owned_by_caller(text,uuid)', 'execute'),
               'the policy''s helper is executable by the roles the policy runs as');
set local session_replication_role = replica;
insert into storage.objects (bucket_id, name, owner_id) values
    ('feedback-screenshots', 'c0c0c0c0-0000-0000-0000-000000000001.jpg', '00000000-0000-0000-0000-0000000000b3'),
    ('feedback-screenshots', 'c0c0c0c0-0000-0000-0000-000000000002.jpg', '00000000-0000-0000-0000-0000000000b4');
insert into storage.objects (bucket_id, name) values ('feedback-screenshots', 'c0c0c0c0-0000-0000-0000-000000000003.jpg');
set local session_replication_role = origin;
select test.as_('00000000-0000-0000-0000-0000000000b3');
select test.ok(kova_policy.feedback_screenshot_owned_by_caller('c0c0c0c0-0000-0000-0000-000000000001.jpg', 'c0c0c0c0-0000-0000-0000-000000000001'),
               'ownership: Storage records the caller as the uploader');
select test.ok(not kova_policy.feedback_screenshot_owned_by_caller('c0c0c0c0-0000-0000-0000-000000000002.jpg', 'c0c0c0c0-0000-0000-0000-000000000002'),
               'ownership: another account''s upload is not the caller''s, even under the report''s own name');
select test.ok(not kova_policy.feedback_screenshot_owned_by_caller('c0c0c0c0-0000-0000-0000-000000000003.jpg', 'c0c0c0c0-0000-0000-0000-000000000003'),
               'ownership: a signed-out upload is not the caller''s');
select test.ok(kova_policy.feedback_screenshot_owned_by_caller('c0c0c0c0-0000-0000-0000-000000000009.jpg', 'c0c0c0c0-0000-0000-0000-000000000009')
               and not kova_policy.feedback_screenshot_owned_by_caller('c0c0c0c0-0000-0000-0000-000000000009.jpg', 'c0c0c0c0-0000-0000-0000-000000000008'),
               'ownership: with nothing stored, only the report''s own <id>.jpg name');
-- The policy itself refuses, with the bind trigger out of the way (it runs first and would drop the binding).
select test.as_('postgres');
alter table public.feedback disable trigger feedback_screenshot_bind;
select test.as_('00000000-0000-0000-0000-0000000000b3');
select test.err($$insert into public.feedback (id, kind, message, user_id, screenshot_path) values ('c0c0c0c0-0000-0000-0000-000000000002', 'bug', 'not mine', '00000000-0000-0000-0000-0000000000b3', 'c0c0c0c0-0000-0000-0000-000000000002.jpg')$$,
                '42501', 'the insert policy refuses a report naming another account''s screenshot');
insert into public.feedback (id, kind, message, user_id, screenshot_path) values ('c0c0c0c0-0000-0000-0000-000000000001', 'bug', 'mine', '00000000-0000-0000-0000-0000000000b3', 'c0c0c0c0-0000-0000-0000-000000000001.jpg');
select test.as_('postgres');
alter table public.feedback enable trigger feedback_screenshot_bind;
select test.ok(exists (select 1 from public.feedback where id = 'c0c0c0c0-0000-0000-0000-000000000001' and screenshot_path = 'c0c0c0c0-0000-0000-0000-000000000001.jpg'),
               'and files one naming the caller''s own upload');
-- Signed out (user_id null), the policy is the backstop too: only the report's own '<id>.jpg', stored with no
-- uploader and the digest of this request's x-kova-screenshot-proof, the bind trigger's rule. Checked with the bind
-- trigger disabled, so the policy alone decides.
select test.ok(has_function_privilege('anon', 'kova_policy.feedback_screenshot_anonymous_proof(text,uuid)', 'execute')
               and has_function_privilege('authenticated', 'kova_policy.feedback_screenshot_anonymous_proof(text,uuid)', 'execute')
               and (select pg_get_expr(polwithcheck, polrelid) like '%kova_policy.feedback_screenshot_anonymous_proof(screenshot_path, id)%'
                      from pg_policy where polrelid = 'public.feedback'::regclass and polname = 'Anyone can send feedback'),
               'the insert policy checks a signed-out report''s screenshot proof, through a reviewed helper the policy''s roles can run');
set local session_replication_role = replica;
insert into storage.objects (bucket_id, name, owner_id, user_metadata) values
    ('feedback-screenshots', 'c0c0c0c0-0000-0000-0000-000000000011.jpg', null, jsonb_build_object('kova_feedback_proof', encode(sha256('c0c0c0c0c0c0c0c0c0c0c0c0c0c0c011'::bytea), 'hex'))),
    ('feedback-screenshots', 'c0c0c0c0-0000-0000-0000-000000000012.jpg', null, jsonb_build_object('kova_feedback_proof', encode(sha256('c0c0c0c0c0c0c0c0c0c0c0c0c0c0c012'::bytea), 'hex'))),
    ('feedback-screenshots', 'c0c0c0c0-0000-0000-0000-000000000013.jpg', '00000000-0000-0000-0000-0000000000b4', jsonb_build_object('kova_feedback_proof', encode(sha256('c0c0c0c0c0c0c0c0c0c0c0c0c0c0c013'::bytea), 'hex')));
set local session_replication_role = origin;
alter table public.feedback disable trigger feedback_screenshot_bind;
select test.as_('anon', 'aal1', '198.51.100.71');
select set_config('request.headers', '{"cf-connecting-ip":"198.51.100.71","x-kova-screenshot-proof":"c0c0c0c0c0c0c0c0c0c0c0c0c0c0c099"}', true);
select test.err($$insert into public.feedback (id, kind, message, screenshot_path) values ('c0c0c0c0-0000-0000-0000-000000000012', 'bug', 'wrong proof', 'c0c0c0c0-0000-0000-0000-000000000012.jpg')$$,
                '42501', 'the insert policy refuses a signed-out report whose proof does not match the stored digest');
select test.as_('anon', 'aal1', '198.51.100.72');
select test.err($$insert into public.feedback (id, kind, message, screenshot_path) values ('c0c0c0c0-0000-0000-0000-000000000014', 'bug', 'no proof, nothing stored', 'c0c0c0c0-0000-0000-0000-000000000014.jpg')$$,
                '42501', 'the insert policy refuses a signed-out report naming its own <id>.jpg with no proof and nothing stored');
select test.as_('anon', 'aal1', '198.51.100.73');
select set_config('request.headers', '{"cf-connecting-ip":"198.51.100.73","x-kova-screenshot-proof":"c0c0c0c0c0c0c0c0c0c0c0c0c0c0c013"}', true);
select test.err($$insert into public.feedback (id, kind, message, screenshot_path) values ('c0c0c0c0-0000-0000-0000-000000000013', 'bug', 'an account''s upload', 'c0c0c0c0-0000-0000-0000-000000000013.jpg')$$,
                '42501', 'the insert policy refuses a signed-out report naming an account''s upload, even with its digest');
select test.as_('anon', 'aal1', '198.51.100.74');
select set_config('request.headers', '{"cf-connecting-ip":"198.51.100.74","x-kova-screenshot-proof":"c0c0c0c0c0c0c0c0c0c0c0c0c0c0c011"}', true);
select test.err($$insert into public.feedback (id, kind, message, screenshot_path) values ('c0c0c0c0-0000-0000-0000-000000000015', 'bug', 'another report''s shot', 'c0c0c0c0-0000-0000-0000-000000000011.jpg')$$,
                '42501', 'the insert policy refuses a signed-out report naming another report''s screenshot, even with its proof');
select test.as_('00000000-0000-0000-0000-0000000000b3');
select set_config('request.headers', '{"cf-connecting-ip":"198.51.100.75","x-kova-screenshot-proof":"c0c0c0c0c0c0c0c0c0c0c0c0c0c0c099"}', true);
select test.err($$insert into public.feedback (id, kind, message, screenshot_path) values ('c0c0c0c0-0000-0000-0000-000000000016', 'bug', 'signed in, no account named', 'c0c0c0c0-0000-0000-0000-000000000016.jpg')$$,
                '42501', 'the insert policy refuses a signed-in caller filing without an account and without the proof');
select test.as_('anon', 'aal1', '198.51.100.76');
select set_config('request.headers', '{"cf-connecting-ip":"198.51.100.76","x-kova-screenshot-proof":"c0c0c0c0c0c0c0c0c0c0c0c0c0c0c011"}', true);
insert into public.feedback (id, kind, message, screenshot_path) values ('c0c0c0c0-0000-0000-0000-000000000011', 'bug', 'proven', 'c0c0c0c0-0000-0000-0000-000000000011.jpg');
select test.as_('anon', 'aal1', '198.51.100.77');
insert into public.feedback (id, kind, message) values ('c0c0c0c0-0000-0000-0000-000000000017', 'bug', 'text only, no proof');
select test.as_('postgres');
alter table public.feedback enable trigger feedback_screenshot_bind;
select test.ok(exists (select 1 from public.feedback where id = 'c0c0c0c0-0000-0000-0000-000000000011' and user_id is null and screenshot_path = 'c0c0c0c0-0000-0000-0000-000000000011.jpg')
               and exists (select 1 from public.feedback where id = 'c0c0c0c0-0000-0000-0000-000000000017' and screenshot_path is null),
               'and files a signed-out report with its proven screenshot, and one with text only');
-- iOS leftovers: the signed-out helper (unused once Tower's policy replaces the iOS one) and the stand-alone
-- upload-limit trigger (Tower's kova_screenshot_upload counts uploads instead) are gone whatever the order.
select test.ok(to_regprocedure('kova_policy.feedback_screenshot_proven_anonymous(text,uuid)') is null,
               'the iOS proven_anonymous helper is gone (not left for review)');
select test.ok(not exists (select 1 from pg_trigger where tgrelid = 'storage.objects'::regclass and tgname = 'kova_limit_screenshot_uploads')
               and exists (select 1 from pg_trigger where tgrelid = 'storage.objects'::regclass and tgname = 'kova_screenshot_upload'),
               'Storage uploads are counted by Tower''s trigger alone, not the iOS stand-alone limit as well');

-- A deleted account's own screenshots are queued, and only those: what Storage records it as uploading
-- (bound or never bound to a report) and a report's own <id>.jpg with no other uploader. A path its legacy
-- report names that another account uploaded is left alone.
insert into auth.users (id, email, created_at) values
    ('00000000-0000-0000-0000-00000000c0f1', 'sweep-owner@example.com', now() - interval '20 days'),
    ('00000000-0000-0000-0000-00000000c0f2', 'sweep-other@example.com', now() - interval '20 days'),
    ('00000000-0000-0000-0000-00000000c0f3', 'auth-deleted@example.com', now() - interval '20 days');
set local session_replication_role = replica;
insert into storage.objects (bucket_id, name, owner_id) values
    ('feedback-screenshots', 'c1c1c1c1-0000-0000-0000-000000000001.jpg', '00000000-0000-0000-0000-00000000c0f1'),  -- bound, own
    ('feedback-screenshots', 'c1c1c1c1-0000-0000-0000-0000000000aa.jpg', '00000000-0000-0000-0000-00000000c0f1'),  -- own, no report
    ('feedback-screenshots', 'c1c1c1c1-0000-0000-0000-000000000002.jpg', '00000000-0000-0000-0000-00000000c0f2'),  -- own name, other uploader
    ('feedback-screenshots', 'someone-elses-legacy.jpg', '00000000-0000-0000-0000-00000000c0f2'),                  -- legacy path, other uploader
    ('feedback-screenshots', 'c3c3c3c3-0000-0000-0000-000000000001.jpg', '00000000-0000-0000-0000-00000000c0f3');
insert into public.feedback (id, user_id, kind, message, contact, screenshot_path) values
    ('c1c1c1c1-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000c0f1', 'bug', 'sweep one', null, 'c1c1c1c1-0000-0000-0000-000000000001.jpg'),
    ('c1c1c1c1-0000-0000-0000-000000000002', '00000000-0000-0000-0000-00000000c0f1', 'bug', 'sweep two', null, 'c1c1c1c1-0000-0000-0000-000000000002.jpg'),
    ('c1c1c1c1-0000-0000-0000-000000000003', '00000000-0000-0000-0000-00000000c0f1', 'bug', 'sweep three', null, 'someone-elses-legacy.jpg'),
    ('c3c3c3c3-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000c0f3', 'bug', 'auth-deleted secret text', 'auth-deleted@example.com', 'c3c3c3c3-0000-0000-0000-000000000001.jpg');
set local session_replication_role = origin;
select test.as_('00000000-0000-0000-0000-0000000000a1');
select public.admin_delete_user('00000000-0000-0000-0000-00000000c0f1');
select test.as_('postgres');
select test.ok(not exists (select 1 from public.feedback where id::text like 'c1c1c1c1-%'), 'the swept account''s reports are deleted');
select test.ok(exists (select 1 from public.pending_screenshot_deletions where name = 'c1c1c1c1-0000-0000-0000-000000000001.jpg')
               and exists (select 1 from public.pending_screenshot_deletions where name = 'c1c1c1c1-0000-0000-0000-0000000000aa.jpg')
               and exists (select 1 from kova_private.screenshot_tombstones where name = 'c1c1c1c1-0000-0000-0000-0000000000aa.jpg'),
               'its own uploads are tombstoned and queued, including one no report points at');
select test.ok(not exists (select 1 from public.pending_screenshot_deletions where name in ('c1c1c1c1-0000-0000-0000-000000000002.jpg', 'someone-elses-legacy.jpg'))
               and not exists (select 1 from kova_private.screenshot_tombstones where name in ('c1c1c1c1-0000-0000-0000-000000000002.jpg', 'someone-elses-legacy.jpg')),
               'screenshots its reports named but another account uploaded are not queued');
select test.ok((select prosrc from pg_proc where oid = 'kova_private.forget_account_feedback(uuid)'::regprocedure) like '%is distinct from $2%',
               'forget_account_feedback is the iOS definition (owner-checked), whatever was there before');
-- Deleting the user directly (Supabase Auth's admin API, the dashboard) sweeps the feedback too.
select test.ok(exists (select 1 from pg_trigger where tgrelid = 'auth.users'::regclass and tgname = 'kova_forget_feedback' and not tgisinternal),
               'auth.users has the feedback sweep trigger');
-- With an owner's live session in the claims (the audit trigger would log an admin's feedback deletes), as the
-- owner role that deletes from auth.users.
select test.as_('00000000-0000-0000-0000-0000000000a1');
reset role;
select test.ok(public.is_admin(), 'the deleting session carries an admin''s claims');
delete from auth.users where id = '00000000-0000-0000-0000-00000000c0f3';
select test.as_('postgres');
select test.ok(not exists (select 1 from public.feedback where id = 'c3c3c3c3-0000-0000-0000-000000000001' or message like 'auth-deleted%' or contact = 'auth-deleted@example.com'),
               'a direct Auth deletion deletes the account''s feedback (message and contact), not just its user_id');
select test.ok(exists (select 1 from public.pending_screenshot_deletions where name = 'c3c3c3c3-0000-0000-0000-000000000001.jpg')
               and exists (select 1 from kova_private.screenshot_tombstones where name = 'c3c3c3c3-0000-0000-0000-000000000001.jpg'),
               'and tombstones and queues its screenshot');
select test.ok(not exists (select 1 from public.admin_audit_log where target_id = 'c3c3c3c3-0000-0000-0000-000000000001' or details::text like '%auth-deleted secret%'),
               'with no copy of the message in the audit log, even with an admin''s claims on the deleting session');
-- Both deletion RPCs lock the account before reading its identities.
select test.ok((select bool_and(strpos(prosrc, 'for update') > 0 and strpos(prosrc, 'for update') < strpos(prosrc, 'auth.identities'))
                  from pg_proc where oid in ('public.admin_delete_user(uuid)'::regprocedure, 'public.delete_my_account()'::regprocedure)),
               'admin_delete_user and delete_my_account lock the account before the Apple check (0027_apple_delete_race_test.sh races it)');

-- =====================================================================================================
-- 10. Digest cron
-- =====================================================================================================
select test.ok((select command from cron.job where jobname = 'tower-digest') = 'select kova_private.run_digest()', 'the digest job carries no secret');
select test.ok(not exists (select 1 from cron.job_run_details where command like '%x-digest-secret%'), 'old runs with the secret are cleared');
-- Any job, whatever its name, carrying the secret inline is unscheduled, and its runs cleared, in any case.
insert into cron.job (jobname, schedule, command) values
    ('nightly-digest-copy', '0 1 * * *', $c$select net.http_post(url := 'https://x.example.test/d', headers := '{"X-Digest-Secret": "abc"}'::jsonb)$c$),
    (null, '0 2 * * *', $c$select net.http_post(url := 'https://x.example.test/d', headers := '{"x-digest-secret": "abc"}'::jsonb)$c$),
    ('value-inline', '0 3 * * *', $c$select net.http_post(url := 'https://x.example.test/d', headers := jsonb_build_object('authorization', 'digest-from-settings'))$c$),
    ('unrelated', '0 4 * * *', 'select 1');
insert into cron.job_run_details (jobid, command) values
    (1, $c$select net.http_post(url := 'https://x.example.test/d', headers := '{"X-Digest-Secret": "abc"}'::jsonb)$c$),
    (1, $c$select net.http_post(url := 'https://x.example.test/d', headers := jsonb_build_object('a', 'digest-from-settings'))$c$),
    (1, 'select 1');
select kova_private.schedule_digest();
select test.ok(not exists (select 1 from cron.job where command ilike '%x-digest-secret%' or command like '%digest-from-settings%'),
               'every cron job carrying the digest secret inline is unscheduled, named or not, header in any case or the value itself');
select test.ok(exists (select 1 from cron.job where jobname = 'unrelated') and exists (select 1 from cron.job where jobname = 'tower-digest-settle'),
               'other jobs are left alone');
select test.ok(exists (select 1 from kova_private.digest_runs where detail = 'cron job nightly-digest-copy unscheduled: it carried the digest secret inline.')
               and not exists (select 1 from kova_private.digest_runs where detail like '%digest-from-settings%'),
               'each is recorded by name, never with the secret');
select test.ok(not exists (select 1 from cron.job_run_details where command ilike '%x-digest-secret%' or command like '%digest-from-settings%')
               and exists (select 1 from cron.job_run_details where command = 'select 1'),
               'runs carrying the secret are cleared whatever the header''s case; other runs stay');
delete from cron.job where jobname = 'unrelated';
-- Those records share this transaction's time with the runs below; keep them out of the Recent sends checks.
delete from kova_private.digest_runs where detail like 'cron job % unscheduled: it carried the digest secret inline.';
-- The feature branch kept the secret in kova_private.settings (fixtures/before_0027.sql): it is in Vault now.
select test.ok((select decrypted_secret from vault.decrypted_secrets where name = 'digest_secret') = 'digest-from-settings', 'a digest secret left in settings is moved into Vault');
select test.ok(not exists (select 1 from kova_private.settings where key = 'digest_secret'), 'the plaintext copy in settings is deleted');
select test.ok(to_regprocedure('kova_private.run_tower_digest()') is null, 'the old settings-reading job function is dropped');
update vault.secrets set secret = 'digest-from-vault' where name = 'digest_secret';
delete from net.calls;
select kova_private.run_digest();
select test.ok((select headers ->> 'x-digest-secret' from net.calls order by id desc limit 1) = 'digest-from-vault', 'the digest secret is read from Vault at run time');
select test.ok((select url from net.calls order by id desc limit 1) = 'https://digest.example.test/functions/v1/tower-digest', 'the digest posts to this environment''s digest_url');

-- Run history (Recent sends).
select test.ok((select command from cron.job where jobname = 'tower-digest-settle') = 'select kova_private.settle_digest_runs()', 'the settle job runs every 10 minutes');
select test.ok(exists (select 1 from kova_private.digest_runs where request_id = 900001), 'runs recorded before 0027 are kept');
select test.ok((select count(*) from pg_constraint where conname = 'digest_runs_id_pkey') = 1
               and (select is_nullable from information_schema.columns where table_schema = 'kova_private' and table_name = 'digest_runs' and column_name = 'request_id') = 'YES',
               'the history table from the first feature-branch revision is upgraded in place');
select test.ok((select request_id from kova_private.digest_runs order by id desc limit 1) = (select max(id) from net.calls)
               and (select settled_at is null and outcome is null from kova_private.digest_runs order by id desc limit 1), 'run_digest records the request it sent');
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.ok((select public.admin_digest_runs() -> 0 ->> 'outcome') = 'sending', 'a run with no response yet shows as sending');
select test.as_('postgres');
insert into net._http_response (id, status_code, content) select max(id), 200, '{"sent": 2, "failed": 0, "orphans": 0}' from net.calls;
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.ok((select public.admin_digest_runs() -> 0 ->> 'outcome') = 'sent', 'an unsettled run is read live from pg_net');
select test.as_('postgres');
select kova_private.settle_digest_runs();
select test.ok((select outcome = 'sent' and detail = 'sent to 2' and status_code = 200 and settled_at is not null from kova_private.digest_runs order by id desc limit 1),
               'the settle job copies the outcome before pg_net expires it');
select test.ok((select outcome = 'failed' and detail = 'no response recorded' from kova_private.digest_runs where request_id = 900001),
               'a run whose response expired is closed as failed');
-- Quiet day, failure and timeout, each parsed into its outcome.
select kova_private.run_digest();
insert into net._http_response (id, status_code, content) select max(id), 200, '{"sent": 0, "skipped": "nothing happened", "orphans": 0}' from net.calls;
select kova_private.run_digest();
insert into net._http_response (id, status_code, content) select max(id), 502, '{"error": "Resend 422"}' from net.calls;
select kova_private.run_digest();
insert into net._http_response (id, status_code, timed_out, error_msg) select max(id), null, true, 'Timeout of 10000 ms reached' from net.calls;
select kova_private.settle_digest_runs();
select test.ok((select array_agg(outcome order by id) from (select id, outcome from kova_private.digest_runs order by id desc limit 3) x) = array['skipped', 'failed', 'timed_out'],
               'skipped, failed and timed-out runs are told apart');
select test.ok((select detail from kova_private.digest_runs where outcome = 'failed' and status_code = 502) like 'HTTP 502:%Resend 422%', 'a failed run keeps its status and reason');
-- No secret in Vault: nothing is sent, and the run still shows up.
delete from vault.secrets where name = 'digest_secret';
delete from net.calls;
select kova_private.run_digest();
select test.ok(not exists (select 1 from net.calls), 'without the Vault secret nothing is sent');
select test.ok((select outcome = 'not_sent' and detail = 'digest_secret is not in Vault' and settled_at is not null from kova_private.digest_runs order by id desc limit 1),
               'a run that could not be sent is recorded with its reason');
-- Who can see and run what.
select test.ok(has_function_privilege('authenticated', 'public.admin_digest_runs()', 'execute') and not has_function_privilege('anon', 'public.admin_digest_runs()', 'execute'),
               'admin_digest_runs is granted to authenticated only');
select test.ok(not exists (select 1 from kova_private.unreviewed_routines() r where r.routine like '%admin_digest_runs%'), 'admin_digest_runs is on the reviewed grant list');
select test.ok(not has_function_privilege('authenticated', 'kova_private.run_digest()', 'execute') and not has_function_privilege('authenticated', 'kova_private.settle_digest_runs()', 'execute')
               and not has_function_privilege('anon', 'kova_private.settle_digest_runs()', 'execute') and not has_table_privilege('authenticated', 'kova_private.digest_runs', 'select'),
               'the API roles cannot send a digest, settle runs or read the history table');
select test.as_('00000000-0000-0000-0000-0000000000a3');
select test.ok(json_array_length(public.admin_digest_runs()) between 1 and 10, 'a viewer sees the last runs');
select test.as_('00000000-0000-0000-0000-0000000000b1');
select test.err($$select public.admin_digest_runs()$$, '42501', 'a signed-in driver cannot read the digest history');
select test.as_('anon');
select test.err($$select public.admin_digest_runs()$$, '42501', 'signed-out callers cannot read the digest history');
select test.as_('postgres');
select test.ok(not has_function_privilege('authenticated', 'kova_private.digest_secret_to_vault()', 'execute') and not has_function_privilege('authenticated', 'kova_private.schedule_digest()', 'execute'),
               'the API roles cannot move the secret or reschedule the digest');

-- Moving a plaintext secret into Vault when Vault cannot take it: the plaintext and the old runner stay,
-- the Vault-only runner is not scheduled, and the gap is recorded. (The stub has Vault 0.3's four-argument
-- create_secret, so the successful move in fixtures/before_0027.sql above went through it.)
insert into kova_private.settings (key, value) values ('digest_secret', 'plain-again');
create function kova_private.run_tower_digest() returns void language plpgsql as $$ declare u text; begin select value into u from kova_private.settings where key = 'digest_url'; end $$;
select cron.schedule('tower-digest', '0 13 * * *', 'select kova_private.run_tower_digest()');
alter function vault.create_secret(text, text, text, uuid) rename to create_secret_off;
select test.ok(kova_private.digest_secret_to_vault() = 'kept', 'without vault.create_secret the secret is not moved');
select test.ok((select value from kova_private.settings where key = 'digest_secret') = 'plain-again' and to_regprocedure('kova_private.run_tower_digest()') is not null,
               'the plaintext secret and the old runner are kept, never deleted unmoved');
select test.ok((select outcome = 'not_sent' and detail like 'digest_secret is still in plaintext settings, not Vault: Vault (vault.create_secret) is not installed%' from kova_private.digest_runs order by id desc limit 1),
               'Recent sends shows that the secret is still in plaintext');
select test.ok(kova_private.schedule_digest() = 'kept old schedule', 'rescheduling refuses while the secret is in plaintext');
select test.ok((select command from cron.job where jobname = 'tower-digest') = 'select kova_private.run_tower_digest()',
               'the Vault-only runner is not scheduled while the secret is in plaintext');
select test.ok((select command from cron.job where jobname = 'tower-digest-settle') = 'select kova_private.settle_digest_runs()', 'the settle job is scheduled either way');
-- create_secret that fails, and one that returns without storing anything.
create function vault.create_secret(new_secret text, new_name text default null, new_description text default '', new_key_id uuid default null) returns uuid
language plpgsql as $$ begin raise exception 'pgsodium: no root key'; end $$;
select test.ok(kova_private.digest_secret_to_vault() = 'kept', 'a failing vault.create_secret does not move the secret');
select test.ok(exists (select 1 from kova_private.settings where key = 'digest_secret'), 'a failing vault.create_secret keeps the plaintext secret');
select test.ok((select detail from kova_private.digest_runs order by id desc limit 1) like '%vault.create_secret failed: pgsodium: no root key%', 'and records why');
create or replace function vault.create_secret(new_secret text, new_name text default null, new_description text default '', new_key_id uuid default null) returns uuid
language sql as $$ select gen_random_uuid() $$;
select test.ok(kova_private.digest_secret_to_vault() = 'kept', 'a copy that does not read back from Vault is not trusted');
select test.ok((select detail from kova_private.digest_runs order by id desc limit 1) like '%did not read back%' and exists (select 1 from kova_private.settings where key = 'digest_secret'),
               'and the plaintext stays, with the reason recorded');
drop function vault.create_secret(text, text, text, uuid);
alter function vault.create_secret_off(text, text, text, uuid) rename to create_secret;
-- With Vault working again, re-running moves it and points the job at the Vault-only runner.
select test.ok(kova_private.digest_secret_to_vault() = 'moved', 'once Vault works the secret is moved');
select test.ok((select decrypted_secret from vault.decrypted_secrets where name = 'digest_secret') = 'plain-again'
               and not exists (select 1 from kova_private.settings where key = 'digest_secret') and to_regprocedure('kova_private.run_tower_digest()') is null,
               'then the plaintext row and the old runner are removed');
select test.ok(kova_private.schedule_digest() = 'scheduled', 'with the plaintext gone the digest is rescheduled');
select test.ok((select command from cron.job where jobname = 'tower-digest') = 'select kova_private.run_digest()', 'and the job runs the Vault-only runner');
-- Vault and settings both hold a secret and they differ: the working plaintext one (the old job's) is not
-- thrown away for a possibly stale Vault entry. Nothing is removed or rescheduled until they match.
insert into kova_private.settings (key, value) values ('digest_secret', 'working-plaintext');
create function kova_private.run_tower_digest() returns void language plpgsql as $$ declare u text; begin select value into u from kova_private.settings where key = 'digest_url'; end $$;
select cron.schedule('tower-digest', '0 13 * * *', 'select kova_private.run_tower_digest()');
select test.ok(kova_private.digest_secret_to_vault() = 'conflict', 'differing Vault and settings secrets are a conflict');
select test.ok((select value from kova_private.settings where key = 'digest_secret') = 'working-plaintext' and to_regprocedure('kova_private.run_tower_digest()') is not null
               and (select decrypted_secret from vault.decrypted_secrets where name = 'digest_secret') = 'plain-again',
               'on a conflict the plaintext secret, the old runner and the Vault entry are all kept');
select test.ok((select outcome = 'not_sent' and detail like 'secrets differ:%' from kova_private.digest_runs order by id desc limit 1), 'Recent sends shows that the secrets differ');
select test.ok(kova_private.schedule_digest() = 'kept old schedule', 'a conflict does not reschedule the digest');
select test.ok((select command from cron.job where jobname = 'tower-digest') = 'select kova_private.run_tower_digest()', 'the old job keeps running on a conflict');
-- The owner's documented fix: make Vault hold the working secret, then re-run (the values now match).
update vault.secrets set secret = 'working-plaintext' where name = 'digest_secret';
select test.ok(kova_private.digest_secret_to_vault() = 'vault', 'with matching values the plaintext copy is cleaned up');
select test.ok(not exists (select 1 from kova_private.settings where key = 'digest_secret') and to_regprocedure('kova_private.run_tower_digest()') is null,
               'the plaintext row and the old runner are removed once Vault holds the same value');
select test.ok(kova_private.schedule_digest() = 'scheduled', 'and the digest is rescheduled');
select test.ok((select command from cron.job where jobname = 'tower-digest') = 'select kova_private.run_digest()', 'onto the Vault-only runner');

-- No default digest URL: without an explicit https digest_url nothing is sent or scheduled.
delete from kova_private.settings where key = 'digest_url';
delete from net.calls;
select kova_private.run_digest();
select test.ok(not exists (select 1 from net.calls), 'without digest_url the digest is not sent anywhere (no production fallback)');
select test.ok((select outcome = 'not_sent' and detail like 'no digest URL%' from kova_private.digest_runs order by id desc limit 1), 'and Recent sends says the URL is missing');
select test.ok((select command from cron.job where jobname = 'tower-digest') = 'select kova_private.run_digest()', 'the Vault-only runner is still scheduled before re-running');
select test.ok(kova_private.schedule_digest() = 'no digest url', 'without digest_url the digest is not scheduled');
select test.ok(not exists (select 1 from cron.job where jobname = 'tower-digest')
               and (select command from cron.job where jobname = 'tower-digest-settle') = 'select kova_private.settle_digest_runs()', 'the existing digest job is unscheduled; only the settle job is left');
select test.ok((select outcome = 'not_sent' and detail like 'tower-digest unscheduled: no digest URL is set%' from kova_private.digest_runs order by id desc limit 1), 'and the missing URL is recorded');
select test.ok(kova_private.schedule_digest() = 'no digest url', 're-running returns no digest url');
select test.ok((select outcome = 'not_sent' and detail like 'no digest URL: the digest is not scheduled%' from kova_private.digest_runs order by id desc limit 1),
               'with no job left, re-running records that nothing is scheduled');
insert into kova_private.settings (key, value) values ('digest_url', 'http://digest.example.test/functions/v1/tower-digest');
select kova_private.run_digest();
select test.ok(not exists (select 1 from net.calls) and kova_private.digest_url() is null, 'a non-https digest_url counts as missing');
update kova_private.settings set value = 'https://digest.example.test/functions/v1/tower-digest' where key = 'digest_url';
select test.ok(kova_private.schedule_digest() = 'scheduled', 'once digest_url is set the digest is scheduled');
select test.ok(not has_function_privilege('authenticated', 'kova_private.digest_url()', 'execute'), 'the API roles cannot read the digest URL');
select test.ok(not has_function_privilege('authenticated', 'kova_private.legacy_digest_url(text)', 'execute'), 'the API roles cannot call the legacy-URL helper');

-- An inherited job is always inspected. Here, an old inline schedule (URL and secret in the command, as
-- before the feature branch) still points at production, and this environment has no digest_url.
delete from kova_private.settings where key = 'digest_url';
select cron.schedule('tower-digest', '0 13 * * *',
    $c$select net.http_post(url := 'https://fbumdslhguoytlhlrkyr.supabase.co/functions/v1/tower-digest', body := '{}'::jsonb, headers := '{"Content-Type": "application/json", "x-digest-secret": "inline-secret"}'::jsonb)$c$);
select test.ok(kova_private.legacy_digest_url((select command from cron.job where jobname = 'tower-digest')) = 'https://fbumdslhguoytlhlrkyr.supabase.co/functions/v1/tower-digest',
               'the URL written into a legacy command is read');
select test.ok(kova_private.schedule_digest() = 'no digest url', 'a legacy production job without digest_url is refused');
select test.ok(not exists (select 1 from cron.job where jobname = 'tower-digest'), 'and it ends unscheduled, so nothing posts to production');
select test.ok(exists (select 1 from kova_private.digest_runs where outcome = 'not_sent' and detail like 'tower-digest unscheduled: it carried the digest secret inline%')
               and (select detail like 'no digest URL%' from kova_private.digest_runs order by id desc limit 1), 'with the reasons recorded (inline secret, then no URL)');
-- The same job with digest_url set and no plaintext secret: replaced by the Vault-only runner.
insert into kova_private.settings (key, value) values ('digest_url', 'https://staging.example.test/functions/v1/tower-digest');
select cron.schedule('tower-digest', '0 13 * * *',
    $c$select net.http_post(url := 'https://fbumdslhguoytlhlrkyr.supabase.co/functions/v1/tower-digest', body := '{}'::jsonb, headers := '{"x-digest-secret": "inline-secret"}'::jsonb)$c$);
select test.ok(kova_private.schedule_digest() = 'scheduled', 're-running returns scheduled');
select test.ok((select command from cron.job where jobname = 'tower-digest') = 'select kova_private.run_digest()',
               'without a plaintext secret a legacy job is replaced by the Vault-only runner');
-- While a plaintext secret remains, a legacy job is kept only when it posts to this environment's digest_url.
insert into kova_private.settings (key, value) values ('digest_secret', 'still-plain');
select cron.schedule('tower-digest', '0 13 * * *',
    $c$select net.http_post(url := 'https://fbumdslhguoytlhlrkyr.supabase.co/functions/v1/tower-digest', body := '{}'::jsonb, headers := '{"x-digest-secret": "inline-secret"}'::jsonb)$c$);
select test.ok(kova_private.schedule_digest() = 'not scheduled', 'with plaintext left, a legacy inline job posting elsewhere is refused');
select test.ok(not exists (select 1 from cron.job where jobname = 'tower-digest'), 'and unscheduled');
select test.ok(exists (select 1 from kova_private.digest_runs where detail like 'tower-digest unscheduled: it carried the digest secret inline%' and at = now()),
               'with the inline secret recorded as the reason');
-- An inline secret is never kept, not even when the job posts to this environment's digest_url and the Vault
-- copy failed: only the Vault-backed runner may be scheduled with the secret out of the command.
select cron.schedule('tower-digest', '0 13 * * *',
    $c$select net.http_post(url := 'https://staging.example.test/functions/v1/tower-digest', body := '{}'::jsonb, headers := '{"x-digest-secret": "inline-secret"}'::jsonb)$c$);
select test.ok(kova_private.schedule_digest() = 'not scheduled', 'a legacy inline job posting to digest_url is unscheduled too');
select test.ok(not exists (select 1 from cron.job where jobname = 'tower-digest'),
               'no job carrying the secret inline is left, even while the plaintext secret remains');
-- Any other command that is neither runner is treated the same (it may carry the secret in another form).
select cron.schedule('tower-digest', '0 13 * * *', $c$select net.http_post(url := 'https://staging.example.test/functions/v1/tower-digest', headers := jsonb_build_object('X-Digest-Secret', 'x'))$c$);
select test.ok(kova_private.schedule_digest() = 'not scheduled', 'an inline header in another case is refused too');
select test.ok(not exists (select 1 from cron.job where jobname = 'tower-digest'), 'the header is matched whatever its case');
select cron.schedule('tower-digest', '0 13 * * *', $c$select kova_private.run_tower_digest(); select 1$c$);
select test.ok(kova_private.schedule_digest() = 'not scheduled', 'a command that is not exactly a known runner is refused');
select test.ok(not exists (select 1 from cron.job where jobname = 'tower-digest')
               and exists (select 1 from kova_private.digest_runs where detail like 'tower-digest unscheduled: its command is not a known digest runner%' and at = now()),
               'a command that is not exactly a known runner is unscheduled, with the reason recorded');
-- The feature branch's runner reads digest_url: kept while it is set, unscheduled once it is not.
create function kova_private.run_tower_digest() returns void language plpgsql as $$ declare u text; begin select value into u from kova_private.settings where key = 'digest_url'; end $$;
select cron.schedule('tower-digest', '0 13 * * *', 'select kova_private.run_tower_digest()');
select test.ok(kova_private.legacy_digest_url('select kova_private.run_tower_digest()') = 'https://staging.example.test/functions/v1/tower-digest',
               'the feature-branch runner posts to digest_url');
select test.ok(kova_private.schedule_digest() = 'kept old schedule', 'so it is kept while digest_url is set');
delete from kova_private.settings where key = 'digest_url';
select test.ok(kova_private.schedule_digest() = 'no digest url', 're-running returns no digest url');
select test.ok(not exists (select 1 from cron.job where jobname = 'tower-digest'),
               'and unscheduled without digest_url (its fallback was production)');
-- A runner whose source names neither digest_url nor a URL: unknown, so unscheduled.
insert into kova_private.settings (key, value) values ('digest_url', 'https://staging.example.test/functions/v1/tower-digest');
create or replace function kova_private.run_tower_digest() returns void language plpgsql as $$ begin end $$;
select cron.schedule('tower-digest', '0 13 * * *', 'select kova_private.run_tower_digest()');
select test.ok(kova_private.schedule_digest() = 'unscheduled', 're-running returns unscheduled');
select test.ok((select detail from kova_private.digest_runs order by id desc limit 1) like '%posts to an unknown URL%',
               'a legacy job whose URL cannot be told is unscheduled');
-- The Vault-only runner is never left beside a plaintext secret, and nothing new is scheduled while it remains.
select cron.schedule('tower-digest', '0 13 * * *', 'select kova_private.run_digest()');
select test.ok(kova_private.schedule_digest() = 'unscheduled', 're-running returns unscheduled');
select test.ok(not exists (select 1 from cron.job where jobname = 'tower-digest'),
               'the Vault-only runner is unscheduled while a plaintext secret remains');
select test.ok(kova_private.schedule_digest() = 'not scheduled', 're-running returns not scheduled');
select test.ok(not exists (select 1 from cron.job where jobname = 'tower-digest')
               and (select detail from kova_private.digest_runs order by id desc limit 1) like 'tower-digest not scheduled: digest_secret is still in plaintext%',
               'with no job and the secret in plaintext, nothing is scheduled and the reason is recorded');
-- Clean up: back to the Vault-only runner on this environment's URL.
drop function kova_private.run_tower_digest();
delete from kova_private.settings where key = 'digest_secret';
update kova_private.settings set value = 'https://digest.example.test/functions/v1/tower-digest' where key = 'digest_url';
select test.ok(kova_private.schedule_digest() = 'scheduled', 're-running returns scheduled');
select test.ok((select command from cron.job where jobname = 'tower-digest') = 'select kova_private.run_digest()',
               'then the digest is scheduled again');

-- =====================================================================================================
select test.as_('postgres');
\o
select (select count(*) from test.results where ok) as passed, (select count(*) from test.results where not ok) as failed;
select n, msg from test.results where not ok order by n;
do $$ begin
    if exists (select 1 from test.results where not ok) then raise exception '% test(s) failed', (select count(*) from test.results where not ok); end if;
end $$;
rollback;
