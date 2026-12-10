# Security migration 0027

`supabase/migrations/0027_security_hardening.sql` closes the database findings from the December 2026
security review. This page covers what changed, what the apps and Tower must do, how to apply it, and how
to undo it.

- Migration: `supabase/migrations/0027_security_hardening.sql` (rerunnable, one transaction)
- Rollback: `supabase/rollback/0027_security_hardening_rollback.sql` (functional, see the end of this page)
- Tests: `supabase/tests/run.sh` (local Postgres, no Docker needed; see Tests below)

## Order of deployment

1. Deploy Tower from a build that includes this branch (BUILD 11 or later). Older Tower builds read
   `feedback` with `select=*`. After 0027 that request is refused, because `feedback.contact` is no longer
   selectable directly. Tower 11 also adds the MFA screens, the flagged-report decisions and the bound
   screenshot deletion.
   That merge is done: `integration/tower-latest` holds `feat/android-sync`, `feat/ios-b81-sync` and this
   branch together (see "Migration order" below), so deploy Tower from it and the live pages are kept.
2. Run the checks in "Before applying", including the Storage owner check on a real upload.
3. **Ship blocker: rehearse on staging.** Apply 0027 and the rollback on a Supabase staging project with
   the same Auth and Storage versions, and run the flows listed at the end of "Before applying". The local
   tests use stand-ins for Supabase Auth and Storage; only staging shows how the hosted services behave. Do
   not apply to production until every rehearsal step passes.
4. **Set the digest URL on production** (0027 has no default, so a staging project can never post its
   secret to production's function). In production's SQL editor, before applying:
   `insert into kova_private.settings (key, value) values ('digest_url', 'https://fbumdslhguoytlhlrkyr.supabase.co/functions/v1/tower-digest') on conflict (key) do update set value = excluded.value;`
   Without it 0027 applies but unschedules any existing `tower-digest` job (whatever it runs: an inherited
   command may carry production's URL and the secret), warns, and Recent sends shows why.
5. Apply 0027 in the SQL editor as `postgres`. Read its WARNINGs: a digest secret that was not moved, or
   that differs from Vault's, keeps the old digest job only if it posts to `digest_url`; otherwise the job is
   unscheduled until resolved (see "11. Digest cron").
6. Deploy the `tower-push`, `tower-digest` and `tower-tiles` Edge Functions from this branch (`tower-tiles`
   needs 0027's `tiles_check_allowed`; deployed before it, Map data's tile status answers 500).
7. **Choose the IP header** the same day (owner step 3): until then, signed-out apps share their global
   ceilings with every other signed-out caller, so one script can use them up for all signed-out users.
   Signed-in users have their own ceilings and are not affected.
8. Do the remaining owner steps in "After applying".
9. **The iOS `supabase/schema.sql` only after 0027.** On a Tower database, apply the iOS schema (Build 85
   or later) only once 0027 is in place, never before it. On a pre-0027 Tower database the iOS file's own
   checks refuse 0008's traffic view (no security barrier, browser grants on the base table) and the whole
   file rolls back. After a 0027 rollback the database is back in that state, so the iOS schema cannot be
   re-applied either: re-apply 0027 first, then the iOS schema. `run.sh` tests exactly this order (a clean
   pre-0027 database, then 0027, then the full iOS schema, then the whole suite and the rollback) and checks
   that the iOS schema is refused after the rollback.
10. **0028 (usage heatmap) after 0027**, once 0027 is verified. It stores the hour, the platform and the
    install id, nothing else. That install id is the one `app_clients` keeps next to a signed-in install's
    account id, so the hours are linkable to an account through it (admins only, for 90 days). It records only
    the check-ins that `report_client` already admits. It logs through a trigger on `app_clients` rather than
    redefining 0027's `report_client`, so re-running 0027 keeps it working; 0027's reviewed grants list
    `admin_usage_heatmap`, so a re-run keeps its grant too. Update the privacy policy (kova-privacy) when it
    goes live. Until 0028 is applied, Users shows a note instead of the chart.
    Phase 2 adds the phone's UTC offset (minutes, no time zone name or location) to each hour row and
    `report_client_hour`, which the apps call at launch and on each foreground, at most once an hour; apps fall
    back to `report_client` until 0028 is applied. Re-running 0028 over a Phase 1 database upgrades it.
    To undo both, roll back 0028 before 0027. On a database where an earlier 0027 was applied (production, if
    0027 went in before kova-admin#5 and #6 merged), re-run the current 0027 after 0028: its reviewed grant list
    names `admin_usage_heatmap` and `report_client_hour`, and `supabase/staging/checks.sql` reports them as
    waiting for review until it does.
11. **0029 (drop leftovers) after 0028** and after the 0027 re-run. It drops two functions production still
    had, `admin_clear_error_group(text, text, timestamptz)` and `tmp_import_tree_peaks(text, jsonb)`; it is a
    no-op where neither exists. Then re-run `supabase/staging/checks.sql`: "nothing in the API schemas is
    waiting for review" must no longer list either. If one is still listed, its signature differed from the
    one 0029 drops (`drop function if exists` matches exact argument types), so drop it by the listed
    signature. On production that row still lists kova-web's service-role-only Google proxy helpers
    (`google_budget_fits`, `google_release_daily`, `google_reserve_daily`, `google_take_ip`) until they are
    added to 0027's reviewed service-role list.

Release the iOS build with text-only fallback before applying 0027. Older iOS builds can drop the whole
feedback report after eight retries when Storage refuses the screenshot. Updated iOS also sends proof
of ownership for signed-out attachments. Older clients with a successful signed-out upload can still
submit feedback text. Android and web do not upload screenshots.

## Migration order (consolidated)

All migrations now live on one branch. Before the consolidation, `main` stopped at 0020, 0021–0026 lived
on `feat/android-sync` and `feat/ios-b81-sync`, and the tests read them from those branches by name. Both
feature branches wrote a migration numbered 0026, and production has run both:

| File | Applied in production | What it adds |
| --- | --- | --- |
| `0021_b73_trees.sql` … `0025_toll_traffic_cameras.sql` | yes | registry, error filters, clear window, Android build 2, `toll_traffic_cameras` |
| `0026_cameras_google_b83.sql` | yes | `camera_sources` switches, `camera_sources_register`, `cameras_in_box` filter, `admin_cameras`, `google` spend guard, iOS build 83 |
| `0026b_ios_b79_tiles.sql` (was `0026_ios_b79_tiles.sql`) | yes | `admin_tile_data`, iOS 79 / web 1.0.9 / Android 3 registry |
| `0027_security_hardening.sql` | yes (2026-12-10; re-run after 0028, done the same day) | this page |
| `0028_usage_hours.sql` | yes (2026-12-10) | Tower's "When people use the apps" heatmap: `kova_private.app_client_hours` (UTC hour, platform, install id; 90 days, pruned daily by pg_cron job `tower-usage-hours-prune`), a check-in trigger on `app_clients`, admin-only `admin_usage_heatmap(days, platform)`. Rollback: `supabase/rollback/0028_usage_hours_rollback.sql` |
| `0029_drop_leftovers.sql` | yes (2026-12-10) | Drops two leftovers production still had after 0027: 0022's clear-by-time `admin_clear_error_group(text, text, timestamptz)` (0023 replaced and drops it; Tower calls the `bigint[]` version) and the hand-made tree import loader `tmp_import_tree_peaks(text, jsonb)`. No rollback: nothing calls them. |

The order is 0026, then 0026b, then 0027 (file names in C-locale order). The two 0026 files define no
function in common, and their registry updates only ever raise a build, so production's result is the same
whichever ran first. 0027 runs after both and is the final word: it redefines `cameras_in_box` (keeping
the `camera_sources` filter) and `report_client`, and grants `admin_cameras` and `admin_tile_data` by exact
signature. Rerunning 0021–0026b on production is not needed.

`0026b` is not a Supabase CLI version name (the CLI wants digits only). Migrations here are applied by hand
in the SQL editor, as before; if the CLI is ever adopted, renumber at that point.

The feature branch's digest run history (`kova_private.digest_runs`, the 10-minute settle job and
`admin_digest_runs`, from its `supabase/digest-cron.sql`) is folded into 0027 (its digest section), so "Recent
sends" keeps working with 0027's Vault-based job. `supabase/digest-cron.sql` now only re-schedules the
two jobs.

## Before applying: what to dump from live

The migration was tested against a reconstruction of the schema: the iOS `schema.sql`, the moderation
section from iOS `a3be702d`, waypoint-combined `admin.sql`, kova-web `client_errors.sql`, the iOS camera
import and Tower 0003–0026b. Live may have drifted from that. Save
these from the SQL editor first (results only, no secrets), so drift can be spotted and the rollback
compared:

```sql
-- Functions, with their execute grants and settings
select n.nspname, p.oid::regprocedure, p.prosecdef, p.proconfig, p.proacl
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname in ('public', 'kova_private') order by 1, 2;
-- Full definitions of the functions 0027 replaces
select pg_get_functiondef(p.oid) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and p.proname in ('report_client', 'report_coverage', 'speed_limits_in_box', 'cameras_in_box',
   'delete_my_account', 'is_admin', 'is_blocked_reporter', 'traffic_reports_insert', 'remove_heavily_flagged_report', 'admin_moderation');
-- Policies, table grants, column grants
select * from pg_policies where schemaname in ('public', 'storage', 'kova_private') order by 1, 2, 3;
select grantee, table_schema, table_name, privilege_type from information_schema.role_table_grants
 where grantee in ('anon', 'authenticated', 'public') and table_schema in ('public', 'kova_private') order by 2, 3, 1, 4;
select grantee, table_name, column_name, privilege_type from information_schema.column_privileges
 where grantee in ('anon', 'authenticated') and table_schema = 'public' order by 2, 3, 1;
-- View options, Realtime, buckets, cron (job names and schedules only; the command still holds the old secret)
select relname, reloptions from pg_class where oid = 'public.traffic_reports'::regclass;
select * from pg_publication_tables where pubname = 'supabase_realtime';
select id, public, file_size_limit, allowed_mime_types from storage.buckets;
select jobid, jobname, schedule from cron.job;
-- Tables that came from other repos, to confirm their shape
select table_name, column_name, data_type from information_schema.columns
 where table_schema in ('public', 'kova_private')
   and table_name in ('traffic_reports', 'traffic_report_flags', 'blocked_reporters', 'client_errors', 'feedback', 'enforcement_cameras', 'push_subscriptions')
 order by 1, ordinal_position;
```

Pre-flight checks. Each should return no rows. If one does, read the note before applying:

```sql
-- Routines in public that 0027 will NOT grant to the API roles because they are not on its reviewed list
-- (kova_private.api_grants(), exact signatures). Any row here that Tower or an app calls must be reviewed and
-- added to that list first; the migration also prints a WARNING for each one it leaves ungranted.
select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and p.prokind = 'f' and p.prorettype <> 'trigger'::regtype
   and (p.proname like 'admin\_%' or has_function_privilege('authenticated', p.oid, 'execute'))
   and p.proname not in ('admin_log', 'admin_audit_trigger', 'admin_touch_updated_at', 'is_blocked_reporter', 'client_counted')
   and p.oid not in (select to_regprocedure(sig) from (values
    ('public.report_client(uuid,text,text,text,text,text,text[])'),
    ('public.report_coverage(uuid,text,text,jsonb)'),
    ('public.speed_limits_in_box(double precision,double precision,double precision,double precision,integer)'),
    ('public.cameras_in_box(double precision,double precision,double precision,double precision)'),
    ('public.disabled_regions(text)'),
    ('public.is_admin()'),
    ('public.delete_my_account()'),
    ('public.admin_mfa_status()'),
    ('public.admin_role()'),
    ('public.admin_can_write()'),
    ('public.admin_is_owner()'),
    ('public.admin_activity(timestamp with time zone,integer,text[])'),
    ('public.admin_approve_mfa_factor(uuid)'),
    ('public.admin_block_reporter(uuid,text)'),
    ('public.admin_cameras()'),
    ('public.admin_clear_error_group(text,text,bigint[])'),
    ('public.admin_client_errors(integer,text,text)'),
    ('public.admin_config_readers()'),
    ('public.admin_coverage(integer)'),
    ('public.admin_delete_feedback(uuid[])'),
    ('public.admin_delete_user(uuid)'),
    ('public.admin_digest(timestamp with time zone,boolean)'),
    ('public.admin_digest_runs()'),
    ('public.admin_feedback_contacts(uuid[])'),
    ('public.admin_grant(uuid,text)'),
    ('public.admin_list()'),
    ('public.admin_live_builds()'),
    ('public.admin_map_data()'),
    ('public.admin_messages()'),
    ('public.admin_mfa_factors()'),
    ('public.admin_moderation(integer,integer)'),
    ('public.admin_platform_users()'),
    ('public.admin_purge_reports(integer)'),
    ('public.admin_reject_mfa_factor(uuid)'),
    ('public.admin_request_ip_source()'),
    ('public.admin_resolve_flagged_report(uuid,text)'),
    ('public.admin_revoke(uuid)'),
    ('public.admin_search(text)'),
    ('public.admin_set_banned(uuid,timestamp with time zone)'),
    ('public.admin_set_digest(boolean)'),
    ('public.admin_set_ip_header(text)'),
    ('public.admin_set_require_mfa(boolean,uuid[])'),
    ('public.admin_set_role(uuid,text)'),
    ('public.admin_sign_out_user(uuid)'),
    ('public.admin_speed_authority()'),
    ('public.admin_speed_limit_counties(boolean)'),
    ('public.admin_stats()'),
    ('public.admin_system()'),
    ('public.admin_tile_data()'),
    ('public.admin_unblock_reporter(uuid)'),
    ('public.admin_user_by_email(text)'),
    ('public.admin_user_detail(uuid)'),
    ('public.admin_user_labels(uuid[])'),
    ('public.admin_user_overview()'),
    ('public.admin_user_reports(uuid,integer)'),
    ('public.admin_users_page(text,text,boolean,integer,integer)'),
    ('public.admin_versions()'),
    ('public.admin_whoami()')
   ) v(sig) where to_regprocedure(sig) is not null);
-- Functions the apps can call today that 0027 will stop granting. Any row here that an app or the web
-- edge function calls with the anon/user key must be added to section 9's grant list first.
select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and p.prorettype <> 'trigger'::regtype
   and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('authenticated', p.oid, 'execute'))
   and p.proname not like 'admin\_%'
   and p.proname not in ('report_client', 'report_coverage', 'speed_limits_in_box', 'cameras_in_box', 'disabled_regions', 'is_admin',
                         'delete_my_account', 'is_blocked_reporter', 'client_counted');
-- FOR ALL policies on feedback. 0027 drops every one (it would be OR'ed with the new insert policy and could let a
-- report bind someone else's screenshot) and names each in a WARNING. Anything such a policy allowed besides
-- inserts (reads, updates, deletes) goes with it: recreate that part as its own SELECT/UPDATE/DELETE policy
-- after applying if Tower or an app still needs it.
select policyname, roles, qual, with_check from pg_policies
 where schemaname = 'public' and tablename = 'feedback' and cmd = 'ALL';
-- Push devices 0027 will delete (not on a known push service, or the account is no longer an admin)
select id, user_id, split_part(endpoint, '/', 3) as host from public.push_subscriptions s
 where endpoint !~ '^https://(fcm\.googleapis\.com|([a-z0-9-]+\.)+push\.apple\.com|updates\.push\.services\.mozilla\.com|([a-z0-9-]+\.)+notify\.windows\.com)(:443)?/'
    or not exists (select 1 from public.admin_users a where a.user_id = s.user_id);
```

Check the Auth and Storage schema permissions before applying. The last query lists admins who still need to enrol:

```sql
-- The two-factor approval functions read and delete Supabase Auth's factors and sessions as postgres.
-- These privileges are required for the functions and the Storage trigger.
select has_table_privilege('postgres', 'auth.mfa_factors', 'select') as factors_read,
       has_table_privilege('postgres', 'auth.mfa_factors', 'delete') as factors_delete,
       has_table_privilege('postgres', 'auth.sessions', 'select') as sessions_read,
       has_table_privilege('postgres', 'auth.sessions', 'delete') as sessions_delete,
       has_table_privilege('postgres', 'auth.users', 'trigger') as auth_trigger,
       has_table_privilege('postgres', 'storage.objects', 'select') as storage_read,
       has_table_privilege('postgres', 'storage.objects', 'trigger') as storage_trigger;
-- A managed project may delegate Storage policy DDL through supautils.policy_grants.
select pg_get_userbyid(relowner) as storage_objects_owner,
       pg_has_role('postgres', relowner, 'USAGE') as postgres_has_owner_privileges
  from pg_class where oid = 'storage.objects'::regclass;
select table_schema, table_name, column_name
  from information_schema.columns
 where (table_schema, table_name, column_name) in (
    ('auth', 'sessions', 'factor_id'), ('auth', 'sessions', 'aal'),
    ('storage', 'objects', 'owner'), ('storage', 'objects', 'owner_id'), ('storage', 'objects', 'user_metadata')
 );
-- Which column Storage fills with the uploader. Upload one screenshot from a signed-in iOS build first.
-- 0027 reads owner_id (the current column), then owner, so either works; a signed-in row with both empty means Storage records
-- no uploader and signed-in screenshots would not attach (stop and investigate).
select name, owner, owner_id, user_metadata, created_at from storage.objects
 where bucket_id = 'feedback-screenshots' order by created_at desc limit 5;
-- Admins without a verified authenticator: each must enrol before two-factor can be required.
select a.user_id, a.role from public.admin_users a
 where not exists (select 1 from auth.mfa_factors f where f.user_id = a.user_id and f.status = 'verified');
```

**Staging rehearsal (ship blocker).** On a Supabase staging project with the same Auth and Storage
versions as production. Two scripts automate most of it: `supabase/staging/smoke.sh` (HTTP: Data API denial
of `kova_policy`, IP-header provenance, the screenshot quota through Storage, `tower-push` refusals and its
throttle, `tower-digest`'s JWT setting and secret, framing headers on every Tower origin) and
`supabase/staging/checks.sql` (read-only SQL editor assertions: each smoke upload matched to its uploader
and quota row, the trigger, the IP header, effective EXECUTE for `anon`/`authenticated` equal to
`api_grants()` in both directions, nothing unreviewed, `kova_policy` not exposed, confirmed approvals, the
staging marker). Read both before running them.

`smoke.sh` refuses to run (exit 2, before any request) unless: `STAGING_PROJECT_REF` is set and is not the
production ref; `SUPABASE_URL` is exactly `https://$STAGING_PROJECT_REF.supabase.co`; `ANON_KEY` is not the
production key in `config.js` (and, if a JWT, carries the staging `ref`); and every user token was issued by
`https://$STAGING_PROJECT_REF.supabase.co/auth/v1`. Every request is HTTPS-only and never follows a redirect.
Its first request reads the **staging marker** and it stops unless the project answers
`kova_environment = "staging"`. Set the marker once, **in the staging project's SQL editor only** (never on
production):

```sql
insert into public.app_config (key, value, description)
values ('kova_environment', '"staging"', 'Staging marker for supabase/staging/smoke.sh. Never set on production.')
on conflict (key) do update set value = excluded.value;
```

`tests/smoke-guard.test.mjs` (part of `npm test`) runs the script with a recording stub `curl` to prove the
refusals happen before any request.

1. Point the digest at the **staging** function first, in the staging project's SQL editor:
   `insert into kova_private.settings (key, value) values ('digest_url', 'https://<staging ref>.supabase.co/functions/v1/tower-digest') on conflict (key) do update set value = excluded.value;`
   Never copy production's URL here: 0027 has no default and posts only to this setting. `checks.sql`
   fails unless it is exactly this project's tower-digest function (`staging_ref`, step 7), not production's.
   0027 unschedules an inherited `tower-digest` job that posts anywhere else (see "11. Digest cron").
   Apply 0027. Confirm the migration role could replace the Storage policies and create the object trigger
   (`select tgname from pg_trigger where tgrelid = 'storage.objects'::regclass;` lists `kova_screenshot_upload`).
2. Upload a screenshot signed in (iOS) and file the feedback: the row keeps `screenshot_path`. Run the owner
   query above: `owner` or `owner_id` holds the account id.
3. Upload signed out with the proof and file the feedback: the row keeps `screenshot_path`. Repeat with a
   wrong `X-Kova-Screenshot-Proof`: the text is kept, the attachment dropped.
4. Hit a quota (11 uploads in an hour from one account): Storage refuses and the app files text only.
5. Confirm the Storage commit receives the trusted IP header before counting on the per-IP screenshot limit.
6. In Tower: approve factors, require two-factor (confirming approvals by name), sign in with a code.
7. Set the staging marker (above). Run `supabase/staging/smoke.sh` with the variables listed at its top,
   using a `USER_JWT` account that uploaded nothing in the past hour and an owner who sent no test push in the
   past hour (wait an hour between runs, or use fresh accounts). It requires exactly 10 stored uploads and
   then Storage's refusal carrying `Screenshot upload limit reached` (any other refusal fails and prints its
   body), five test pushes then a 429. It prints three lines starting `for checks.sql:`; paste them over the
   `smoke_uploader`, `smoke_objects` and `staging_ref` placeholder lines at the top of
   `supabase/staging/checks.sql`, then run it. Its digest check requires `digest_url` to be exactly
   `https://<staging_ref>.supabase.co/functions/v1/tower-digest` for this project's ref (not production's). It checks ten distinct names, those exact objects (stored, uploader, quota row), and that the account's
   quota rows in the last hour are exactly those object ids, both ways. Every check must pass.
8. Run the rollback, check the apps and Tower still work, then apply 0027 again.

If the rehearsal project ran an earlier revision of 0027, apply this revision over it: it re-keys
`kova_private.admin_mfa_approvals` to `admin_users`, drops the old `drop_mfa_approvals` trigger, and removes
approvals whose admin is gone.

## What changed

### 1. Traffic reports

- The base table is `kova_private.traffic_reports`. `anon` and `authenticated` have no privileges on it and
  no `usage` on `kova_private`.
- `public.traffic_reports` is an owner-run view (`security_invoker = false`, `security_barrier = true`).
  It has the same six columns as before, so `select=*` decoders keep working. What each caller sees:
  - Signed out: nothing.
  - Admins: everything, with real reporter ids.
  - Everyone else: reports that are not hidden: their own, plus other people's under two hours old. On
    other people's reports, `user_id` is the all-zero UUID. A report hidden by flags disappears for its
    author too, and the author cannot delete it (and its flags) while it waits for an editor.
- Inserts go through a `SECURITY DEFINER` `INSTEAD OF INSERT` trigger:
  - The caller must be signed in.
  - `user_id` must be the caller or null.
  - Blocked reporters are refused.
  - lat/lon must be in range and `kind` 1–40 characters (the table's kind check still applies).
  - Limit: 10 an hour per account, 5,000 a day in total.
  - `id` and `created_at` are always `gen_random_uuid()` / `now()`; client values are ignored.
- Deletes go through an `INSTEAD OF DELETE` trigger. Only the reporter or an editor/owner can delete
  (`admin_can_write()`). Anything else deletes nothing, as RLS did. The reporter's rule (`hidden_at is null`)
  is part of the `DELETE`'s own predicate, so a report hidden by a flag that commits while the author's delete
  waits on the row is re-checked and kept (`0027_report_race_test.sh` runs that race).
- A hidden report that goes before an editor decides it (its author deletes their account, which cascades, or
  a service-role delete) leaves an anonymous record in `kova_private.held_reports`: kind, place, times and its
  flag count, never the reporter. It stays in the moderation queue until an editor closes it. Editors' own
  deletes are decisions and leave nothing. `admin_purge_reports` skips hidden reports.
- `created_at <= now() + 5 min` is checked on every row: reports filed before 0027 with a future time are
  first moved just outside the two-hour window (admins still see them), then the check is validated.
  The view also ignores anything dated more than five minutes ahead.
- New `NOT VALID` check: lat/lon/kind sanity.
- New columns `hidden_at` and `hidden_reason`.
- Private tables are removed from the `supabase_realtime` publication.

### 2. Flags

A `BEFORE INSERT` guard on `traffic_report_flags`:

- Flags are made as yourself.
- The account must be at least 24 hours old.
- You cannot flag your own report.
- Blocked accounts cannot flag.
- The report must exist (23503).
- Flags on expired or hidden reports, and repeats, are skipped silently.
- Limit: 10 an hour per account, 2,000 a day in total.

Flags on one report take turns: the guard locks the report row (`for no key update`) until the flag
commits, so the third flag's trigger always counts the two before it (`0027_flag_race_test.sh`). A single
statement flagging several reports can deadlock (40P01) with another taking the same rows in a different
order; the apps flag one report per request, and a retry succeeds.

Three distinct flags **hide** a report (`hidden_at`, `hidden_reason = 'flags'`). Nothing is deleted
automatically any more (`remove_heavily_flagged_report` is dropped). An editor decides in Tower with
`admin_resolve_flagged_report(report, 'remove' | 'restore')`, which is audited as `report_flags_confirmed`
or `report_restored`. Restoring clears that report's flags. A held record can only be closed (`remove`).

`admin_moderation(pending_offset, page_size)` returns the queue as `pending`: every hidden report (with
whatever flags are left, even none once every flagger has deleted their account) and every held record,
oldest first, paged (≤ 200 a page). `hidden_count` counts both. `flagged` lists the 100 most recently
flagged reports that are still live. Before, the queue was the 100 most recently flagged reports, so a
burst of new flags could push older hidden reports out of view.

### 3. Rate limiter

- Tables and functions: `kova_private.rate_hits`, `kova_private.take(key, limit, window)` and
  `kova_private.enforce(scope, limit, window, daily_global, silent)`.
- Key:
  - Signed in: the account (`u:<uid>`).
  - Signed out: a salted SHA-256 of the client IP. The IP comes from exactly one header, named by
    `kova_private.settings.ip_header`: `none` (the default until the owner has checked a header from
    outside), `cf-connecting-ip` (set by Cloudflare in front of the API) or `x-real-ip`. Owners choose it
    in Tower (System → Security, `admin_set_ip_header`). `x-forwarded-for` is never used: its first hop is written by the caller.
    The salt is `kova_private.settings.rate_salt`, generated on first apply.
  - Signed out with the header absent: only the global ceiling applies, so signed-out apps never share one bucket.
- Global ceilings are kept per caller class (`<scope>:global:<class>`, each with the daily figure below):
  `anon` (signed out), `new` (accounts in their first 24 hours), `auth` (older accounts) and `service`
  (the service role, never counted with app traffic). A signed-out script, or a batch of fresh sign-ups,
  can use up its own class's ceiling but never what established accounts get. Per-install check-in counters
  are kept per class too (`<scope>:install:<class>:<id>`), so signed-out calls naming an install cannot use
  up its signed-in allowance.
- Screenshot quotas record completed uploads in `kova_private.screenshot_uploads`. The Storage object
  trigger serializes admissions, and the quota record commits with the object. Deleting an object
  keeps its quota charge for 24 hours. Limits roll continuously: 10/hour per account or trusted
  address where Storage supplies it, one allowance across pools (an account turning a day old mid-hour gets
  no second one). Three separate pools that never use up each other: established
  accounts 60/hour and 300/24h in total; accounts under 24 hours old (by `auth.users.created_at`) 20/hour
  and 60/24h; signed-out uploads 30/hour and 150/24h. Each quota row records its pool. The uploader is read from `storage.objects.owner_id`
  (Supabase's current ownership column), or the deprecated `owner` when only that is filled. Storage may begin receiving the file before the final admission check.
- The iOS schema's stand-alone upload limit (trigger `kova_limit_screenshot_uploads`, installed when the iOS
  schema went first) is removed when 0027 installs `kova_screenshot_upload`, as the iOS schema itself does when
  Tower's gate is present: 0027 drops its iOS function `kova_private.limit_feedback_screenshot_uploads()` with
  the trigger (no ownership of `storage.objects` needed) when nothing else uses it. Uploads are counted once, and
  the iOS limit does not come back into force after the rollback.
- Over the limit, the call is refused with SQLSTATE `PT429`, which PostgREST returns as HTTP 429. The
  silent variants instead drop the row or skip the call.

| Scope | Per caller | Global per day | Over the limit |
|---|---|---|---|
| reports | 10 / h (3 / h in the account's first 24 hours) | 5,000 | 429 |
| flags | 10 / h | 2,000 | 429 |
| feedback | 10 / h | 1,000 | 429 |
| screenshot uploads | 10 per rolling hour per account or available trusted IP | established accounts: 60 per rolling hour and 300 per rolling 24h; accounts under a day old: 20 and 60; signed out: 30 and 150 (three separate pools) | Storage refusal |
| client_errors | 30 / h | 20,000 | row dropped, 201 |
| report_client | 60 / h per caller, then 30 / h per install and caller class | 500,000 | ignored |
| report_coverage | 60 / h per caller, then 30 / h per install and caller class | 200,000 calls and 5,000,000 submitted cells | ignored |

Global figures apply to signed-in and signed-out callers separately. Windows for `rate_hits` are fixed to UTC
hours and days. Screenshot upload records use rolling windows.

### 4. client_errors

The insert policy enforces:

- `message` 1–2,000 characters, `stack` ≤ 8,000, `url` ≤ 2,000, `user_agent` ≤ 500;
- `app in ('web','ios','android')`;
- `user_id` null or the caller.

`created_at` is server-set. `anon` and `authenticated` may insert only `(app, message, stack, url,
user_agent, user_id)`.

### 5. Feedback and screenshots

- `feedback` insert:
  - Columns: `(id, created_at, user_id, kind, message, contact, diagnostics, screenshot_path)`.
  - A guard sets `status = 'new'`, `admin_note = null` and `created_at <= now()`, and checks that `user_id`
    is the caller or null.
  - The guard also refuses (22023) a message outside 1–4,000 characters, a contact over 254 characters,
    diagnostics over 4 KB and a kind over 40 characters, in case a live table lacks those checks.
  - Limit: 10 an hour per account or IP.
  - Policy: 0027 drops every inherited policy on `feedback` that governs inserts, insert-only and `FOR ALL`
    alike (permissive policies are OR'ed, so one left behind would bypass the ownership check below). A
    database that already has the iOS schema (a stand-alone iOS project, or a Tower database where it was
    applied out of order) has one calling `kova_policy.feedback_screenshot_uploaded_by_caller`, which section 9
    would revoke, refusing every signed-in report with a screenshot. 0027 drops that policy and the iOS helpers
    with it (`feedback_screenshot_uploaded_by_caller` and `feedback_screenshot_proven_anonymous`, once no other
    policy uses them, so section 9 does not name them for review on every apply), and installs its own "Anyone
    can send feedback": filed as the caller or anonymously. A signed-in report names only a screenshot that
    account owns (`kova_policy.feedback_screenshot_owned_by_caller(name, id)`: Storage records it as the
    uploader, or nothing is stored and the name is the report's own `<id>.jpg`). A report with no account names
    only its own `<id>.jpg`, stored with no uploader and the digest of the one-use proof in the insert's
    `x-kova-screenshot-proof` header (`kova_policy.feedback_screenshot_anonymous_proof(name, id)`, the bind
    trigger's rule). The bind trigger below runs first and drops any other binding, so a report never loses its
    text over a screenshot; the policy is the backstop for both kinds of report if that trigger is ever missing
    or disabled.
  - Each dropped `FOR ALL` policy is named in a WARNING (`Dropped FOR ALL policy "<name>" on public.feedback`):
    whatever it allowed beyond inserts (reads, updates, deletes) goes with it. See "Before applying".
- `feedback.contact` cannot be selected directly. Tower reads it through `admin_feedback_contacts(ids)`:
  full for editors and owners, masked for viewers.
- Tower can update only `status` and `admin_note` on a feedback row (column grant).
- Feedback is deleted only through `admin_delete_feedback` (editors), which tombstones the screenshot. The
  REST delete (0005's "Admins delete" policy and the `DELETE` grant) is gone, so a delete cannot skip the
  tombstone.
- Trigger `feedback_screenshot_bind` requires a stored object with the matching name. Signed-in
  feedback can attach only an object its account uploaded (`owner_id`, or the deprecated `owner` when
  only that is filled). An object with either set is never treated as a signed-out upload. A signed-out sender supplies the raw
  one-use proof on feedback creation, and the database checks it against the object's stored hash.
  Missing, unowned and unverified objects are dropped from the attachment field while the text stays.
  Older feedback rows with legacy names remain triageable.
- Tower can read only attachments already linked to feedback, plus tombstoned objects during cleanup.
- Tombstones (`kova_private.screenshot_tombstones`): `admin_delete_feedback` and the orphan listing record the
  names they let go. A tombstoned name cannot be uploaded again, and binding one sets `screenshot_path` to
  null (the feedback is kept). Binding and tombstoning take the same per-name advisory lock, so a late retry
  and a deletion cannot interleave.
- Lock order: the account row, then the screenshot. Every deletion path (`delete_my_account`,
  `admin_delete_user`, the `auth.users` delete trigger, iOS `delete_account_queuing_revocation`) locks the
  account and then tombstones its screenshots. The bind trigger therefore takes a key-share lock on the
  report's account before the screenshot lock, so a report filed during a deletion waits for it (then loses
  its screenshot to the tombstone and fails on the foreign key) instead of deadlocking (40P01) against it.
- Bucket `feedback-screenshots`: private, 5 MB, `image/jpeg` only.
- The Storage policy helpers live in `kova_policy`, a schema the Data API does not expose, so they cannot be
  called as RPCs. `anon` and `authenticated` have usage on it (the policies run as the caller):
  `feedback_screenshot_slot_open` for both, `feedback_screenshot_referenced` and
  `feedback_screenshot_deletable` for `authenticated` only. Earlier revisions' `public` copies are dropped.
- Upload policy: the object name must match `^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.jpg$`.
  The slot is open while:
  - no feedback row has that id (the apps upload first), or
  - the row points at that same name and is under a day old (a retry; the existing object then fails
    with a 409 duplicate, as before).
- Delete policy: editors only, only for a tombstoned object that no feedback row points at
  (`kova_policy.feedback_screenshot_deletable`). A fresh upload whose feedback is still on its way cannot be deleted. Tower calls
  `admin_delete_feedback(ids)`, which returns the screenshot names, and then removes them from Storage.
- Orphans (unreferenced, older than a day) are claimed (tombstoned) and listed by
  `storage_orphan_screenshots()` (service role).
  `tower-digest` removes them daily through the Storage API.

### 6. Push

- `push_subscriptions.user_id` references `admin_users` `ON DELETE CASCADE`. Devices of former admins are
  deleted first.
- `endpoint` must be `https://` on `fcm.googleapis.com`, `*.push.apple.com`,
  `updates.push.services.mozilla.com` or `*.notify.windows.com` (optional `:443`). Other rows are deleted
  first. `tower-push` enforces the same list before sending.
- At most one push per event type per minute. The device sees a generic Tower reminder. Event
  details stay behind Tower sign-in.
- The shared secret is read from Vault (`tower_push_secret`), falling back to `kova_private.settings.push_secret`.
- `tower-push` and `tower-digest` compare secrets in constant time.
- At dispatch, `tower-push` re-reads the endpoint, keys, subscription topic and admin eligibility.
  TTL 0 asks the provider to drop alerts for offline devices. Test pushes re-check the caller's
  current Tower access, including MFA, and are limited to 5 an hour per admin
  (`push_test_allowed(who)`, service role only; over the limit the function returns 429). Dead-subscription cleanup matches the endpoint and keys so
  a newer subscription is kept.
- `tower-tiles` (Map data's tile status) is for Tower admins only: before, any signed-in app user could
  call it and make it fetch from tiles.kovamaps.com. It now answers 401 without a valid token, 403 unless
  `admin_tiles_ok()` (asked with the caller's token) is true, and 429 after 60 checks in any rolling hour
  per admin (`tiles_check_allowed(who)`, service role only; each check is kept with its own time in
  `kova_private.tile_checks` for an hour, so no burst of 120 fits around a clock-hour boundary).
  `admin_tiles_ok()` is `is_admin()` plus the same test `mfa_ok()` makes when two-factor is required, whatever
  the two-factor switch says (while two-factor is optional, `is_admin()` alone accepts a first-factor
  session): an aal2 token, every verified factor on the account approved by an owner
  (`mfa_factors_approved`), and the live session aal2 through an approved factor
  (`session_factor_approved`). A factor the account verified but no owner approved does not open it. The
  earlier helper `session_aal2()`, which accepted any verified factor, is dropped.

### 7. Roles

- `admin_log` is internal: no client grant, and it refuses signed-in non-admins.
- `admin_sign_out_user` is owner-only.
- Admin checks (`is_admin`, `admin_role`, `admin_can_write`, `admin_is_owner`) also require the token's
  `session_id` to be a live row in `auth.sessions`. Signing someone out ends their admin access at once,
  not when the access token expires (up to an hour).
- `admin_set_banned` and `admin_block_reporter` against another admin are owner-only.
- `admin_users.role` defaults to `viewer`, and `admin_grant`'s default role is `viewer`.
- Kova always keeps an owner: statement triggers on `admin_users` refuse any update or delete (including the
  cascade when an `auth.users` row goes) that would leave no owner. They take one advisory lock, so two
  owners leaving at the same moment cannot both succeed (`0027_owner_race_test.sh` runs that race).
- `delete_my_account()` needs a live session (the token's `session_id` still in `auth.sessions`), for every
  account: a token from a session that was signed out cannot delete the account before it expires. By a
  listed admin it also needs the two-factor rule (section 8). Where the iOS delete-account function is
  installed (`delete_account_queuing_revocation`), a Sign in with Apple account is refused here and must use
  that function, as in the iOS schema (it revokes Kova's Apple grant in the same transaction).
- Deleted feedback is audited without its text. 0004's audit trigger logged the first 140 characters of
  every message an admin deleted, so an editor's bulk delete (`admin_delete_feedback`, which runs with the
  editor's claims) left copies of users' text that a later account deletion could not find. 0027 redefines
  `admin_audit_trigger()` to log a deleted feedback row's kind and whether it had a screenshot only, and
  removes the `preview` from `feedback_deleted` rows already in the log. The rollback keeps this.
- Deleting an account deletes its feedback, on every path: `delete_my_account`, `admin_delete_user` and the
  iOS function all call `kova_private.forget_account_feedback(target)`. It deletes the feedback rows (text,
  contact, diagnostics) with the request's claims cleared, so the audit trigger keeps no message preview,
  then tombstones and queues in `public.pending_screenshot_deletions` (service role only) the account's own
  screenshots, for the delete-account function to remove through the Storage API: every object Storage
  records the account as uploading (including one whose feedback row never arrived), and a name its own
  feedback is bound to (`<that row's id>.jpg`) unless Storage records another uploader. A path its feedback
  names that another account uploaded is left alone. Before 0027 Tower's `admin_delete_user` deleted only
  the `auth.users` row, so the feedback stayed with `user_id` set to null. The table and function match the
  iOS repo's `supabase/schema.sql` byte for byte; 0027 creates the table only when missing and always
  installs the function, so it ends the same whichever applies last. One with a return type other than
  `void` stops the migration with an error asking to compare and drop it.
- A deletion that skips every RPC (Supabase Auth's admin API, the dashboard's Delete user, a service-role
  script) sweeps the feedback too: a `before delete` trigger on `auth.users` (`kova_forget_feedback`, running
  `kova_private.forget_deleted_account_feedback()` as the owner) calls `forget_account_feedback` for the row.
  On the RPC paths it finds nothing left. The rollback keeps it.
- Both 0027 deletion paths lock the account row (`select … from auth.users … for update`) before reading its
  identities or sweeping its feedback. Linking Sign in with Apple waits on the same lock, so the Apple check
  sees an identity linked while the deletion waited (`0027_apple_delete_race_test.sh`). A feedback insert for that account (its foreign-key check takes a key-share lock on the row)
  waits for the deletion and then fails, so nothing filed between the sweep and the account delete survives
  with `user_id` nulled (`0027_feedback_delete_race_test.sh`). The iOS `delete_account_queuing_revocation`
  should take the same lock; that function lives in the iOS repo.
- Where the iOS delete-account function is installed, Tower's `admin_delete_user` refuses Sign in with Apple
  accounts (42501, "delete it from the app"). Revoking Kova's Apple grant needs the refresh token that only
  the app's sign-in supplies (`pending_apple_revocations.refresh_token` is not null), so Tower cannot queue a
  revocation; the person deletes the account in the app (Settings → Delete account). Without that function
  installed there is no revocation path to bypass and Tower deletes as before.
- The digest e-mails aggregate counts to each opted-in admin separately. The job resolves the
  recipient's current confirmed email and checks their eligibility immediately before dispatch.
  Feedback text, contact details and individual sign-ups remain in Tower.
- `admin_speed_limit_counties(true)` (forced recompute) needs editor; reading the cache stays open to all admins.
- `admin_purge_reports` needs editor.
- Viewers:
  - cannot read Moderation: `admin_moderation` needs editor (it returns reporter ids and the locations of
    hidden reports). Tower hides the Moderation nav item and route from viewers. The rollback keeps this;
  - can no longer read `sync_snapshots` (the "Admins read" policy now uses `admin_can_write()`);
  - get masked e-mail (`a•••@example.com`) and no phone number in `admin_user_overview`,
    `admin_users_page`, `admin_user_detail` (which also returns `pii: false`), `admin_search`,
    `admin_activity` (whose audit details drop `email`), `admin_user_labels`, `admin_list`,
    `admin_messages` and `admin_digest`;
  - cannot search users by e-mail.
- `admin_delete_user` logs a masked e-mail and the number of feedback rows deleted with the account. Existing
  audit rows have their e-mail masked too.

### 8. MFA

`kova_private.settings.require_admin_mfa` defaults to `'false'`. When it is `'true'`, `is_admin`,
`admin_role`, `admin_can_write` and `admin_is_owner` are only true for `aal2` sessions on accounts whose
verified authenticators an owner has all approved (`kova_private.admin_mfa_approvals`, at least one).

Why approvals: Supabase lets a first-factor (`aal1`) session enrol a TOTP factor. Without approval, someone
who has an admin's password or e-mail could enrol their own authenticator and reach `aal2` with it.

- `admin_mfa_status()` tells Tower whether the caller is listed, their role, whether MFA is required, the
  session's `aal`, whether the account's authenticators are `approved`, and how many are `unapproved`.
- `admin_set_require_mfa(enabled, confirmed_factors uuid[] default null)` is owner-only. Turning it on
  requires a live `aal2` session associated with an approved factor. Each admin must have at least one
  verified factor, and owners must explicitly approve all verified factors before enabling the switch.
- Approvals made while two-factor is optional are **unconfirmed** (`confirmed_at` null): then a password
  alone can enrol a factor and approve it from the `aal2` session that factor made. Turning the switch on
  refuses until every unconfirmed approval is listed in `confirmed_factors`. Tower shows each one (admin,
  authenticator name, date, approver) in the confirmation and sends exactly those ids; an approval made
  after Tower loaded the list refuses the switch; a null in the list is refused (22023). Tower's dialog
  shows when each was approved and when the approver last signed in. Approvals made while two-factor is
  required are confirmed at once. Approvals of factors that no longer exist are dropped when the switch
  turns on.
- While two-factor is required, only confirmed approvals count at sign-in (`kova_private.approval_counts`,
  used by `mfa_factors_approved`, `session_factor_approved` and `admin_mfa_status`'s `unapproved` and
  `approved_factors`). 0027 **never switches two-factor off**. On apply it first drops stale approval rows
  (whose factor is gone or no longer verified), then looks only at active verified factors:
  - owners count only as sign-in counts them (`admin_ok()`): a disabled (banned) owner never counts, now
    or after. Whenever two-factor is required, at least one owner must keep access afterwards (every verified
    authenticator on the account confirmed-approved). If none would, whether because approvals are
    unconfirmed or because an earlier revision left no approvals at all, the migration **stops with an error
    and changes nothing** (see "Applying over unconfirmed approvals" below);
  - otherwise it applies, keeps two-factor required, and names (WARNING) any admin who now waits for an
    owner to approve their authenticator again. On the Admins page an owner presses **Approve again** on
    each unconfirmed approval, which confirms it. `supabase/staging/checks.sql` fails while any remain.
- Before the code is entered, `admin_mfa_status().approved_factors` lists the caller's own approved factor
  ids. Tower challenges one of those (not a new phone still waiting), shows a picker when the account has
  two or more authenticators, and on the waiting screen offers "Use my other authenticator".
- Afterwards, any new authenticator (a new admin granted while MFA is required, a new phone) waits for an
  owner: `admin_approve_mfa_factor(factor)`. Tower shows "Waiting for an owner" until then. An owner whose
  own new phone is waiting is out of Tower meanwhile, but can still approve it from a session made with an
  approved factor (`kova_private.owner_for_mfa()` checks the owner role, live session and ban directly), so a
  sole owner adding a phone is not locked out. `admin_mfa_status()` then returns `can_approve: true` and
  Tower's waiting screen offers the approval itself. While two-factor is required, an owner can approve their
  own factor only from a session made with an already approved one: an owner granted later with no approved
  factor waits for another owner, like any new admin.
- `admin_reject_mfa_factor(factor)` (owner) removes another admin's authenticator and signs them out
  everywhere: for one nobody recognises, or a lost phone. The admin then enrols a new one, which an owner
  approves. `admin_mfa_factors()` lists every admin's verified authenticators (name, date, approved, approver,
  confirmed) to admins, and to an owner held out by their own waiting phone only from an `aal2` session
  through an approved factor (a password alone lists nothing). Tower's Admins page shows the approver and
  marks unconfirmed approvals.
- Approvals go when admin access goes: they reference `admin_users` with `on delete cascade`, so an
  approval racing a revocation either fails or is removed with the admin row, never kept for a re-grant.
- Break-glass for a sole owner who lost their phone: in the SQL editor,
  `update kova_private.settings set value = 'false' where key = 'require_admin_mfa';`, then sign in, set up
  a new authenticator and approve it. Remove the lost factor before requiring two-factor again.

#### Applying over unconfirmed approvals (break-glass)

Only relevant where an earlier revision of 0027 ran and two-factor is required. If applying stops with
`Migration 0027 stopped, nothing was changed: … would lock all owners out of Tower`, an owner whose account
is not disabled chooses one of these in the SQL editor, then applies 0027 again.

**A. Confirm your own authenticators** (keeps two-factor required throughout):

1. Add the `confirmed_at` column if your earlier revision predates it (the stopped migration rolled its own
   copy back; harmless if it exists). If `kova_private.admin_mfa_approvals` does not exist at all, use B.
   `alter table kova_private.admin_mfa_approvals add column if not exists confirmed_at timestamptz;`
2. List every verified authenticator on your account and its approval, if any:
   `select f.id, f.friendly_name, f.created_at, a.approved_at, a.confirmed_at from auth.mfa_factors f left join kova_private.admin_mfa_approvals a on a.factor_id = f.id where f.user_id = '<your user id>' and f.status = 'verified';`
   Remove any you do not recognise in Supabase Auth first: the check needs **every** verified
   authenticator on the account confirmed.
3. Approve and confirm each one you recognise:
   `insert into kova_private.admin_mfa_approvals (factor_id, user_id, approved_by, confirmed_at) values ('<factor id>', '<your user id>', '<your user id>', now()) on conflict (factor_id) do update set confirmed_at = now();`
4. Apply 0027 again. It applies, two-factor stays required, and the WARNING names the other admins to
   approve again on the Admins page.

**B. Switch two-factor off yourself, then back on in Tower** (the only path when the earlier revision had no
approvals table):

1. `update kova_private.settings set value = 'false' where key = 'require_admin_mfa';`
2. Apply 0027 again (it applies; nothing switches the requirement back on by itself).
3. In Tower, approve each admin's authenticators on the Admins page, then require two-factor again in
   System → Security, confirming each approval by name.

`supabase/tests/run.sh` rehearses A (including a table from before `confirmed_at` and a disabled owner with a
confirmed approval, which does not count) and B (two-factor required with no approvals at all).

### 9. Grants

- Every function in `public`, `kova_private` and `kova_policy` (except extension members) is revoked from `PUBLIC`, `anon`
  and `authenticated`, and granted to `service_role`. Then only these are granted back:
  - **anon + authenticated:** `report_client`, `report_coverage`, `speed_limits_in_box`, `cameras_in_box`,
    `disabled_regions`, `is_admin` (the view's helper; answers only about the caller), and
    `kova_policy.feedback_screenshot_slot_open` (Storage upload policy) and
    `kova_policy.feedback_screenshot_owned_by_caller` and `kova_policy.feedback_screenshot_anonymous_proof`
    (the feedback insert policy).
  - **authenticated:** `delete_my_account`, `admin_mfa_status`, `kova_policy.feedback_screenshot_referenced`
    and `kova_policy.feedback_screenshot_deletable` (Storage read and delete policies), and the reviewed
    `admin_*` functions.
  - Grants are made by **exact signature** from `kova_private.api_grants()`, a reviewed list (each `admin_*`
    entry refuses callers without its role before doing anything). Nothing is granted by name or by what a
    function's source mentions: another overload of a listed name, or a function added live, stays
    ungranted and is reported with a WARNING; `select * from kova_private.unreviewed_routines();` lists
    them after applying. A signature missing from a database (a feature-branch function) is skipped.
  - No longer callable by clients: `admin_log`, `is_blocked_reporter`, `client_counted`,
    `storage_orphan_screenshots`, `push_test_allowed` and `tiles_check_allowed` (service role only), and
    trigger functions (triggers do not need EXECUTE).
  - Also reviewed, so they raise no WARNING in production: the iOS delete-account routines
    `authorize_account_deletion(uuid, uuid, text)` and
    `delete_account_queuing_revocation(uuid, uuid, text, text, text)` (service role only, called by the
    delete-account Edge Function), and the iOS standalone orphan-screenshot sweep
    `queue_orphan_screenshots(integer)` (service role only; queues nothing while Tower's tombstones exist).
    Other overloads of those names are still reported.
- Default privileges: new functions get no execute for `PUBLIC`/`anon`/`authenticated` (for `postgres`,
  and for `supabase_admin` when the migration may change it).
- `app_config`: `anon` may select only `(key, value)`. Tower (authenticated) keeps full rows.
- Public tables:
  - `TRUNCATE`, `REFERENCES` and `TRIGGER` are revoked from the API roles.
  - `INSERT`, `UPDATE` and `DELETE` are revoked wherever no policy could allow them (RLS already refused
    them).
  - `anon` loses everything on the private admin tables, and `authenticated` loses `admin_users`.

### 10. Boxes, sync, check-ins

- `speed_limits_in_box` and `cameras_in_box` refuse a box that is non-finite, out of range, reversed or
  over 0.6° a side (22023, HTTP 400). `search_path` is pinned to `''`, as it is on `delete_my_account`.
- `sync_snapshots`:
  - `NOT VALID` cap: favorites ≤ 1 MB, recents ≤ 512 KB.
  - The newest-wins contract shared with iOS, Android and the web (iOS `supabase/schema.sql`, kova-web
    after-mobile `20261205150000_sync_snapshots_newest_wins.sql`): `version` is issued by the database (1 on
    insert, +1 on a change, kept on an identical rewrite; the client's value is ignored), a stale write
    (older than the stored row, or different at the same time) raises 40001, and a time more than 5 minutes
    ahead of the database clock raises 23514 with `server_time=<ISO>` in the DETAIL. 0027 lands on this
    contract whatever came first: over an older schema it adds the `version` column and the
    `sync_snapshots_newest_wins` trigger (the iOS definition, verbatim); over the iOS schema it re-creates the
    same definition. An earlier 0027 revision's `sync_snapshots_touch` clamp (which ran after newest-wins and
    rewrote the validated time) is dropped with its function and never coexists with it. The rollback keeps
    the contract (it is the apps', not a 0027 limit).
  - `anon` has no privileges.
- `report_client`:
  - `install_id`, `platform` and `app_version` are required.
  - An install bound to one account is never moved to another; a different account's check-in is ignored.
- `report_coverage`:
  - An install bound to an account (by a signed-in `report_client`) takes coverage only from that account:
    signed-out calls and other accounts naming it are ignored, so nobody else can use up its 2,000 cells a
    day. Unbound installs accept any caller, as before. Binding (`report_client`) and coverage for one
    install take turns on a transaction lock (`kova_private.lock_install`), so coverage cannot slip in while
    a binding commits.
  - Cells must be numbers in range.
  - ≤ 100 cells and ≤ 1,000 miles per call; ≤ 2,000 cells per install per day.
  - `region` must match `^[A-Za-z0-9_-]{1,32}$`, else it is dropped.

### 11. Digest cron

`kova_private.run_digest()` reads `digest_secret` from Vault when it runs. The job is rescheduled as
`select kova_private.run_digest()`, so the secret is no longer in `cron.job`. Any other cron job, whatever
its name (or none), whose command carries the secret inline (an `x-digest-secret` header in any case, or the
secret's value itself, `kova_private.carries_digest_secret`) is unscheduled with a WARNING and a "Not sent"
entry naming the job. Old `cron.job_run_details` rows that carry it are deleted the same way (or a notice
tells you to delete them).

The Tower feature branch's schedule kept the secret in `kova_private.settings` (`digest_secret`) and ran
`kova_private.run_tower_digest()`. 0027 moves it (`kova_private.digest_secret_to_vault()`):

- `vault.create_secret` is found by name and called with named arguments (`new_secret`, `new_name`), so
  Supabase Vault 0.3's four-argument version works (the test stub has that signature).
- The copy must read back from `vault.decrypted_secrets` before anything is deleted. Only then are the
  settings row and `run_tower_digest()` removed.
- If Vault already holds `digest_secret`, the plaintext copy is removed only when the two values match.
  When they differ, nothing is removed or rescheduled: the old job keeps the working plaintext secret, the
  migration raises a WARNING, and Recent sends shows "Not sent · secrets differ". To resolve it, decide
  which value the `tower-digest` function's `DIGEST_SECRET` matches, then either update Vault to it:
  `select vault.update_secret((select id from vault.secrets where name = 'digest_secret'), '<working secret>');`
  or, if the Vault entry is stale, delete it (`delete from vault.secrets where name = 'digest_secret';`)
  so the next run moves the plaintext one in. Then re-run 0027 (or `select kova_private.digest_secret_to_vault();
  select kova_private.schedule_digest();`). If you want the Vault value instead, set it as the function's
  `DIGEST_SECRET` and update the settings row to match before re-running.
- If the copy cannot run (Vault missing, `create_secret` failing, or the value not reading back), the
  plaintext row and `run_tower_digest()` stay, the migration raises a WARNING naming the reason, and
  Recent sends shows a "Not sent" entry saying the secret is still in plaintext.
- `kova_private.schedule_digest()` always inspects an existing `tower-digest` job before anything else.
  It is unscheduled, with a WARNING and a "Not sent" entry on Recent sends naming the reason, when:
  - `digest_url` is not set, whatever the job runs (an inherited inline command often carries production's
    URL and the secret, and the feature branch's `run_tower_digest()` fell back to production's URL);
  - a plaintext `digest_secret` remains and the job is the Vault-only `run_digest()` (never beside it);
  - a plaintext `digest_secret` remains and the job does not post to this environment's `digest_url`.
    `kova_private.legacy_digest_url(command)` reads where it posts: an https URL written in the command, or,
    for `run_tower_digest()`, `digest_url` when that function reads the setting (else a URL in its source).
    When it cannot tell, the job counts as posting elsewhere.
  Before those checks, a job that carries the secret in its own command (an `x-digest-secret` header in any
  case, or any command that is not exactly `select kova_private.run_digest()` or
  `select kova_private.run_tower_digest()`) is always unscheduled with a WARNING and a "Not sent" entry: its
  secret sits in `cron.job` and is copied into `cron.job_run_details` on every run. This holds even when it
  posts to `digest_url` and the Vault copy failed or differs; only the Vault-backed `run_digest()` is then
  scheduled in its place (once no plaintext secret remains and `digest_url` is set).
  The only legacy job ever kept is `select kova_private.run_tower_digest()` (it reads the secret from
  settings at run time), while the plaintext secret remains and it posts to `digest_url`; with no
  plaintext left (and `digest_url` set) it is replaced by `run_digest()`. With a plaintext
  secret and no job, nothing is scheduled (recorded). Fix Vault and re-run 0027 to finish the move.
- **No default URL.** `run_digest()` posts only to `kova_private.settings` `digest_url` (https;
  `kova_private.digest_url()`), with no fallback to production's function, so a staging project's cron
  cannot send its secret to production. Without it, `run_digest()` sends nothing and records "Not sent · no
  digest URL", and `schedule_digest()` unschedules any `tower-digest` job and schedules none (it warns and
  records the same). Set it
  before 0027 on every environment (Order of deployment step 4; staging rehearsal step 1).

Run history for Tower's Admins page (Daily digest → Recent sends), folded in from the feature branch:

- `run_digest()` records every run in `kova_private.digest_runs`: the pg_net request id, or, when
  `digest_url` is not set or `digest_secret` is missing from Vault, a settled `not_sent` row with that
  reason (nothing is sent).
- pg_net answers asynchronously and keeps responses for about six hours. The `tower-digest-settle` job
  (`kova_private.settle_digest_runs()`, every 10 minutes) copies each response into its row, closes rows
  whose response expired as `failed`, and deletes rows older than 60 days. This is not redundant with the
  Vault job: `run_digest()` cannot wait for the reply, so without it outcomes would vanish after six hours.
- `kova_private.digest_result()` turns a response into `sent` (a positive `sent` count), `skipped` (a
  `skipped` reason), `failed` (non-2xx or no HTTP status), `timed_out` or `unknown`.
- `admin_digest_runs()` returns the last ten runs for any admin, reading unsettled ones live from pg_net.
  Only outcomes, HTTP status and the function's short reply; no addresses.
- The history table is upgraded in place from every feature-branch shape, and the branch's one-time
  backfill (`digest_backfill_v1` in settings) is kept. The table is closed to the API roles.

### 12. search_path everywhere

Every `SECURITY DEFINER` function in `public` and `kova_private` runs with a fixed `search_path`. The
functions this migration writes use `''`. Any older or live-only definer function that set none gets
`public, extensions, pg_temp`, the path API callers already had, with `pg_temp` last. A notice names each
function pinned that way. Extension-owned functions are skipped. `CREATE` on schema `public` is revoked from
`anon` and `authenticated`.

## RPC changes

New:

| Function | Who | Returns |
|---|---|---|
| `admin_mfa_status()` | signed in | `{listed, role, required, aal, approved, unapproved, can_approve, approved_factors}` |
| `admin_set_require_mfa(enabled boolean, confirmed_factors uuid[] default null)` | owner, aal2; to enable, every admin enrolled and approved and every approval made with two-factor optional listed | void |
| `admin_mfa_factors()` | admins; an owner whose own new factor waits, from aal2 through an approved factor | `(user_id, factor_id, friendly_name, created_at, approved, approved_at, approved_by, confirmed)` |
| `admin_approve_mfa_factor(factor uuid)` | owner, aal2 through an approved factor (or the factor itself, for their own) | void |
| `admin_reject_mfa_factor(factor uuid)` | owner, not their own | void |
| `admin_feedback_contacts(ids uuid[])` | admins (masked for viewers), ≤ 500 ids | `(id, contact)` |
| `admin_delete_feedback(ids uuid[])` | editors, ≤ 500 | `text[]` screenshot names |
| `admin_resolve_flagged_report(report uuid, decision text)` | editors | void |
| `admin_unblock_reporter(target uuid)` | editors | void |
| `admin_request_ip_source()` | owner | text: `'using <header> · cf-connecting-ip <fingerprint> · x-real-ip <fingerprint>'`, where `<header>` is `none`, `cf-connecting-ip` or `x-real-ip` and a fingerprint is 8 hex characters or `-` when the header is absent |
| `admin_set_ip_header(header text)` | owner | void; `header` is `none`, `cf-connecting-ip` or `x-real-ip` |
| `kova_policy.feedback_screenshot_slot_open(name)`, `_referenced(name)`, `_deletable(name)` | Storage policies only (not an RPC) | boolean |
| `kova_policy.feedback_screenshot_owned_by_caller(name, id)` | The feedback insert policy only (not an RPC) | boolean |
| `kova_policy.feedback_screenshot_anonymous_proof(name, id)` | The feedback insert policy only (not an RPC) | boolean: `<id>.jpg`, no uploader, digest of the request's `x-kova-screenshot-proof` |
| `push_test_allowed(who uuid)` | service role (`tower-push`) | boolean |
| `tiles_check_allowed(who uuid)` | service role (`tower-tiles`) | boolean (60 in any rolling hour per admin) |
| `admin_tiles_ok()` | authenticated (`tower-tiles`, with the caller's token) | boolean: `is_admin()` on an aal2 session through an approved factor |
| `storage_orphan_screenshots(max_rows int)` | service role | `setof text` |
| `admin_digest_runs()` | admins (from the feature branch's `digest-cron.sql`; now created and granted by 0027) | json array of the last ten runs `{at, status_code, outcome, detail}` |

Changed:

| Function | Change |
|---|---|
| `admin_user_reports` | Now returns an explicit table and adds `hidden_at`. |
| `admin_moderation` | Now `admin_moderation(pending_offset int default 0, page_size int default 100)`. Adds `threshold` (3), `hides` (true), `hidden_count`, `pending_offset` and `pending` (the paged queue, see section 2); `flagged` now lists only live reports. Editors and owners only (viewers get 42501). |
| `delete_my_account` | Needs a live session. Deletes the account's feedback and queues its screenshots; refuses Sign in with Apple accounts where the iOS delete-account function is installed. |
| `admin_delete_user` | Also deletes the account's feedback and queues its screenshots (`forget_account_feedback`); the audit row adds `feedback` (count). |
| `admin_whoami` | Adds `mfa_required` and `aal`. |
| `admin_user_detail` | Adds `pii`; `phone` is null for viewers. |
| `admin_users_page`, `admin_search` | E-mail search only for editors; id search added. |
| `admin_list` | Recreated with the same columns. |
| `admin_grant` | Default role is `viewer`. |
| Role changes | `admin_sign_out_user`, `admin_set_banned`, `admin_block_reporter`, `admin_speed_limit_counties(true)` and `admin_purge_reports` require the roles listed in section 7. |

Removed: `remove_heavily_flagged_report()`.

## Client contract

For iOS, Android and web. See the rollout order for screenshot support.

**Traffic reports.**
- Insert while signed in, with `user_id` = the user (or omitted). `id` and `created_at` are server-made;
  read them back from the response if needed.
- More than 10 an hour returns HTTP 429. Show "Try again later", and do not retry in a loop.
- Read with the usual two-hour `since` filter. The server applies two hours as well.
- Delete only your own.

**Flags.**
- Insert `{report_id, flagged_by: <self>}`. Plain inserts and upserts with `ignoreDuplicates` both work.
- Refused (403) when:
  - the account is under 24 hours old;
  - it is your own report;
  - the account is blocked.
- An unknown report returns 409/400 (FK). Repeats return success with nothing added.
- More than 10 an hour returns 429.

**Feedback.**
- Insert only the columns above, with `Prefer: return=minimal`. Feedback cannot be read back.
- `status` and `admin_note` cannot be sent.
- More than 10 an hour returns 429.

**Screenshots.**
- Name the object `"<feedback id lower-case>.jpg"`: exactly `^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.jpg$`.
  iOS uses `"\(report.id.uuidString.lowercased()).jpg"`.
- Content must be JPEG, ≤ 5 MB.
- Upload *before* inserting the feedback row, with the same id.
- A duplicate returns 409 or Storage's 400 “already exists” response. Treat it as an upload retry.
- On a policy, size or quota refusal, file the text without a screenshot. Retry transient network
  or service failures normally.
- For a signed-out upload, generate 32 lowercase hex characters from a random UUID and keep them
  across retries. Set Storage user metadata `kova_feedback_proof` to the lowercase SHA-256 hex digest
  of that string, and set `X-Kova-Screenshot-Proof` on the feedback POST to the original string.
  Supply `screenshot_path` only after upload or duplicate success.

**client_errors.**
- Columns `(app, message, stack, url, user_agent, user_id)` only, within the limits above.
- `app` is `web`, `ios` or `android`.
- `user_id` is your own or null.

**report_client.** Send `install_id`, `platform` and `app_version` every time. Check-ins over the limits are
ignored silently.

**report_coverage.** Send number fields only, ≤ 100 cells a call. Once an install has checked in signed in (`report_client`), it is bound to that account and coverage for it is accepted only from that account: coverage sent while signed out, or signed in as someone else, is silently dropped (no error). Send coverage while signed in, or keep a separate install id for signed-out use.

**Boxes.** `speed_limits_in_box` / `cameras_in_box` need finite, ordered corners and ≤ 0.6° a side. Split
larger views into tiles. Every app already uses ≤ 0.5°. The RPC cap applies to RPC calls.
The web app also reads public speed-limit data directly with its own spatial and row limits.

**app_config.** Signed-out reads must select `key,value`; this is what all apps do. `select=*` as anon
returns 401.

**sync_snapshots.** favorites ≤ 1 MB and recents ≤ 512 KB (else 400). The database issues `version` (1, then +1
per change). A stale write is 40001 (pull, reapply, push again); a time more than 5 minutes ahead is 23514
with `server_time=<ISO>` in the details. `updated_at` is stored exactly as sent, never lowered.

## After applying (owner steps)

1. **Digest secret.**
   - Set a new `DIGEST_SECRET` on the `tower-digest` function. Rotate it: the old one sat in `cron.job`
     and then in `kova_private.settings`.
   - If 0027 printed `digest_secret was NOT moved into Vault`, enable Vault (Database → Extensions),
     fix the reason it names, and re-run 0027 first.
   - Store the same value in Vault, typed into the SQL editor. 0027 already moved the old secret into
     Vault, so update it: `select vault.update_secret((select id from vault.secrets where name = 'digest_secret'), '<new secret>');`
     (on a database that never had one: `select vault.create_secret('<new secret>', 'digest_secret');`).
   - Test it with `select kova_private.run_digest();`, then check Admins → Daily digest → Recent sends
     (it shows "Sending…" until the settle job runs, within 10 minutes).
   - If the migration raised the notice about `cron.job_run_details`, run
     `delete from cron.job_run_details where kova_private.carries_digest_secret(command);`.
2. **Push secret.**
   - Run `select vault.create_secret('<TOWER_PUSH_SECRET>', 'tower_push_secret');`.
   - Then remove the old copy: `delete from kova_private.settings where key = 'push_secret';`.
   - Rotate it the same way if it may have leaked.
3. **IP header (same day as the apply).** Per-address limits for signed-out apps start **off**
   (`ip_header = none`): until you turn them on, signed-out feedback, error reports and check-ins are held
   only by the signed-out global daily ceilings, which one script can use up for every signed-out user.
   In Tower, System → Security shows `admin_request_ip_source()`, e.g.
   `using none · cf-connecting-ip 1a2b3c4d · x-real-ip -`: for each candidate header, an 8-character
   fingerprint of the address it carried (never the address).
   - Prove a header cannot be forged: call the RPC twice with your owner token, once plainly and once with
     a made-up value for that header, e.g.
     `curl -s -X POST "$SUPABASE_URL/rest/v1/rpc/admin_request_ip_source" -H "apikey: $ANON" -H "Authorization: Bearer $OWNER_JWT" -H "cf-connecting-ip: 192.0.2.1"`.
     Its fingerprint must be the same both times. Behind Cloudflare a forged `cf-connecting-ip` is usually
     refused at the edge instead (HTTP 403, `error code: 1000`), which also shows it cannot be forged.
     Repeat from a second network.
   - Only then choose it in System → Security (or `select admin_set_ip_header('cf-connecting-ip');`).
     If both fingerprints change with a forged value, leave it at `none`.
4. **MFA.**
   - Turn on TOTP in Supabase (Authentication → Multi-Factor). It is on by default on current projects.
   - Each admin enrols in Tower (System → Security). Revoke admins who will not.
   - An owner signs in with their authenticator and approves that factor on the Admins page. Verify each
     admin's authenticators (name and date) with them out of band, approve each verified factor
     individually, and remove factors they do not recognise.
   - An owner using an approved factor turns on "Require two-factor for every admin". Tower lists every
     approval made while two-factor was optional (admin, authenticator, date, approver): confirm only if you
     recognise each one, and remove any you do not first. The switch refuses if any admin lacks an approved
     factor, has unapproved factors, or has an approval you did not confirm.
   - From then on, approve new authenticators on the Admins page only after the admin confirms them to you
     out of band.
5. **Magic links.**
   - Tower now uses the PKCE flow. The link in the e-mail (`{{ .ConfirmationURL }}`) works in the browser
     that asked for it.
   - Tower no longer redeems a pasted link (that would bypass PKCE's binding to the requesting browser). The
     iPhone home-screen app signs in with Google, or with the 6-digit code: make sure the Magic Link e-mail
     template shows `{{ .Token }}` (Authentication → Emails → Magic Link).
   - Keep `https://tower.kovamaps.com/**` in the redirect allow list.
6. **Framing.** Configure the Tower hostname's reverse proxy or hosting service to send
   `Content-Security-Policy: frame-ancestors 'none'` as a response header. Test that it is present on
   the production hostname and on every origin that can serve the Tower app. GitHub Pages supports
   only the script fallback, so use a header-capable host if the Pages origin stays reachable.
7. **Edge Functions.** Deploy `tower-push` and `tower-digest` from this branch (both pin
   `supabase-js@2.49.1`). The first digest run removes orphaned screenshots older than a day.

## Trade-offs to know

- The global ceilings protect cost and storage, but someone determined can still use one up. Each caller
  class has its own: a signed-out script blocks only signed-out use, and a batch of scripted sign-ups blocks
  only accounts in their first day (until the next UTC day, or for screenshots up to 24 hours as the window
  rolls; screenshot quotas split the same three ways). Filling the
  established-account ceilings takes many accounts older than a day, each held to its own limit.
  The `new` class can be dodged by creating accounts in advance and waiting a day before using them; those
  accounts then count as established, each still held to its own per-account limit.
  Service-role calls are counted in their own class and never spend the apps' ceilings. The values sit far above current volume; raise them in the migration if real traffic nears them.
- Coverage from a device whose account signed out is dropped once its install is bound to that account.
- A signed-out check-in may still update the version of an install bound to an account. It needs the
  install's random UUID, and it cannot change the binding.
- The remaining `NOT VALID` checks (report sanity, sync size caps) hold new and updated rows only; old rows
  are left as they are.
- The commit trigger limits stored uploads. An in-flight request can still use ingress bandwidth,
  and signed-out uploads with no trusted address share their hourly pool.
- Push and digest re-check access just before dispatch. A provider request already in flight can
  complete after revocation. Push is a generic reminder and digest contains aggregate counts.
- Tower's frame protection is a script (GitHub Pages cannot send `frame-ancestors`). See owner step 6.

## Tests

`supabase/tests/run.sh` (Postgres 15+ binaries on `PATH`, or Homebrew's at `/opt/homebrew/bin`):

1. Starts a throwaway cluster.
2. Loads Supabase stand-ins (`stubs.sql`: roles, `auth.uid()` from `request.jwt.claims`, storage, pg_net,
   Vault and pg_cron tables) and the reconstructed base schema.
3. Applies every migration in `supabase/migrations` before 0027 (0003–0026b) in C-locale file-name
   order, so 0026 runs before 0026b. Nothing is read from other branches.
4. Seeds pre-0027 data, then applies 0027 twice (rerunnable).
5. Runs `0027_security_test.sql`, 470 assertions made as anon, drivers, viewer, editor, owner and
   the service role.
6. Applies the rollback and runs `0027_rollback_test.sql` (19 checks, including the effective function privileges and Moderation for editors only).
7. Recreates the approvals table as an earlier 0027 revision left it, with two-factor required and stale
   unconfirmed approvals (`fixtures/earlier_0027_mfa_approvals.sql`), re-applies 0027 and checks that the
   stale rows are gone and two-factor stays required. Then gives the only owner an active unconfirmed
   approval and checks that applying stops and changes nothing; adds a disabled owner with a confirmed
   approval and checks it still stops; drops `confirmed_at` (a revision before it) and checks it stops and
   leaves the column absent; performs break-glass A with the runbook's own SQL (insert and on-conflict paths),
   checks that 0027 then applies with two-factor still required and the waiting editor named; empties the
   approvals with two-factor required (a revision before approvals), checks that applying stops, performs
   break-glass B and checks that 0027 applies and leaves two-factor off; and runs the 470 assertions again. It also runs `supabase/staging/checks.sql` once to make
   sure it parses (its results only mean something on staging).
8. Runs nine concurrency tests in separate sessions: two owners leaving at once
   (`0027_owner_race_test.sh`); a report hidden while its author's delete waits, and a decision racing the
   author's account deletion (`0027_report_race_test.sh`); two uploads for the last screenshot slot
   (`0027_screenshot_race_test.sh`); three flags at once, and a flag waiting for the report's row lock
   (`0027_flag_race_test.sh`); coverage racing an install's binding (`0027_coverage_race_test.sh`); an MFA
   approval racing revocation (`0027_mfa_race_test.sh`); feedback filed while its account is deleted, on both
   deletion RPCs (`0027_feedback_delete_race_test.sh`); feedback WITH a screenshot filed while its account is
   deleted, on every deletion path (`delete_my_account`, `admin_delete_user`, a direct `auth.users` delete and,
   where installed, iOS `delete_account_queuing_revocation`), checking there is no deadlock
   (`0027_screenshot_delete_race_test.sh`); Sign in with Apple linked during a deletion
   (`0027_apple_delete_race_test.sh`). Each test cleans up after itself, so the suite can run again on the
   same database.
9. The full iOS schema (`fixtures/ios_schema.sql`, Build 85's `supabase/schema.sql` verbatim) gets two
   databases of its own, each running the whole suite (security tests, sync contract, every concurrency test,
   the rollback and its checks): iOS schema, then 0027, then the iOS schema again over 0027; and the
   documented order, a clean pre-0027 database, then 0027, then the iOS schema. On both the iOS
   `delete_account_queuing_revocation` race is mandatory. The second also checks that the iOS schema is
   refused after the rollback (deployment step 9).

`KEEP=1` leaves the cluster running for inspection.

## Rollback

`supabase/rollback/0027_security_hardening_rollback.sql`, run as `postgres`, restores what the apps rely
on:

- the 0008 view and insert trigger, with the base table's RLS deciding;
- the old flag policy and the two-flag delete;
- the old feedback, `client_errors` and screenshot policies and grants, without guards or limits;
- the 0023/0013 `report_client`/`report_coverage`;
- no box-size check;
- no sync cap or clamp;
- full `app_config` for anon;
- execute on the legacy app RPCs by exact signature (`report_client`, `report_coverage`,
  `speed_limits_in_box`, `cameras_in_box`, `disabled_regions`, `is_admin`, `is_blocked_reporter` for both
  API roles; `delete_my_account` and `client_counted` for signed-in), and Supabase's default grants for new
  functions. 0027's internal and service-role routines (`push_test_allowed`, `storage_orphan_screenshots`,
  `admin_log`...) stay closed;
- MFA requirement off.

It keeps everything no app depends on and that would re-open a finding:

- viewer masking and owner-only actions, and Moderation for editors and owners only (the restored
  `admin_moderation()` is granted to `authenticated`);
- `admin_log` as internal and the `viewer` default;
- the push throttle, generic text and admin FK;
- the Vault-based digest job;
- the new admin RPCs and `push_test_allowed`;
- feedback deletes only through `admin_delete_feedback` (no REST delete);
- the `hidden_at` columns;
- the revoked unused grants;
- the pinned `search_path` on every definer function, and no `CREATE` on `public` for API roles.

The digest's Vault job and run history stay after the rollback. To return fully to the old digest job,
re-run the pre-0027 `digest-cron.sql` from git history with a new secret. Re-apply 0027 afterwards with the migration file; it is rerunnable on top of the rollback, and
the tests do exactly that.
