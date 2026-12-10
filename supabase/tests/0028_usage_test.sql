-- Tests for migration 0028 (usage by weekday and hour). Run by supabase/tests/run.sh after 0027 and 0028.
-- One transaction, rolled back, so it can run again.
\set ON_ERROR_STOP 1
\o /dev/null
begin;
-- Hosted Supabase runs in UTC; a local cluster may not (initdb takes the machine's zone), and calendar
-- arithmetic like `- interval '7 days'` is not 168 hours across a daylight-saving change in other zones.
set local timezone = 'UTC';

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
               = array['hour', 'platform', 'install_id', 'utc_offset_minutes'],
               'only the hour, platform, install id and UTC offset are stored (no account, location or version)');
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
select test.ok(has_function_privilege('anon', 'public.report_client_hour(uuid,text,text,text,text,text,text[],integer)', 'execute')
               and has_function_privilege('authenticated', 'public.report_client_hour(uuid,text,text,text,text,text,text[],integer)', 'execute')
               and exists (select 1 from kova_private.api_grants() where sig = 'public.report_client_hour(uuid,text,text,text,text,text,text[],integer)' and grantees = 'anon, authenticated')
               and not exists (select 1 from kova_private.unreviewed_routines() where routine like '%report_client_hour%')
               and not has_function_privilege('authenticated', 'kova_private.usage_bucket(timestamp with time zone,integer)', 'execute'),
               'the hourly check-in is callable by the apps, signed in or not, and on 0027''s reviewed list');
select test.ok(exists (select 1 from kova_private.api_grants() where sig = 'public.admin_usage_heatmap(integer,text)' and grantees = 'authenticated')
               and not exists (select 1 from kova_private.unreviewed_routines() where routine like '%admin_usage_heatmap%'),
               'the heatmap is on 0027''s reviewed list, so a re-run of 0027 keeps its grant');

-- ---------------------------------------------------------------------------------------------------------
-- The summary
-- ---------------------------------------------------------------------------------------------------------
-- Bucketing, on fixed instants either side of each daylight-saving change (America/New_York, 2026).
select test.ok((select dow = 1 and hour = 22 from kova_private.usage_bucket('2026-01-13 03:00Z')), 'Tue 2026-01-13 03:00 UTC is Monday 22:00 EST');
select test.ok((select dow = 1 and hour = 23 from kova_private.usage_bucket('2026-03-10 03:00Z')), 'Tue 2026-03-10 03:00 UTC is Monday 23:00 EDT');
select test.ok((select dow = 0 and hour = 1 from kova_private.usage_bucket('2026-03-08 06:00Z'))
               and (select dow = 0 and hour = 3 from kova_private.usage_bucket('2026-03-08 07:00Z')),
               'on the March change the clock skips 2 AM (06:00 UTC is 1 AM EST, 07:00 UTC is 3 AM EDT)');
select test.ok((select dow = 0 and hour = 1 from kova_private.usage_bucket('2026-11-01 05:00Z'))
               and (select dow = 0 and hour = 1 from kova_private.usage_bucket('2026-11-01 06:00Z')),
               'on the November change both 1 AMs (EDT, then EST) land in the same cell');

-- The summary, independent of today's date. now_h is the current UTC hour.
delete from kova_private.app_client_hours;
create temp table t_at as
    with n as (select date_trunc('hour', now(), 'UTC') as now_h),
         -- Two hours of one install in the same weekday-hour cell: a week apart, or (when a daylight-saving
         -- change falls in that week) the two weeks before it, which no change separates.
         p as (select now_h,
                      kova_private.usage_bucket(now_h - interval '2 hours') = kova_private.usage_bucket(now_h - interval '2 hours' - interval '7 days') as same
                 from n)
    select now_h,
           case when same then now_h - interval '2 hours' else now_h - interval '2 hours' - interval '7 days' end as pair_a,
           case when same then now_h - interval '2 hours' - interval '7 days' else now_h - interval '2 hours' - interval '14 days' end as pair_b
      from p;
grant select on t_at to authenticated;
insert into kova_private.app_client_hours (hour, platform, install_id)
select h, pl, id from t_at, lateral (values
    (pair_a, 'ios', '28282828-0000-0000-0000-0000000000d1'::uuid),
    (pair_b, 'ios', '28282828-0000-0000-0000-0000000000d1'::uuid),
    -- Exactly on the 7-day bound (left out) and one hour inside it (counted).
    (now_h - interval '168 hours', 'web', '28282828-0000-0000-0000-0000000000e1'::uuid),
    (now_h - interval '167 hours', 'web', '28282828-0000-0000-0000-0000000000e2'::uuid),
    -- Recent and 35 days old.
    (now_h - interval '1 hour', 'android', '28282828-0000-0000-0000-0000000000a2'::uuid),
    (now_h - interval '35 days', 'android', '28282828-0000-0000-0000-0000000000a2'::uuid)) v(h, pl, id);
-- What every window and filter should return, worked out from the rows directly.
create temp table expected as
    select w.days, f.platform, b.dow, b.hour, count(distinct h.install_id)::integer as installs
      from (values (1), (7), (28), (90)) w(days)
     cross join (values (null::text), ('ios'), ('android'), ('web')) f(platform)
      join kova_private.app_client_hours h on h.hour > (select now_h from t_at) - w.days * interval '24 hours'
                                          and (f.platform is null or h.platform = f.platform)
     cross join lateral kova_private.usage_bucket(h.hour) b
     group by 1, 2, 3, 4;
grant select on expected to authenticated;
-- The cells the checks below expect (the admin cannot call kova_private helpers).
create temp table t_b as
    select (select b.dow || ':' || b.hour from kova_private.usage_bucket(pair_a) b) as pair_cell,
           (select b.dow || ':' || b.hour from kova_private.usage_bucket(now_h - interval '167 hours') b) as inside_cell,
           (select b.dow || ':' || b.hour from kova_private.usage_bucket(now_h - interval '35 days') b) as old_cell
      from t_at;
grant select on t_b to authenticated;
select test.as_('00000000-0000-0000-0000-000000002801');
select test.ok((select count(*) = 1 and bool_and(installs = 1 and dow || ':' || hour = (select pair_cell from t_b))
                  from public.admin_usage_heatmap(28, 'ios')),
               'an install seen in the same weekday-hour on two weeks counts once (distinct installs)');
select test.ok((select count(*) = 1 and bool_and(installs = 1) from public.admin_usage_heatmap(7, 'web'))
               and (select dow || ':' || hour = (select inside_cell from t_b) from public.admin_usage_heatmap(7, 'web')),
               'the 7-day window is the last 168 hours: the hour exactly 7 days back is left out, the next one counted');
select test.ok((select count(*) = 1 from public.admin_usage_heatmap(1, 'android')) and (select count(*) = 1 from public.admin_usage_heatmap(28, 'android')),
               'the 1-day and 28-day windows leave out the 35-day-old hour');
select test.ok(exists (select 1 from public.admin_usage_heatmap(90, 'android')
                        where dow || ':' || hour = (select old_cell from t_b)),
               'the 90-day window reaches the 35-day-old hour');
select test.ok((select bool_and(not exists ((select dow, hour, installs from public.admin_usage_heatmap(e.days, e.platform)
                                                 except select dow, hour, installs from expected x where x.days = e.days and x.platform is not distinct from e.platform)
                                                union all
                                                (select dow, hour, installs from expected x where x.days = e.days and x.platform is not distinct from e.platform
                                                 except select dow, hour, installs from public.admin_usage_heatmap(e.days, e.platform))))
                      from (select distinct days, platform from expected union select 1, 'web') e),
               'every window and app filter returns exactly the cells worked out from the rows');
select test.ok((select bool_and(dow between 0 and 6 and hour between 0 and 23 and installs > 0) from public.admin_usage_heatmap(90)),
               'cells are weekday 0-6, hour 0-23, never empty');
select test.as_('postgres');

-- ---------------------------------------------------------------------------------------------------------
-- Phase 2: the hourly check-in with the phone's UTC offset, and local-time buckets
-- ---------------------------------------------------------------------------------------------------------
select test.ok((select dow = 2 and hour = 12 from kova_private.usage_bucket('2026-01-13 03:00Z', 540))
               and (select dow = 1 and hour = 19 from kova_private.usage_bucket('2026-01-13 03:00Z', -480))
               and (select dow = 2 and hour = 8 from kova_private.usage_bucket('2026-01-13 03:00Z', 345))
               and (select dow = 1 and hour = 22 from kova_private.usage_bucket('2026-01-13 03:00Z', null)),
               'local buckets: Tokyo +9 is Tue 12:00, Los Angeles -8 is Mon 19:00, Nepal +5:45 is Tue 08:00 (hour 8), no offset is Eastern');
delete from kova_private.app_client_hours;
select test.as_('anon');
select public.report_client_hour('28282828-0000-0000-0000-0000000000f1', 'ios', '1.0.0', '90', '26.1', 'production', null, -300);
select test.as_('postgres');
select test.ok((select count(*) = 1 and bool_and(utc_offset_minutes = -300 and hour = date_trunc('hour', now(), 'UTC'))
                  from kova_private.app_client_hours where install_id = '28282828-0000-0000-0000-0000000000f1'),
               'report_client_hour records the hour with the phone''s offset');
select test.ok(exists (select 1 from public.app_clients where install_id = '28282828-0000-0000-0000-0000000000f1' and app_version = '1.0.0' and build = '90'),
               'and does everything report_client does (the install is recorded)');
-- Only the current hour's row: an earlier hour keeps the offset it was recorded with.
insert into kova_private.app_client_hours (hour, platform, install_id, utc_offset_minutes)
values (date_trunc('hour', now(), 'UTC') - interval '1 hour', 'ios', '28282828-0000-0000-0000-0000000000f1', 60);
select test.as_('anon');
select public.report_client_hour('28282828-0000-0000-0000-0000000000f1', 'ios', '1.0.0', '90', '26.1', 'production', null, -240);
select test.as_('postgres');
select test.ok((select utc_offset_minutes from kova_private.app_client_hours where install_id = '28282828-0000-0000-0000-0000000000f1'
                   and hour = date_trunc('hour', now(), 'UTC') - interval '1 hour') = 60
               and (select utc_offset_minutes from kova_private.app_client_hours where install_id = '28282828-0000-0000-0000-0000000000f1'
                   and hour = date_trunc('hour', now(), 'UTC')) = -240,
               'a check-in sets the offset on the current hour''s row only (the last offset in the hour wins)');
-- And only on its own platform's row (a hand-made row for the same install id on another platform keeps null).
insert into kova_private.app_client_hours (hour, platform, install_id) values (date_trunc('hour', now(), 'UTC'), 'web', '28282828-0000-0000-0000-0000000000f1');
select test.as_('anon');
select public.report_client_hour('28282828-0000-0000-0000-0000000000f1', 'ios', '1.0.0', '90', '26.1', 'production', null, -180);
select test.as_('postgres');
select test.ok((select utc_offset_minutes from kova_private.app_client_hours where install_id = '28282828-0000-0000-0000-0000000000f1'
                   and hour = date_trunc('hour', now(), 'UTC') and platform = 'web') is null
               and (select utc_offset_minutes from kova_private.app_client_hours where install_id = '28282828-0000-0000-0000-0000000000f1'
                   and hour = date_trunc('hour', now(), 'UTC') and platform = 'ios') = -180,
               'the offset goes on the reporting platform''s row only');
delete from kova_private.app_client_hours where install_id = '28282828-0000-0000-0000-0000000000f1' and platform = 'web';
-- The accepted range is -12:00 to +14:00, both ends included.
select test.as_('anon');
select public.report_client_hour('28282828-0000-0000-0000-0000000000a1', 'ios', '1.0.0', '90', null, 'production', null, -720);
select public.report_client_hour('28282828-0000-0000-0000-0000000000a2', 'ios', '1.0.0', '90', null, 'production', null, 840);
select public.report_client_hour('28282828-0000-0000-0000-0000000000a3', 'ios', '1.0.0', '90', null, 'production', null, -721);
select public.report_client_hour('28282828-0000-0000-0000-0000000000a4', 'ios', '1.0.0', '90', null, 'production', null, 841);
select test.as_('postgres');
select test.ok((select array_agg(coalesce(utc_offset_minutes::text, 'null') order by install_id) from kova_private.app_client_hours
                 where install_id in ('28282828-0000-0000-0000-0000000000a1', '28282828-0000-0000-0000-0000000000a2',
                                      '28282828-0000-0000-0000-0000000000a3', '28282828-0000-0000-0000-0000000000a4'))
               = array['-720', '840', 'null', 'null'],
               'offsets -720 and 840 are kept; -721 and 841 are recorded as unknown');
select test.as_('anon');
select public.report_client_hour('28282828-0000-0000-0000-0000000000f2', 'web', '1.0.9', '40', null, 'production', null, 900);
select public.report_client_hour('28282828-0000-0000-0000-0000000000f3', 'android', '1.0.0', '12', null, 'production', null, null);
select test.err($$select public.report_client_hour('28282828-0000-0000-0000-0000000000f4', 'windows', '1.0.0', '1', null, null, null, 0)$$, '22023',
                'report_client''s own checks apply (an unknown platform is refused)');
select test.as_('postgres');
select test.ok((select count(*) = 2 and bool_and(utc_offset_minutes is null) from kova_private.app_client_hours
                 where install_id in ('28282828-0000-0000-0000-0000000000f2', '28282828-0000-0000-0000-0000000000f3')),
               'an offset outside -12:00..+14:00, or none, records the hour without one (Eastern in the heatmap)');
-- Another account's install: report_client refuses to touch it, so its hour row keeps its own offset.
insert into public.app_clients (install_id, platform, app_version, build, channel, user_id)
values ('28282828-0000-0000-0000-0000000000f5', 'ios', '1.0.0', '90', 'production', '00000000-0000-0000-0000-000000002801');
update public.app_clients set last_seen = now() - interval '2 hours' where install_id = '28282828-0000-0000-0000-0000000000f5';
update kova_private.app_client_hours set utc_offset_minutes = 60 where install_id = '28282828-0000-0000-0000-0000000000f5';
select test.as_('00000000-0000-0000-0000-000000002802');
select public.report_client_hour('28282828-0000-0000-0000-0000000000f5', 'ios', '1.0.0', '90', null, 'production', null, -600);
select test.as_('postgres');
select test.ok((select bool_and(utc_offset_minutes = 60) and count(*) >= 1 from kova_private.app_client_hours where install_id = '28282828-0000-0000-0000-0000000000f5')
               and (select last_seen < now() from public.app_clients where install_id = '28282828-0000-0000-0000-0000000000f5'),
               'a check-in naming another account''s install changes neither the install nor its hour''s offset');
-- A signed-out call on a signed-in install is admitted by report_client (it moves last_seen), so it may set
-- that hour's offset too: the same trust, pinned here so a change to it is deliberate.
select test.as_('anon');
select public.report_client_hour('28282828-0000-0000-0000-0000000000f5', 'ios', '1.0.0', '90', null, 'production', null, 120);
select test.as_('postgres');
select test.ok((select utc_offset_minutes from kova_private.app_client_hours where install_id = '28282828-0000-0000-0000-0000000000f5'
                   and hour = date_trunc('hour', now(), 'UTC')) = 120
               and (select user_id from public.app_clients where install_id = '28282828-0000-0000-0000-0000000000f5') = '00000000-0000-0000-0000-000000002801',
               'a signed-out check-in on a signed-in install sets the hour''s offset, as report_client admits it (the account stays bound)');
-- The heatmap places each hour in the phone's local time where it is known.
delete from kova_private.app_client_hours;
insert into kova_private.app_client_hours (hour, platform, install_id, utc_offset_minutes) values
    (date_trunc('hour', now(), 'UTC') - interval '3 hours', 'ios', '28282828-0000-0000-0000-0000000000f1', 540),
    (date_trunc('hour', now(), 'UTC') - interval '3 hours', 'android', '28282828-0000-0000-0000-0000000000f3', null);
create temp table t_local as
    select (select b.dow || ':' || b.hour from kova_private.usage_bucket(date_trunc('hour', now(), 'UTC') - interval '3 hours', 540) b) as tokyo,
           (select b.dow || ':' || b.hour from kova_private.usage_bucket(date_trunc('hour', now(), 'UTC') - interval '3 hours') b) as eastern;
grant select on t_local to authenticated;
select test.as_('00000000-0000-0000-0000-000000002801');
select test.ok((select dow || ':' || hour from public.admin_usage_heatmap(1, 'ios')) = (select tokyo from t_local)
               and (select dow || ':' || hour from public.admin_usage_heatmap(1, 'android')) = (select eastern from t_local),
               'the heatmap uses the phone''s local time where the offset is known, Eastern time otherwise');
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
