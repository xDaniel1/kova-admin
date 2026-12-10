-- 0028: when people use the apps (Tower's usage heatmap, Phases 1 and 2). Apply AFTER 0027. Safe to re-run, also
-- over an earlier copy of this file (Phase 1 only): it adds what is missing.
--
-- app_client_days answers "how many installs opened the app on a day", but not at what hour. This adds one row
-- per install per clock hour in which it checked in, kept 90 days, and an admin-only weekday x hour summary.
--
-- What is stored: the UTC hour, the platform, the install id (already in app_clients; used here to count each
-- install once per hour) and, from apps that send it, the phone's UTC offset in minutes. No account id, location or app version in this table, but the install id is the one
-- app_clients keeps next to a signed-in install's account id, so an admin could link the hours to an account
-- through it. Rows older than 90 days are deleted by a daily job (so a row can outlive that by up to a day).
--
-- How it is recorded: a trigger on public.app_clients, the row report_client upserts on every admitted check-in
-- (a new install, or last_seen moved to now()). report_client itself is 0027's and is not redefined here, so a
-- later re-run of 0027 cannot silently stop the logging. Other writes to app_clients (an account deletion nulling
-- user_id, an admin edit) leave last_seen alone and log nothing. Local and test builds (client_counted) are left
-- out, as in the daily counts.
--
-- Phase 2: the apps check in at launch and whenever they come back to the foreground, at most once per UTC hour,
-- through report_client_hour (below): report_client, then the phone's UTC offset on that hour's row. The heatmap
-- places an hour in the phone's own local time where the offset is known, and in Eastern time (America/New_York)
-- for check-ins without one (older app versions, or report_client called directly). Apps fall back to
-- report_client where this function is missing, so they work before 0028 is applied.
-- Rows keep only the UTC hour, so in zones with a half- or quarter-hour offset (India +5:30, Nepal +5:45,
-- Newfoundland -3:30) a check-in lands in the local hour that the UTC hour starts in: up to 45 minutes early.
-- The offset is written by whoever reports the install in that hour, with report_client's own trust: a
-- signed-out caller who knows an install id can already move its last_seen, and the last offset in the hour wins.

do $$ begin
    if to_regprocedure('kova_private.api_grants()') is null then
        raise notice '0027 is not applied yet. 0028 works without it, but apply 0027 next (its reviewed grants include the heatmap).';
    end if;
end $$;

create table if not exists kova_private.app_client_hours (
    hour timestamptz not null,
    platform text not null,
    install_id uuid not null,
    primary key (hour, platform, install_id),
    constraint app_client_hours_on_the_hour check (hour = date_trunc('hour', hour, 'UTC')),
    constraint app_client_hours_platform check (platform in ('ios', 'android', 'web'))
);
-- Phase 2: minutes east of UTC at the check-in (New York in winter is -300). Real offsets run from -12:00 to +14:00.
alter table kova_private.app_client_hours add column if not exists utc_offset_minutes smallint
    constraint app_client_hours_utc_offset check (utc_offset_minutes between -720 and 840);
revoke all on kova_private.app_client_hours from public, anon, authenticated;

create or replace function kova_private.log_client_hour()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
    if public.client_counted(new.platform, new.app_version, new.build, new.channel) then
        insert into kova_private.app_client_hours (hour, platform, install_id)
        values (date_trunc('hour', now(), 'UTC'), new.platform, new.install_id)
        on conflict do nothing;
    end if;
    return null;
end $$;
revoke all on function kova_private.log_client_hour() from public, anon, authenticated;

drop trigger if exists kova_log_client_hour on public.app_clients;
create trigger kova_log_client_hour
    after insert or update of last_seen on public.app_clients
    for each row execute function kova_private.log_client_hour();

-- Retention: 90 days (a row can outlive that by up to a day, until the next run). Daily at 08:17 UTC through pg_cron when it is installed; otherwise the notice says so and
-- the summary below still never reads past 90 days.
create or replace function kova_private.prune_client_hours()
returns integer language plpgsql security definer set search_path = ''
as $$
declare gone integer;
begin
    delete from kova_private.app_client_hours where hour < now() - interval '90 days';
    get diagnostics gone = row_count;
    return gone;
end $$;
revoke all on function kova_private.prune_client_hours() from public, anon, authenticated;
do $$ begin
    if to_regnamespace('cron') is null or to_regprocedure('cron.schedule(text,text,text)') is null then
        raise notice 'pg_cron is not installed; schedule select kova_private.prune_client_hours() daily once it is.';
    else
        if exists (select 1 from cron.job where jobname = 'tower-usage-hours-prune') then
            perform cron.unschedule('tower-usage-hours-prune');
        end if;
        perform cron.schedule('tower-usage-hours-prune', '17 8 * * *', 'select kova_private.prune_client_hours()');
    end if;
end $$;

-- The Eastern-time weekday (0 = Sunday) and hour of a UTC hour. Its own function so the tests can check it on
-- fixed instants either side of a daylight-saving change.
create or replace function kova_private.usage_bucket(utc_hour timestamptz, out dow smallint, out hour smallint)
language sql immutable set search_path = ''
as $$ select extract(dow from utc_hour at time zone 'America/New_York')::smallint,
             extract(hour from utc_hour at time zone 'America/New_York')::smallint $$;
revoke all on function kova_private.usage_bucket(timestamptz) from public, anon, authenticated;
-- The phone's own weekday and hour when the check-in sent its UTC offset; Eastern time when it did not.
create or replace function kova_private.usage_bucket(utc_hour timestamptz, utc_offset_minutes integer, out dow smallint, out hour smallint)
language sql immutable set search_path = ''
as $$ select case when utc_offset_minutes is null then b.dow
                  else extract(dow from (utc_hour + utc_offset_minutes * interval '1 minute') at time zone 'UTC')::smallint end,
             case when utc_offset_minutes is null then b.hour
                  else extract(hour from (utc_hour + utc_offset_minutes * interval '1 minute') at time zone 'UTC')::smallint end
        from kova_private.usage_bucket(utc_hour) b $$;
revoke all on function kova_private.usage_bucket(timestamptz, integer) from public, anon, authenticated;

-- Phase 2 check-in: everything report_client does (0027's, called as is: validation, rate limits, the install's
-- account binding, app_clients and the hour row through the trigger), then the phone's UTC offset on this hour's
-- row. The offset is written only when report_client really recorded this check-in now (last_seen = now(), the
-- transaction's time), so a refused, rate-limited or other account's call changes nothing. An offset outside
-- -12:00..+14:00 is ignored. Signed-out and signed-in apps call it, as they call report_client.
create or replace function public.report_client_hour(install_id uuid, platform text, app_version text, build text default null,
                                                     os_version text default null, channel text default null,
                                                     config_keys text[] default null, utc_offset_minutes integer default null)
returns void language plpgsql security definer set search_path = ''
as $$
begin
    perform public.report_client(report_client_hour.install_id, report_client_hour.platform, report_client_hour.app_version,
                                 report_client_hour.build, report_client_hour.os_version, report_client_hour.channel,
                                 report_client_hour.config_keys);
    if report_client_hour.utc_offset_minutes between -720 and 840
       and exists (select 1 from public.app_clients c where c.install_id = report_client_hour.install_id and c.last_seen = now()) then
        update kova_private.app_client_hours h set utc_offset_minutes = report_client_hour.utc_offset_minutes
         where h.hour = date_trunc('hour', now(), 'UTC') and h.install_id = report_client_hour.install_id
           and h.platform = report_client_hour.platform;
    end if;
end $$;
-- On 0027's reviewed list too (re-runs of 0027 grant it again).
revoke all on function public.report_client_hour(uuid, text, text, text, text, text, text[], integer) from public, anon, authenticated;
grant execute on function public.report_client_hour(uuid, text, text, text, text, text, text[], integer) to anon, authenticated, service_role;

-- Distinct installs that checked in during each weekday and hour (the phone's local time where known, else
-- Eastern time) over the last `days` days
-- (1-90), for one platform or all (null). Admins only. At most 168 rows; empty cells are left out.
-- dow: 0 = Sunday ... 6 = Saturday. hour: 0-23.
create or replace function public.admin_usage_heatmap(days integer default 28, platform text default null)
returns table (dow smallint, hour smallint, installs integer)
language plpgsql stable security definer set search_path = ''
as $$
begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    if admin_usage_heatmap.days is null or admin_usage_heatmap.days not between 1 and 90 then
        raise exception 'days must be between 1 and 90' using errcode = '22023';
    end if;
    if admin_usage_heatmap.platform is not null and admin_usage_heatmap.platform not in ('ios', 'android', 'web') then
        raise exception 'Unknown platform' using errcode = '22023';
    end if;
    -- The last `days` x 24 whole hours (strictly after the bound, so the current weekday-hour is not counted
    -- twice). Local and test builds were left out when the hour was logged (log_client_hour), so an install that
    -- later moves to such a build keeps the hours it logged before.
    return query
        select b.dow, b.hour, count(distinct h.install_id)::integer
          from kova_private.app_client_hours h
          cross join lateral kova_private.usage_bucket(h.hour, h.utc_offset_minutes) b
         where h.hour > date_trunc('hour', now(), 'UTC') - (admin_usage_heatmap.days * interval '24 hours')
           and (admin_usage_heatmap.platform is null or h.platform = admin_usage_heatmap.platform)
         group by 1, 2
         order by 1, 2;
end $$;
-- On 0027's reviewed list (kova_private.api_grants), so a re-run of 0027 grants it again; granted here because
-- 0027 ran before this function existed.
revoke all on function public.admin_usage_heatmap(integer, text) from public, anon, authenticated;
grant execute on function public.admin_usage_heatmap(integer, text) to authenticated, service_role;
