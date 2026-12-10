-- Rolls back 0028 (usage by weekday and hour): the prune job, the check-in trigger, the heatmap and the hours
-- table with everything in it. Nothing else depends on them. Safe to re-run. 0027's reviewed list keeps naming
-- public.admin_usage_heatmap(integer,text); a routine missing from the database is skipped there.
do $$ begin
    if to_regnamespace('cron') is not null and exists (select 1 from cron.job where jobname = 'tower-usage-hours-prune') then
        perform cron.unschedule('tower-usage-hours-prune');
    end if;
end $$;
drop trigger if exists kova_log_client_hour on public.app_clients;
drop function if exists kova_private.log_client_hour();
drop function if exists public.admin_usage_heatmap(integer, text);
drop function if exists kova_private.prune_client_hours();
drop function if exists public.report_client_hour(uuid, text, text, text, text, text, text[], integer);
drop function if exists kova_private.usage_bucket(timestamptz, integer);
drop function if exists kova_private.usage_bucket(timestamptz);
drop table if exists kova_private.app_client_hours;
