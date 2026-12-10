-- Checks that supabase/rollback/0027_security_hardening_rollback.sql puts back what the apps relied on.
-- Run by run.sh right after the rollback; everything is rolled back at the end.
\set ON_ERROR_STOP 1
\o /dev/null
begin;
create schema rbtest;
create table rbtest.results (n serial primary key, ok boolean not null, msg text not null);
grant usage on schema rbtest to anon, authenticated;
grant all on rbtest.results to anon, authenticated;
grant usage on sequence rbtest.results_n_seq to anon, authenticated;
create function rbtest.ok(cond boolean, msg text) returns void language plpgsql as $$
begin
    insert into rbtest.results (ok, msg) values (coalesce(cond, false), msg);
    if not coalesce(cond, false) then raise warning 'FAIL: %', msg; end if;
end $$;
create function rbtest.as_(who text) returns void language plpgsql as $$
begin
    execute 'reset role';
    perform set_config('request.headers', '{"cf-connecting-ip": "203.0.113.77"}', true);
    if who = 'postgres' then perform set_config('request.jwt.claims', '', true);
    elsif who = 'anon' then perform set_config('request.jwt.claims', '{"role": "anon"}', true); execute 'set local role anon';
    else perform set_config('request.jwt.claims', json_build_object('sub', who, 'role', 'authenticated')::text, true); execute 'set local role authenticated';
    end if;
end $$;
grant execute on all functions in schema rbtest to anon, authenticated;

insert into auth.users (id, email, created_at) values
    ('00000000-0000-0000-0000-0000000000c1', 'c1@example.com', now() - interval '1 hour'),
    ('00000000-0000-0000-0000-0000000000c2', 'c2@example.com', now() - interval '1 hour'),
    ('00000000-0000-0000-0000-0000000000c3', 'c3@example.com', now() - interval '1 hour');

select rbtest.ok((select coalesce(array_to_string(reloptions, ','), '') like '%security_invoker=true%' and coalesce(array_to_string(reloptions, ','), '') not like '%security_barrier%'
                  from pg_class where oid = 'public.traffic_reports'::regclass), 'traffic_reports is the 0008 invoker view again');
select rbtest.ok((select value from kova_private.settings where key = 'require_admin_mfa') = 'false', 'admin MFA is off');
select rbtest.ok(not exists (select 1 from pg_trigger where tgrelid = 'storage.objects'::regclass and tgname = 'kova_screenshot_upload'),
                 'rollback removes the Storage quota trigger');
select rbtest.ok(to_regnamespace('kova_policy') is null, 'rollback removes the Storage policy helpers with their schema');
-- Effective privileges after the rollback: the legacy app RPCs and the admin_* functions, nothing else.
-- (run.sh rolls 0027 back here with 0028 still applied, so 0028's check-in report_client_hour, which only wraps
-- report_client, may remain; the runbook rolls 0028 back first.)
select rbtest.ok(not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                              where n.nspname in ('public', 'kova_private') and has_function_privilege('anon', p.oid, 'execute')
                                and p.oid::regprocedure::text not in ('report_client(uuid,text,text,text,text,text,text[])', 'report_coverage(uuid,text,text,jsonb)',
                                    'speed_limits_in_box(double precision,double precision,double precision,double precision,integer)',
                                    'cameras_in_box(double precision,double precision,double precision,double precision)', 'disabled_regions(text)', 'is_admin()', 'is_blocked_reporter()',
                                    'report_client_hour(uuid,text,text,text,text,text,text[],integer)')),
                 'after rollback anon executes only the legacy app RPCs: ' || coalesce((select string_agg(p.oid::regprocedure::text, ', ') from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                              where n.nspname in ('public', 'kova_private') and has_function_privilege('anon', p.oid, 'execute')
                                and p.proname not in ('report_client', 'report_coverage', 'speed_limits_in_box', 'cameras_in_box', 'disabled_regions', 'is_admin', 'is_blocked_reporter', 'report_client_hour')), 'ok'));
select rbtest.ok(not has_function_privilege('authenticated', 'public.push_test_allowed(uuid)', 'execute') and not has_function_privilege('anon', 'public.push_test_allowed(uuid)', 'execute')
                 and not has_function_privilege('authenticated', 'public.storage_orphan_screenshots(integer)', 'execute')
                 and not has_function_privilege('authenticated', 'public.admin_log(text,text,text,jsonb)', 'execute'),
                 'service-role and internal routines stay closed after rollback');
select rbtest.ok(has_function_privilege('authenticated', 'public.delete_my_account()', 'execute') and has_function_privilege('authenticated', 'public.is_blocked_reporter()', 'execute')
                 and has_function_privilege('authenticated', 'public.admin_whoami()', 'execute'), 'the apps and Tower keep what they call');

-- Reports as before: twelve in a row, client time and id accepted.
select rbtest.as_('00000000-0000-0000-0000-0000000000c1');
insert into public.traffic_reports (id, user_id, kind, latitude, longitude, created_at)
select gen_random_uuid(), '00000000-0000-0000-0000-0000000000c1', 'Hazard', 30 + g * 0.01, 30, now() from generate_series(1, 12) g;
insert into public.traffic_reports (id, user_id, kind, latitude, longitude)
values ('cccccccc-cccc-cccc-cccc-cccccccccccc', '00000000-0000-0000-0000-0000000000c1', 'Speed Trap', 31, 31);
select rbtest.ok((select count(*) from public.traffic_reports where user_id = '00000000-0000-0000-0000-0000000000c1') = 13, 'reports file without limits again');
select rbtest.ok(exists (select 1 from public.traffic_reports where id = 'cccccccc-cccc-cccc-cccc-cccccccccccc'), 'client-supplied report ids are kept again');

-- Brand-new accounts flag; two flags delete.
select rbtest.as_('00000000-0000-0000-0000-0000000000c2');
insert into public.traffic_report_flags (report_id, flagged_by) values ('cccccccc-cccc-cccc-cccc-cccccccccccc', '00000000-0000-0000-0000-0000000000c2');
select rbtest.as_('00000000-0000-0000-0000-0000000000c3');
insert into public.traffic_report_flags (report_id, flagged_by) values ('cccccccc-cccc-cccc-cccc-cccccccccccc', '00000000-0000-0000-0000-0000000000c3');
select rbtest.as_('postgres');
select rbtest.ok(not exists (select 1 from kova_private.traffic_reports where id = 'cccccccc-cccc-cccc-cccc-cccccccccccc'), 'two flags delete a report again');

-- Feedback and error reports without the guards.
select rbtest.as_('anon');
do $$ declare i integer; begin for i in 1..15 loop insert into public.feedback (id, kind, message) values (gen_random_uuid(), 'bug', 'rb ' || i); end loop; end $$;
insert into public.client_errors (app, message) values ('something-else', 'boom');
insert into storage.objects (bucket_id, name) values ('feedback-screenshots', 'any-name.png');
select rbtest.ok(true, 'feedback, error reports and screenshot uploads accept what they did before');
select rbtest.as_('00000000-0000-0000-0000-0000000000c1');
insert into public.feedback (id, user_id, kind, message) values (gen_random_uuid(), '00000000-0000-0000-0000-0000000000c1', 'bug', 'rb signed in');
select rbtest.as_('postgres');
select rbtest.ok((select count(*) = 1 and bool_and(pg_get_expr(polwithcheck, polrelid) not like '%kova_policy%')
                    from pg_policy where polrelid = 'public.feedback'::regclass and polcmd = 'a'),
                 'feedback keeps one insert policy, the pre-0027 one, so signed-in reports still file');
select rbtest.ok(not exists (select 1 from pg_trigger where tgrelid = 'storage.objects'::regclass and tgname = 'kova_limit_screenshot_uploads'),
                 'no iOS upload-limit trigger comes back into force (0027 removed any the iOS schema installed before it)');
select rbtest.ok(exists (select 1 from pg_trigger where tgrelid = 'auth.users'::regclass and tgname = 'kova_forget_feedback'),
                 'the auth.users feedback sweep is kept');
select rbtest.as_('anon');
select rbtest.ok((select count(*) from public.app_config where description is not null or description is null) > 0, 'anon reads every app_config column again');
select rbtest.ok(public.speed_limits_in_box(20, -90, 30, -80) is not null, 'large speed-limit boxes work again');
select rbtest.ok(public.is_blocked_reporter() is not null, 'the legacy app RPCs are callable again');
select rbtest.as_('postgres');
select rbtest.ok(has_table_privilege('authenticated', 'public.feedback', 'select') and has_column_privilege('authenticated', 'public.feedback', 'contact', 'select'),
                 'authenticated may select every feedback column again (policy decides)');
select rbtest.ok(not has_function_privilege('authenticated', 'public.admin_log(text, text, text, jsonb)', 'execute'), 'admin_log stays internal');
-- Moderation stays for editors and owners: a viewer (signed in with a live session) is refused, an editor reads it.
insert into public.admin_users (user_id, role) values ('00000000-0000-0000-0000-0000000000c2', 'viewer'), ('00000000-0000-0000-0000-0000000000c3', 'editor');
insert into auth.sessions (id, user_id) values (md5('c2:rb')::uuid, '00000000-0000-0000-0000-0000000000c2'), (md5('c3:rb')::uuid, '00000000-0000-0000-0000-0000000000c3');
create function rbtest.moderation_as(who uuid, sid uuid) returns text language plpgsql as $$
begin
    perform set_config('request.jwt.claims', json_build_object('sub', who, 'role', 'authenticated', 'aal', 'aal1', 'session_id', sid)::text, true);
    execute 'set local role authenticated';
    begin
        perform public.admin_moderation();
        execute 'reset role';
        return 'ok';
    exception when others then
        execute 'reset role';
        return sqlstate;
    end;
end $$;
select rbtest.ok(rbtest.moderation_as('00000000-0000-0000-0000-0000000000c2', md5('c2:rb')::uuid) = '42501'
                 and rbtest.moderation_as('00000000-0000-0000-0000-0000000000c3', md5('c3:rb')::uuid) = 'ok',
                 'after rollback Moderation is still refused to viewers and open to editors');
select rbtest.as_('postgres');

\o
select (select count(*) from rbtest.results where ok) as passed, (select count(*) from rbtest.results where not ok) as failed;
do $$ begin
    if exists (select 1 from rbtest.results where not ok) then raise exception '% rollback check(s) failed', (select count(*) from rbtest.results where not ok); end if;
end $$;
rollback;
