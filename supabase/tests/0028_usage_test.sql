-- Tests for migration 0028 (usage by weekday and hour). Run by supabase/tests/run.sh after 0027 and 0028.
-- One transaction, rolled back, so it can run again.
\set ON_ERROR_STOP 1
\o /dev/null
begin;

create schema test;
grant usage on schema test to anon, authenticated, service_role;
create table test.results (n serial primary key, ok boolean not null, msg text not null);
grant all on test.results to anon, authenticated, service_role;
grant usage on sequence test.results_n_seq to anon, authenticated, service_role;
create function test.as_(who text) returns void language plpgsql as $$
begin
    execute 'reset role';
    perform set_config('request.headers', json_build_object('cf-connecting-ip', '203.0.113.28')::text, true);
    if who = 'postgres' then
        perform set_config('request.jwt.claims', '', true);
    elsif who = 'anon' then
        perform set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
        execute 'set local role anon';
    else
        insert into auth.sessions (id, user_id, aal) values (md5(who || ':session')::uuid, who::uuid, 'aal1')
        on conflict (id) do update set aal = excluded.aal;
        perform set_config('request.jwt.claims', json_build_object('sub', who, 'role', 'authenticated', 'aal', 'aal1',
                                                                  'session_id', md5(who || ':session')::uuid)::text, true);
        execute 'set local role authenticated';
    end if;
end $$;
create function test.ok(cond boolean, msg text) returns void language plpgsql as $$
begin
    insert into test.results (ok, msg) values (coalesce(cond, false), msg);
    if not coalesce(cond, false) then raise warning 'FAIL: %', msg; end if;
end $$;
create function test.err(stmt text, code text, msg text) returns void language plpgsql as $$
begin
    execute stmt;
    perform test.ok(false, msg || ' (no error)');
exception when others then
    perform test.ok(sqlstate = code, msg || ' (got ' || sqlstate || ': ' || sqlerrm || ')');
end $$;
grant execute on all functions in schema test to anon, authenticated, service_role;
create function test.hours(install uuid) returns bigint language sql security definer set search_path = ''
as $$ select count(*) from kova_private.app_client_hours where install_id = install $$;
grant execute on function test.hours(uuid) to anon, authenticated;

-- An owner and an ordinary account. Two-factor is optional here (0027's own tests cover it).
update kova_private.settings set value = 'false' where key = 'require_admin_mfa';
insert into auth.users (id, email, created_at) values
    ('00000000-0000-0000-0000-000000002801', 'usage-owner@kova.test', now() - interval '30 days'),
    ('00000000-0000-0000-0000-000000002802', 'usage-user@kova.test', now() - interval '30 days');
insert into public.admin_users (user_id, role) values ('00000000-0000-0000-0000-000000002801', 'owner');

-- ---------------------------------------------------------------------------------------------------------
-- Recording
-- ---------------------------------------------------------------------------------------------------------
select test.as_('anon');
select public.report_client('28282828-0000-0000-0000-000000000001', 'ios', '1.0.0', '90', '26.1', 'production');
select test.ok(test.hours('28282828-0000-0000-0000-000000000001') = 1, 'a signed-out check-in records its hour');
select public.report_client('28282828-0000-0000-0000-000000000001', 'ios', '1.0.0', '90', '26.1', 'production');
select test.ok(test.hours('28282828-0000-0000-0000-000000000001') = 1, 'a second check-in in the same hour adds no row');
select test.as_('00000000-0000-0000-0000-000000002802');
select public.report_client('28282828-0000-0000-0000-000000000002', 'android', '1.0.0', '12', '16', 'beta');
select test.ok(test.hours('28282828-0000-0000-0000-000000000002') = 1, 'a signed-in beta check-in records its hour');
select public.report_client('28282828-0000-0000-0000-000000000003', 'web', '1.0.8', 'dev', null, 'production');
select public.report_client('28282828-0000-0000-0000-000000000004', 'ios', '1.0.0', '90', null, 'test');
select test.ok(test.hours('28282828-0000-0000-0000-000000000003') = 0 and test.hours('28282828-0000-0000-0000-000000000004') = 0,
               'local (dev) and test-channel builds record nothing, as in the daily counts');
select test.as_('postgres');
select test.ok((select bool_and(hour = date_trunc('hour', now(), 'UTC') and platform in ('ios', 'android'))
                  from kova_private.app_client_hours where install_id::text like '28282828-%'),
               'the row is the current UTC hour and the platform');
select test.ok((select array_agg(attname::text order by attnum) from pg_attribute
                 where attrelid = 'kova_private.app_client_hours'::regclass and attnum > 0 and not attisdropped)
               = array['hour', 'platform', 'install_id'],
               'only the hour, platform and install id are stored (no account, location or version)');
-- Writes to app_clients that are not a check-in (last_seen unchanged) log nothing.
delete from kova_private.app_client_hours where install_id = '28282828-0000-0000-0000-000000000002';
update public.app_clients set user_id = null where install_id = '28282828-0000-0000-0000-000000000002';
update public.app_clients set os_version = '17' where install_id = '28282828-0000-0000-0000-000000000002';
select test.ok(test.hours('28282828-0000-0000-0000-000000000002') = 0, 'an update that leaves last_seen alone (account deletion, an edit) logs no hour');
select test.ok(exists (select 1 from pg_trigger where tgrelid = 'public.app_clients'::regclass and tgname = 'kova_log_client_hour' and tgenabled = 'O'),
               'the check-in trigger is installed and enabled');

-- ---------------------------------------------------------------------------------------------------------
-- Access
-- ---------------------------------------------------------------------------------------------------------
select test.as_('anon');
select test.err($$select * from kova_private.app_client_hours$$, '42501', 'anon cannot read the hours table');
select test.err($$select * from public.admin_usage_heatmap()$$, '42501', 'anon cannot call the heatmap');
select test.as_('00000000-0000-0000-0000-000000002802');
select test.err($$select * from kova_private.app_client_hours$$, '42501', 'a signed-in account cannot read the hours table');
select test.err($$select * from public.admin_usage_heatmap()$$, '42501', 'a non-admin is refused the heatmap');
select test.err($$select kova_private.prune_client_hours()$$, '42501', 'a signed-in account cannot prune');
select test.as_('00000000-0000-0000-0000-000000002801');
select test.err($$select * from public.admin_usage_heatmap(0)$$, '22023', 'days below 1 is refused');
select test.err($$select * from public.admin_usage_heatmap(91)$$, '22023', 'days above 90 is refused');
select test.err($$select * from public.admin_usage_heatmap(null)$$, '22023', 'null days is refused');
select test.err($$select * from public.admin_usage_heatmap(28, 'windows')$$, '22023', 'an unknown platform is refused');
select test.as_('postgres');
select test.ok(not has_function_privilege('anon', 'public.admin_usage_heatmap(integer,text)', 'execute')
               and has_function_privilege('authenticated', 'public.admin_usage_heatmap(integer,text)', 'execute')
               and not has_function_privilege('authenticated', 'kova_private.prune_client_hours()', 'execute')
               and not has_function_privilege('authenticated', 'kova_private.log_client_hour()', 'execute'),
               'only the heatmap is callable, by signed-in accounts (it refuses non-admins itself)');
select test.ok(exists (select 1 from kova_private.api_grants() where sig = 'public.admin_usage_heatmap(integer,text)' and grantees = 'authenticated')
               and not exists (select 1 from kova_private.unreviewed_routines() where routine like '%admin_usage_heatmap%'),
               'the heatmap is on 0027''s reviewed list, so a re-run of 0027 keeps its grant');

-- ---------------------------------------------------------------------------------------------------------
-- The summary
-- ---------------------------------------------------------------------------------------------------------
delete from kova_private.app_client_hours;
-- Tuesday 03:00 UTC is Monday evening in Eastern time (22:00 EST, 23:00 EDT): the most recent one, 1-7 days back.
create temp table t_hour as
    select ((date_trunc('week', now() at time zone 'UTC') + interval '1 day 3 hours') at time zone 'UTC')
           - case when (date_trunc('week', now() at time zone 'UTC') + interval '1 day 3 hours') at time zone 'UTC' > now() - interval '1 day'
                  then interval '7 days' else interval '0' end as at;
grant select on t_hour to authenticated;
insert into public.app_clients (install_id, platform, app_version, build, channel) values
    ('28282828-0000-0000-0000-0000000000a1', 'ios', '1.0.0', '90', 'production'),
    ('28282828-0000-0000-0000-0000000000a2', 'android', '1.0.0', '12', 'production'),
    ('28282828-0000-0000-0000-0000000000a3', 'ios', '1.0.0', '90', 'test')
on conflict (install_id) do nothing;
delete from kova_private.app_client_hours;  -- the inserts above were check-ins; start from known rows
insert into kova_private.app_client_hours (hour, platform, install_id)
select t.at - g.back, x.platform, x.install_id
  from t_hour t,
       (values ('ios', '28282828-0000-0000-0000-0000000000a1'::uuid), ('android', '28282828-0000-0000-0000-0000000000a2'::uuid),
               ('ios', '28282828-0000-0000-0000-0000000000a3'::uuid)) x(platform, install_id),
       (values (interval '0'), (interval '7 days'), (interval '35 days')) g(back);
select test.as_('00000000-0000-0000-0000-000000002801');
select test.ok((select count(*) = 1 and bool_and(dow = 1 and hour in (22, 23) and installs = 2) from public.admin_usage_heatmap(28)),
               'Tuesday 03:00 UTC is counted on Monday at 22:00/23:00 Eastern, two installs (the test-channel one left out)');
select test.ok((select installs from public.admin_usage_heatmap(28)) = 2,
               'an install seen in that hour on two weeks counts once (distinct installs)');
select test.ok((select installs from public.admin_usage_heatmap(28, 'ios')) = 1 and (select installs from public.admin_usage_heatmap(28, 'android')) = 1
               and not exists (select 1 from public.admin_usage_heatmap(28, 'web')),
               'the platform filter counts that platform only');
select test.ok(not exists (select 1 from public.admin_usage_heatmap(1)), 'a 1-day window leaves out hours more than a day old');
select test.ok((select count(*) from public.admin_usage_heatmap(90)) = 1 and (select installs from public.admin_usage_heatmap(90)) = 2,
               'a 90-day window reaches the 35-day-old hour, still one cell');
select test.ok((select count(*) from public.admin_usage_heatmap()) <= 168
               and (select bool_and(dow between 0 and 6 and hour between 0 and 23 and installs > 0) from public.admin_usage_heatmap(90)),
               'cells are weekday 0-6, hour 0-23, never empty');
select test.as_('postgres');

-- ---------------------------------------------------------------------------------------------------------
-- Retention
-- ---------------------------------------------------------------------------------------------------------
insert into kova_private.app_client_hours (hour, platform, install_id) values
    (date_trunc('hour', now() - interval '91 days', 'UTC'), 'ios', '28282828-0000-0000-0000-0000000000a1'),
    (date_trunc('hour', now() - interval '89 days', 'UTC'), 'ios', '28282828-0000-0000-0000-0000000000a1');
select test.ok(kova_private.prune_client_hours() = 1, 'pruning deletes exactly the hours older than 90 days');
select test.ok(not exists (select 1 from kova_private.app_client_hours where hour < now() - interval '90 days')
               and exists (select 1 from kova_private.app_client_hours where hour < now() - interval '88 days'),
               'and keeps the rest');
select test.ok((select count(*) = 1 and bool_and(schedule = '17 8 * * *' and command = 'select kova_private.prune_client_hours()')
                  from cron.job where jobname = 'tower-usage-hours-prune'),
               'pruning is scheduled once a day (one job, even after a re-run)');
select test.err($$insert into kova_private.app_client_hours (hour, platform, install_id) values (now(), 'ios', gen_random_uuid())$$, '23514',
                'only whole UTC hours are stored');

\o
select n, msg from test.results where not ok order by n;
do $$ begin
    if exists (select 1 from test.results where not ok) then raise exception '% test(s) failed', (select count(*) from test.results where not ok); end if;
    raise notice 'ok - 0028: % checks passed', (select count(*) from test.results);
end $$;
rollback;
