-- Functional rollback for migration 0027 (security hardening). Kept out of supabase/migrations on purpose:
-- run it by hand, as the database owner, only if 0027 breaks the apps. See docs/security-migration.md.
--
-- Restored to the pre-0027 behaviour (everything the iOS, Android and web apps touch):
--   * public.traffic_reports is 0008's security_invoker view again, with 0008's insert trigger, the base
--     table's RLS policies deciding, and the kova_private grants 0008 made. Reports hidden by flags show again.
--   * Flags: the old insert policy and the two-flag automatic delete; the new guard and hide triggers go.
--   * Feedback, client_errors, screenshot uploads: the old policies and grants, no guard triggers or limits.
--   * report_client / report_coverage: the 0023 / 0013 bodies (no limits, no install binding).
--   * speed_limits_in_box / cameras_in_box: no box-size check. sync_snapshots: no size cap (and no clamp from an
--     earlier 0027 revision).
--   * anon reads every app_config column; non-admin functions are executable by anon/authenticated again,
--     and new functions get Supabase's default execute grants again.
--   * Admin MFA is switched off (require_admin_mfa = 'false'), so nobody stays locked out of Tower.
--
-- Kept (no app depends on the old behaviour, and putting it back would re-open what 0027 fixed):
--   viewer masking in the admin_* reads and owner-only actions, Moderation for editors and owners only, admin_log as internal, the 'viewer' default,
--   the push throttle and generic push text, push_subscriptions tied to admin_users, the digest job reading
--   its secret from Vault and recording its runs (digest_runs, the settle job, admin_digest_runs), admin_delete_feedback / admin_feedback_contacts / admin_resolve_flagged_report,
--   the rate_hits table, the hidden_at columns, held_reports, the authenticator approvals (unused while
--   two-factor is not required), feedback deletes only through admin_delete_feedback (no REST delete),
--   push_test_allowed, and revoked TRUNCATE/unused write grants. Also kept: sync_snapshots' version column and
--   newest-wins trigger (the contract iOS, Android and the web share, also installed by the iOS schema), the
--   audit trigger that logs deleted feedback without its text, and tower-tiles' aal2 check and rolling window
--   (admin_tiles_ok, tile_checks). Also kept: a deleted account's feedback going with it on every path
--   (forget_account_feedback, queuing only the account's own screenshots, and the auth.users trigger that sweeps
--   it when an account is deleted directly through Supabase Auth), and the cron clean-up of inline digest secrets.
-- Rerunnable. Re-apply 0027 afterwards with supabase/migrations/0027_security_hardening.sql.
begin;

-- MFA off first, so every role helper answers as before 0027.
update kova_private.settings set value = 'false' where key = 'require_admin_mfa';

-- ---- Traffic reports (0008) -----------------------------------------------------------------------
drop trigger if exists traffic_reports_delete on public.traffic_reports;
drop function if exists public.traffic_reports_delete();
-- Hidden reports are no longer kept when deleted (held_reports itself and what it holds stay).
drop trigger if exists hold_hidden_report on kova_private.traffic_reports;
drop function if exists kova_private.hold_hidden_report();
create or replace view public.traffic_reports as
select r.id,
       case when r.user_id = (select auth.uid()) or (select public.is_admin()) then r.user_id
            else '00000000-0000-0000-0000-000000000000'::uuid end as user_id,
       r.kind, r.latitude, r.longitude, r.created_at
from kova_private.traffic_reports r;
alter view public.traffic_reports reset (security_barrier);
alter view public.traffic_reports set (security_invoker = true);
alter view public.traffic_reports alter column id set default gen_random_uuid();
alter view public.traffic_reports alter column created_at set default now();
comment on view public.traffic_reports is 'Traffic reports with the reporter hidden from other users. Base table: kova_private.traffic_reports.';

create or replace function public.traffic_reports_insert() returns trigger language plpgsql set search_path = ''
as $$ begin
    insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at)
    values (coalesce(new.id, gen_random_uuid()), new.user_id, new.kind, new.latitude, new.longitude, coalesce(new.created_at, now()))
    returning id, created_at into new.id, new.created_at;
    return new;
end $$;
drop trigger if exists traffic_reports_insert on public.traffic_reports;
create trigger traffic_reports_insert instead of insert on public.traffic_reports for each row execute function public.traffic_reports_insert();

alter table kova_private.traffic_reports drop constraint if exists traffic_reports_not_future;
alter table kova_private.traffic_reports drop constraint if exists traffic_reports_sane;
grant usage on schema kova_private to anon, authenticated, service_role;
revoke all on public.traffic_reports from public, anon, authenticated;
grant select, insert, delete on public.traffic_reports to authenticated;
grant select on public.traffic_reports to anon;
revoke all on kova_private.traffic_reports from public, anon;
grant select, insert, delete on kova_private.traffic_reports to authenticated;
grant select on kova_private.traffic_reports to anon;
grant all on kova_private.traffic_reports to service_role;
-- The private tables 0027 created stay closed even with schema usage back.
revoke all on all tables in schema kova_private from anon, authenticated;
grant select, insert, delete on kova_private.traffic_reports to authenticated;
grant select on kova_private.traffic_reports to anon;
-- The base table's insert policy calls this as the caller again.
grant execute on function public.is_blocked_reporter() to authenticated;

-- ---- Flags: old policy, two flags delete -----------------------------------------------------------
drop trigger if exists traffic_report_flags_guard on public.traffic_report_flags;
drop function if exists public.traffic_report_flags_guard();
drop trigger if exists hide_heavily_flagged_report on public.traffic_report_flags;
drop function if exists public.hide_heavily_flagged_report();
drop policy if exists "Users flag as themselves" on public.traffic_report_flags;
drop policy if exists "Users flag others' reports" on public.traffic_report_flags;
create policy "Users flag others' reports" on public.traffic_report_flags for insert to authenticated
    with check (auth.uid() = flagged_by
                and not exists (select 1 from public.traffic_reports r where r.id = report_id and r.user_id = auth.uid()));
create or replace function public.remove_heavily_flagged_report()
returns trigger language plpgsql security definer set search_path = ''
as $$ begin
    if (select count(*) from public.traffic_report_flags where report_id = new.report_id) >= 2 then
        delete from kova_private.traffic_reports where id = new.report_id;
    end if;
    return new;
end $$;
drop trigger if exists remove_heavily_flagged_report on public.traffic_report_flags;
create trigger remove_heavily_flagged_report after insert on public.traffic_report_flags for each row execute function public.remove_heavily_flagged_report();
grant select, insert on public.traffic_report_flags to authenticated;

drop function if exists public.admin_moderation(integer, integer);
create or replace function public.admin_moderation()
returns json language plpgsql stable security definer set search_path = ''
as $$ begin
    -- Kept from 0027: reporter ids and hidden report locations are for editors and owners, not viewers.
    if not public.admin_can_write() then raise exception 'Editors only' using errcode = '42501'; end if;
    return json_build_object(
        'threshold', 2,
        'hides', false,
        'flags_30d', (select count(*) from public.traffic_report_flags where created_at > now() - interval '30 days'),
        'hidden_count', (select count(*) from kova_private.traffic_reports where hidden_at is not null),
        'flagged', (select coalesce(json_agg(x order by x.last desc), '[]'::json) from (
            select f.report_id, count(*) as flags, max(f.created_at) as last, r.kind, r.latitude, r.longitude, r.user_id as reporter, r.created_at as reported_at,
                   (r.id is null) as removed, r.hidden_at, r.hidden_reason
              from public.traffic_report_flags f left join kova_private.traffic_reports r on r.id = f.report_id
             group by f.report_id, r.id, r.kind, r.latitude, r.longitude, r.user_id, r.created_at, r.hidden_at, r.hidden_reason
             order by max(f.created_at) desc limit 100) x),
        'flaggers', (select coalesce(json_agg(x order by x.flags desc), '[]'::json) from (
            select f.flagged_by as user_id, count(*) as flags, max(f.created_at) as last from public.traffic_report_flags f
             where f.created_at > now() - interval '30 days' group by 1 order by 2 desc limit 20) x),
        'blocked', (select coalesce(json_agg(b order by b.created_at desc), '[]'::json) from public.blocked_reporters b));
end $$;
-- A new function (the two-argument one was dropped), so it has no grant yet: Tower calls it as authenticated.
revoke all on function public.admin_moderation() from public, anon;
grant execute on function public.admin_moderation() to authenticated, service_role;

-- ---- Feedback and screenshots -------------------------------------------------------------------
drop trigger if exists feedback_guard on public.feedback;
drop function if exists public.feedback_guard();
drop trigger if exists feedback_screenshot_bind on public.feedback;
drop function if exists public.feedback_screenshot_bind();
alter table public.feedback drop constraint if exists feedback_screenshot_path_bound;
-- The 0027-owned function has one dependent trigger. Removing it also removes the trigger
-- without requiring ownership of the managed Storage table.
drop function if exists kova_private.guard_screenshot_upload() cascade;
grant select on public.feedback to authenticated;  -- every column again, contact included ("Admins read" decides)
do $$ begin
    if to_regclass('storage.objects') is not null then
        execute 'drop policy if exists "Kova screenshot visibility" on storage.objects';
        execute 'drop policy if exists "Anyone can upload feedback screenshots" on storage.objects';
        execute $p$create policy "Anyone can upload feedback screenshots" on storage.objects for insert to anon, authenticated
                   with check (bucket_id = 'feedback-screenshots')$p$;
        execute 'drop policy if exists "Admins delete feedback screenshots" on storage.objects';
        execute $p$create policy "Admins delete feedback screenshots" on storage.objects for delete to authenticated
                   using (bucket_id = 'feedback-screenshots' and (select public.is_admin()))$p$;
    end if;
end $$;
-- No Storage policy or trigger uses the policy helpers any more. 0027's feedback insert policy does, so it goes
-- with them and the pre-0027 one is put back (filed as yourself or anonymously, no screenshot check).
drop policy if exists "Anyone can send feedback" on public.feedback;
drop schema if exists kova_policy cascade;
create policy "Anyone can send feedback" on public.feedback for insert to anon, authenticated
    with check (user_id is null or user_id = auth.uid());

-- ---- client_errors (kova-web's policy) -----------------------------------------------------------
do $$ begin
    if to_regclass('public.client_errors') is not null then
        execute 'drop trigger if exists client_errors_guard on public.client_errors';
        execute 'drop policy if exists "Anyone can file an error report" on public.client_errors';
        execute $p$create policy "Anyone can file an error report" on public.client_errors for insert to anon, authenticated
                   with check (length(message) <= 2000 and (stack is null or length(stack) <= 8000))$p$;
        execute 'grant insert on public.client_errors to anon, authenticated';
        execute 'grant select on public.client_errors to authenticated';
    end if;
end $$;
drop function if exists public.client_errors_guard();

-- ---- Push: endpoint host check off (a new push service must not be refused); FK and throttle stay ----
do $$ begin
    if to_regclass('public.push_subscriptions') is not null then
        alter table public.push_subscriptions drop constraint if exists push_subscriptions_endpoint_host;
    end if;
end $$;

-- ---- App functions -------------------------------------------------------------------------------
create or replace function public.report_client(install_id uuid, platform text, app_version text, build text default null,
                                                os_version text default null, channel text default null, config_keys text[] default null)
returns void language plpgsql security definer set search_path = ''
as $$
#variable_conflict use_column
declare ch text := case when lower(report_client.channel) in ('production', 'beta', 'test', 'dev') then lower(report_client.channel) else 'production' end;
        keys text[];
begin
    if report_client.platform not in ('ios', 'android', 'web') then raise exception 'Unknown platform' using errcode = '22023'; end if;
    if report_client.config_keys is not null then
        select array_agg(distinct left(k, 64)) into keys from (select unnest(report_client.config_keys[1:64]) k) x where k ~ '^[a-z0-9_.]+$';
        keys := coalesce(keys, '{}');
    end if;
    insert into public.app_clients (install_id, platform, app_version, build, os_version, user_id, channel, config_keys)
    values (report_client.install_id, report_client.platform, left(report_client.app_version, 32), left(report_client.build, 32),
            left(report_client.os_version, 64), auth.uid(), ch, keys)
    on conflict (install_id) do update set platform = excluded.platform, app_version = excluded.app_version,
        build = excluded.build, os_version = excluded.os_version, channel = excluded.channel,
        config_keys = case when report_client.config_keys is not null then excluded.config_keys
                           when public.app_clients.platform = excluded.platform and public.app_clients.app_version is not distinct from excluded.app_version
                                and public.app_clients.build is not distinct from excluded.build then public.app_clients.config_keys
                           else null end,
        user_id = coalesce(excluded.user_id, public.app_clients.user_id), last_seen = now();
    if public.client_counted(report_client.platform, left(report_client.app_version, 32), left(report_client.build, 32), ch) then
        insert into public.app_client_days (day, platform, install_id, user_id)
        values ((now() at time zone 'utc')::date, report_client.platform, report_client.install_id, auth.uid())
        on conflict (day, platform, install_id) do update
            set user_id = coalesce(excluded.user_id, public.app_client_days.user_id);
    end if;
end $$;

create or replace function public.report_coverage(install_id uuid, platform text, app_version text, cells jsonb)
returns void language plpgsql security definer set search_path = ''
as $$
#variable_conflict use_column
declare c jsonb; m real;
begin
    if report_coverage.platform not in ('ios', 'android', 'web') then raise exception 'Unknown platform' using errcode = '22023'; end if;
    if jsonb_typeof(cells) <> 'array' or jsonb_array_length(cells) > 100 then raise exception 'cells must be an array of at most 100' using errcode = '22023'; end if;
    for c in select * from jsonb_array_elements(cells) loop
        m := least(greatest(coalesce((c->>'miles')::real, 0), 0), 500);
        continue when m = 0 or (c->>'lat') is null or (c->>'lon') is null;
        insert into public.coverage_cells as t (day, platform, install_id, cell_lat, cell_lon, region, app_version,
                                                miles, miles_limit_db, miles_limit_osm, miles_limit_none, miles_rural, miles_sparse)
        values ((now() at time zone 'utc')::date, report_coverage.platform, report_coverage.install_id,
                round((c->>'lat')::numeric, 1), round((c->>'lon')::numeric, 1), left(c->>'region', 32), left(report_coverage.app_version, 32),
                m,
                least(greatest(coalesce((c->>'limit_db')::real, 0), 0), m),
                least(greatest(coalesce((c->>'limit_osm')::real, 0), 0), m),
                least(greatest(coalesce((c->>'limit_none')::real, 0), 0), m),
                least(greatest(coalesce((c->>'rural')::real, 0), 0), m),
                least(greatest(coalesce((c->>'sparse')::real, 0), 0), m))
        on conflict (day, platform, install_id, cell_lat, cell_lon) do update set
            miles = least(t.miles + excluded.miles, 2000),
            miles_limit_db = least(t.miles_limit_db + excluded.miles_limit_db, 2000),
            miles_limit_osm = least(t.miles_limit_osm + excluded.miles_limit_osm, 2000),
            miles_limit_none = least(t.miles_limit_none + excluded.miles_limit_none, 2000),
            miles_rural = least(t.miles_rural + excluded.miles_rural, 2000),
            miles_sparse = least(t.miles_sparse + excluded.miles_sparse, 2000),
            region = coalesce(excluded.region, t.region), app_version = excluded.app_version, updated_at = now();
    end loop;
end $$;

-- Box queries without the size check (search_path stays pinned).
create or replace function public.speed_limits_in_box(p_south double precision, p_west double precision, p_north double precision, p_east double precision, p_max integer default 6000)
returns jsonb language plpgsql stable security definer set search_path = '' as $f$
begin
    return (select coalesce(jsonb_agg(jsonb_build_object('mph', t.mph, 'path', t.path, 'authoritative', t.authoritative)), '[]'::jsonb)
    from (
        select s.mph, s.path, s.authoritative
        from public.speed_limit_segments s
        where box(point(s.west, s.south), point(s.east, s.north)) && box(point(p_west, p_south), point(p_east, p_north))
          and s.region <> all (public.disabled_regions('speed_limits'))
          and s.source <> all (public.disabled_regions('speed_limit_sources'))
        order by s.authoritative desc, s.id
        limit least(greatest(p_max, 1), 8000)
    ) t);
end $f$;
do $$ begin
    if to_regclass('public.enforcement_cameras') is not null then
        execute $fn$
        create or replace function public.cameras_in_box(p_south double precision, p_west double precision, p_north double precision, p_east double precision)
        returns json language plpgsql stable security definer set search_path = ''
        as $body$ begin
            return (select coalesce(json_agg(json_build_object('id', c.id, 'kind', c.kind, 'lat', c.lat, 'lon', c.lon,
                    'bearing', c.travel_bearing, 'mph', c.mph, 'name', c.name)), '[]'::json)
               from (select * from public.enforcement_cameras e
                      where e.lat between p_south and p_north and e.lon between p_west and p_east
                        and e.source <> all (public.disabled_regions('camera_sources'))
                      limit 2000) c);
        end $body$
        $fn$;
    end if;
end $$;

alter table public.sync_snapshots drop constraint if exists sync_snapshots_size_cap;
-- The newest-wins trigger and version column stay: they are the apps' shared sync contract, not a 0027 limit.
drop trigger if exists sync_snapshots_touch on public.sync_snapshots;
drop function if exists public.sync_snapshots_touch();

-- ---- Grants --------------------------------------------------------------------------------------
-- The app RPCs the apps called before 0027, by exact signature, callable again as before (signed-out ones for
-- anon too). Nothing else in public is granted back: 0027's internal and service-role routines
-- (storage_orphan_screenshots, push_test_allowed, push_recipient_now, digest_recipient_now, admin_log...) stay
-- service-role only, and admin_* keep their 0027 grants (authenticated).
do $$ declare g record; begin
    for g in select * from (values
        ('public.report_client(uuid,text,text,text,text,text,text[])', 'anon, authenticated'),
        ('public.report_client(uuid,text,text,text,text)', 'anon, authenticated'),
        ('public.report_coverage(uuid,text,text,jsonb)', 'anon, authenticated'),
        ('public.speed_limits_in_box(double precision,double precision,double precision,double precision,integer)', 'anon, authenticated'),
        ('public.cameras_in_box(double precision,double precision,double precision,double precision)', 'anon, authenticated'),
        ('public.disabled_regions(text)', 'anon, authenticated'),
        ('public.is_admin()', 'anon, authenticated'),
        ('public.delete_my_account()', 'authenticated'),
        ('public.is_blocked_reporter()', 'anon, authenticated'),  -- pre-0027 default grant; answers only about the caller
        ('public.client_counted(text,text,text,text)', 'authenticated')) v(sig, grantees) loop
        if to_regprocedure(g.sig) is not null then
            execute format('grant execute on function %s to %s', to_regprocedure(g.sig), g.grantees);
        end if;
    end loop;
end $$;
alter default privileges grant execute on functions to public;
alter default privileges in schema public grant execute on functions to anon, authenticated;
do $$ begin
    if exists (select 1 from pg_roles where rolname = 'supabase_admin') then
        begin
            execute 'alter default privileges for role supabase_admin grant execute on functions to public';
            execute 'alter default privileges for role supabase_admin in schema public grant execute on functions to anon, authenticated';
        exception when insufficient_privilege then null;
        end;
    end if;
end $$;
grant select on public.app_config to anon;

notify pgrst, 'reload schema';
-- 0027's install lock (report_client and report_coverage above no longer call it).
drop function if exists kova_private.lock_install(uuid);
commit;
