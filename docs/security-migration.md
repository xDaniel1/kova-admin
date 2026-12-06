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
   Before deploying, merge this branch with the Tower branch that is live now (`feat/android-sync` /
   `feat/ios-b81-sync`), so their pages are kept.
2. Run the checks in "Before applying".
3. Apply 0027 in the SQL editor as `postgres`.
4. Deploy the `tower-push` and `tower-digest` Edge Functions from this branch.
5. Do the owner steps in "After applying".

The apps need no release for the rules themselves: every rule below matches what current builds already
send, and current iOS builds already follow the screenshot name rule. **One rollout dependency:** the new
screenshot upload quotas (10 an hour per account, 60 in any rolling hour and 300 in any rolling 24 hours
overall) make Storage refuse uploads that used to succeed. Current iOS builds stop before filing the
feedback when an upload is refused, retry it, and drop the whole report after eight failures (see
"Trade-offs"). Ship the iOS build that files the text without the screenshot on a Storage 403 before 0027
reaches production, or accept that a quota flood can cost whole feedback reports from older builds until
then. Android and web do not upload screenshots.

## Before applying: what to dump from live

The migration was tested against a reconstruction of the schema: the iOS `schema.sql`, the moderation
section from iOS `a3be702d`, waypoint-combined `admin.sql`, kova-web `client_errors.sql`, the iOS camera
import, Tower 0003–0020, and 0021–0026 from the feature branches. Live may have drifted from that. Save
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
-- Functions the apps can call today that 0027 will stop granting. Any row here that an app or the web
-- edge function calls with the anon/user key must be added to section 9's grant list first.
select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and p.prorettype <> 'trigger'::regtype
   and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('authenticated', p.oid, 'execute'))
   and p.proname not like 'admin\_%'
   and p.proname not in ('report_client', 'report_coverage', 'speed_limits_in_box', 'cameras_in_box', 'disabled_regions', 'is_admin',
                         'delete_my_account', 'is_blocked_reporter', 'client_counted');
-- Push devices 0027 will delete (not on a known push service, or the account is no longer an admin)
select id, user_id, split_part(endpoint, '/', 3) as host from public.push_subscriptions s
 where endpoint !~ '^https://(fcm\.googleapis\.com|([a-z0-9-]+\.)+push\.apple\.com|updates\.push\.services\.mozilla\.com|([a-z0-9-]+\.)+notify\.windows\.com)(:443)?/'
    or not exists (select 1 from public.admin_users a where a.user_id = s.user_id);
```

Two more checks. The first returns one row; the second lists admins (no rows is fine):

```sql
-- The two-factor approval functions read and delete Supabase Auth's factors and sessions as postgres.
-- All three must be true; if not, stop and ask Supabase support before applying.
select has_table_privilege('postgres', 'auth.mfa_factors', 'select') as factors_read,
       has_table_privilege('postgres', 'auth.mfa_factors', 'delete') as factors_delete,
       has_table_privilege('postgres', 'auth.sessions', 'delete') as sessions_delete;
-- Admins without a verified authenticator: each must enrol before two-factor can be required.
select a.user_id, a.role from public.admin_users a
 where not exists (select 1 from auth.mfa_factors f where f.user_id = a.user_id and f.status = 'verified');
```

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
- Screenshot quotas are not hits in `rate_hits`: Supabase Storage checks the upload policy in a
  transaction it rolls back, so anything the policy wrote would vanish. They count objects already in the
  bucket instead (`storage.objects.owner` per account, everything for the global ones). Signed-out uploads
  have no per-IP quota for that reason; a signed upload URL issued by an Edge Function would add one, but
  needs an app release.
- Over the limit, the call is refused with SQLSTATE `PT429`, which PostgREST returns as HTTP 429. The
  silent variants instead drop the row or skip the call.

| Scope | Per caller | Global per day | Over the limit |
|---|---|---|---|
| reports | 10 / h | 5,000 | 429 |
| flags | 10 / h | 2,000 | 429 |
| feedback | 10 / h | 1,000 | 429 |
| screenshot uploads | 10 in any rolling hour per account (signed out: none) | 60 in any rolling hour and 300 in any rolling 24 hours | upload refused (403) |
| client_errors | 30 / h | 20,000 | row dropped, 201 |
| report_client | 60 / h per caller, then 30 / h per install | 500,000 | ignored |
| report_coverage | 60 / h per caller, then 30 / h per install | 200,000 | ignored |

Windows for `rate_hits` limits are fixed (the hour or day they fall in, UTC); screenshot quotas count stored
objects over the last 60 minutes or 24 hours, so they roll. For `report_client` and `report_coverage` the
caller's limit and the global ceiling are checked first and the per-install counter only for admitted calls:
a call over its limit writes no new counter, however many made-up install ids it sends.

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
- `feedback.contact` cannot be selected directly. Tower reads it through `admin_feedback_contacts(ids)`:
  full for editors and owners, masked for viewers.
- Tower can update only `status` and `admin_note` on a feedback row (column grant).
- Trigger `feedback_screenshot_bind`: only a stored object can be attached, and only by the account that
  uploaded it (`storage.objects.owner`), or for a signed-out upload by a signed-out sender; any other row
  keeps its text and gets `screenshot_path = null`. Two signed-out senders cannot be told apart (both have a
  null owner), so someone who learns a pending anonymous upload's UUID could attach it to their own
  feedback. Closing that needs an upload credential tied to the submission (an Edge Function that issues a
  signed upload URL together with a submission token), which needs an app release. When a row is filed, or its `id` or `screenshot_path` changes,
  `screenshot_path` must be null or `lower(id) || '.jpg'` (23514). Older rows with other names can still be
  triaged. (Round 1 used a `NOT VALID` check, which Postgres re-checks on every update; it is dropped.)
- Tombstones (`kova_private.screenshot_tombstones`): `admin_delete_feedback` and the orphan listing record the
  names they let go. A tombstoned name cannot be uploaded again, and binding one sets `screenshot_path` to
  null (the feedback is kept). Binding and tombstoning take the same per-name advisory lock, so a late retry
  and a deletion cannot interleave.
- Bucket `feedback-screenshots`: private, 5 MB, `image/jpeg` only.
- Upload policy: the object name must match `^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.jpg$`.
  The slot is open while:
  - no feedback row has that id (the apps upload first), or
  - the row points at that same name and is under a day old (a retry; the existing object then fails
    with a 409 duplicate, as before).
- Delete policy: editors only, only for a tombstoned object that no feedback row points at
  (`feedback_screenshot_deletable`). A fresh upload whose feedback is still on its way cannot be deleted. Tower calls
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
- At most one push per event type per minute. Events inside the minute are counted into the next push
  ("3 new since the last notification").
- The text is generic: "New feedback" / "New Kova account" and "Open Tower to review.". No message
  content or e-mail domain goes to a push service. `tower-push` builds the text itself.
- The shared secret is read from Vault (`tower_push_secret`), falling back to `kova_private.settings.push_secret`.
- `tower-push` and `tower-digest` compare secrets in constant time.
- `tower-push` sends only to devices whose owner is still in `admin_users` (inner join), and re-reads each
  device right before sending, so access revoked meanwhile (which deletes the device) stops the send.
- A test push from Tower is authorised by calling `is_admin()` with the caller's own token, so the
  two-factor rule applies.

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
  listed admin it also needs the two-factor rule (section 8).
- The digest e-mail goes to each recipient separately, and each recipient's role and opt-in are read again
  just before their message is sent. Owners and editors get the full digest; viewers get
  `admin_digest(masked => true)`, with masked addresses and contacts. Only the service role gets
  `recipient_list`.
- `admin_speed_limit_counties(true)` (forced recompute) needs editor; reading the cache stays open to all admins.
- `admin_purge_reports` needs editor.
- Viewers:
  - can no longer read `sync_snapshots` (the "Admins read" policy now uses `admin_can_write()`);
  - get masked e-mail (`a•••@example.com`) and no phone number in `admin_user_overview`,
    `admin_users_page`, `admin_user_detail` (which also returns `pii: false`), `admin_search`,
    `admin_activity` (whose audit details drop `email`), `admin_user_labels`, `admin_list`,
    `admin_messages` and `admin_digest`;
  - cannot search users by e-mail.
- `admin_delete_user` logs a masked e-mail. Existing audit rows have their e-mail masked too.

### 8. MFA

`kova_private.settings.require_admin_mfa` defaults to `'false'`. When it is `'true'`, `is_admin`,
`admin_role`, `admin_can_write` and `admin_is_owner` are only true for `aal2` sessions on accounts whose
verified authenticators an owner has all approved (`kova_private.admin_mfa_approvals`, at least one).

Why approvals: Supabase lets a first-factor (`aal1`) session enrol a TOTP factor. Without approval, someone
who has an admin's password or e-mail could enrol their own authenticator and reach `aal2` with it.

- `admin_mfa_status()` tells Tower whether the caller is listed, their role, whether MFA is required, the
  session's `aal`, whether the account's authenticators are `approved`, and how many are `unapproved`.
- `admin_set_require_mfa(enabled)` is owner-only. Turning it on needs an `aal2` session (so the owner
  cannot lock themselves out) and refuses while any admin has no verified authenticator. At that moment
  every admin's verified authenticators are approved.
- Afterwards, any new authenticator (a new admin granted while MFA is required, a new phone) waits for an
  owner: `admin_approve_mfa_factor(factor)`. Tower shows "Waiting for an owner" until then.
- `admin_reject_mfa_factor(factor)` (owner) removes another admin's authenticator and signs them out
  everywhere: for one nobody recognises, or a lost phone. The admin then enrols a new one, which an owner
  approves. `admin_mfa_factors()` lists every admin's verified authenticators (name, date, approved).
- Approvals go when admin access goes (`admin_users` delete).
- Break-glass for a sole owner who lost their phone: in the SQL editor,
  `update kova_private.settings set value = 'false' where key = 'require_admin_mfa';`, then sign in, set up
  a new authenticator and require two-factor again.

### 9. Grants

- Every function in `public` and `kova_private` (except extension members) is revoked from `PUBLIC`, `anon`
  and `authenticated`, and granted to `service_role`. Then only these are granted back:
  - **anon + authenticated:** `report_client`, `report_coverage`, `speed_limits_in_box`, `cameras_in_box`,
    `disabled_regions`, `is_admin` (the view's helper; answers only about the caller),
    `feedback_screenshot_slot_open` and `feedback_screenshot_referenced` (Storage policy helpers).
  - **authenticated:** `delete_my_account`, `admin_mfa_status`, and every `admin_*` function except
    `admin_log`, `admin_audit_trigger` and `admin_touch_updated_at`. Each `admin_*` function checks the
    caller's role itself.
  - No longer callable by clients: `admin_log`, `is_blocked_reporter`, `client_counted`,
    `storage_orphan_screenshots` (service role only), and trigger functions (triggers do not need EXECUTE).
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
  - `updated_at` is clamped to `least(client value, now())`, so a fast client clock cannot win every later merge.
  - `anon` has no privileges.
- `report_client`:
  - `install_id`, `platform` and `app_version` are required.
  - An install bound to one account is never moved to another; a different account's check-in is ignored.
- `report_coverage`:
  - Cells must be numbers in range.
  - ≤ 100 cells and ≤ 1,000 miles per call; ≤ 2,000 cells per install per day.
  - `region` must match `^[A-Za-z0-9_-]{1,32}$`, else it is dropped.

### 11. Digest cron

`kova_private.run_digest()` reads `digest_secret` from Vault when it runs. The job is rescheduled as
`select kova_private.run_digest()`, so the secret is no longer in `cron.job`. Old
`cron.job_run_details` rows that contain it are deleted (or a notice tells you to delete them).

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
| `admin_mfa_status()` | signed in | `{listed, role, required, aal, approved, unapproved}` |
| `admin_set_require_mfa(enabled boolean)` | owner, aal2 and every admin enrolled to enable | void |
| `admin_mfa_factors()` | admins | `(user_id, factor_id, friendly_name, created_at, approved, approved_at)` |
| `admin_approve_mfa_factor(factor uuid)` | owner | void |
| `admin_reject_mfa_factor(factor uuid)` | owner, not their own | void |
| `admin_feedback_contacts(ids uuid[])` | admins (masked for viewers), ≤ 500 ids | `(id, contact)` |
| `admin_delete_feedback(ids uuid[])` | editors, ≤ 500 | `text[]` screenshot names |
| `admin_resolve_flagged_report(report uuid, decision text)` | editors | void |
| `admin_unblock_reporter(target uuid)` | editors | void |
| `admin_request_ip_source()` | owner | `'cf-connecting-ip'`, `'x-real-ip'`, `'x-forwarded-for'` or `'none'` |
| `feedback_screenshot_slot_open(name)`, `feedback_screenshot_referenced(name)` | Storage policies | boolean |
| `storage_orphan_screenshots(max_rows int)` | service role | `setof text` |

Changed:

| Function | Change |
|---|---|
| `admin_user_reports` | Now returns an explicit table and adds `hidden_at`. |
| `admin_moderation` | Now `admin_moderation(pending_offset int default 0, page_size int default 100)`. Adds `threshold` (3), `hides` (true), `hidden_count`, `pending_offset` and `pending` (the paged queue, see section 2); `flagged` now lists only live reports. |
| `delete_my_account` | Needs a live session. |
| `admin_whoami` | Adds `mfa_required` and `aal`. |
| `admin_user_detail` | Adds `pii`; `phone` is null for viewers. |
| `admin_users_page`, `admin_search` | E-mail search only for editors; id search added. |
| `admin_list` | Recreated with the same columns. |
| `admin_grant` | Default role is `viewer`. |
| Role changes | `admin_sign_out_user`, `admin_set_banned`, `admin_block_reporter`, `admin_speed_limit_counties(true)` and `admin_purge_reports` require the roles listed in section 7. |

Removed: `remove_heavily_flagged_report()`.

## Client contract

For iOS, Android and web. Current builds already comply.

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
- A 409 duplicate means the object is already there; treat it as uploaded.
- A 403 means the name is not allowed, the slot is closed, or the caller is over the upload limit.
  Send the feedback without the screenshot rather than retrying.
- Set `screenshot_path` to exactly that name, or leave it null.

**client_errors.**
- Columns `(app, message, stack, url, user_agent, user_id)` only, within the limits above.
- `app` is `web`, `ios` or `android`.
- `user_id` is your own or null.

**report_client.** Send `install_id`, `platform` and `app_version` every time. Check-ins over the limits are
ignored silently.

**report_coverage.** Send number fields only, ≤ 100 cells a call.

**Boxes.** `speed_limits_in_box` / `cameras_in_box` need finite, ordered corners and ≤ 0.6° a side. Split
larger views into tiles. Every app already uses ≤ 0.5°.

**app_config.** Signed-out reads must select `key,value`; this is what all apps do. `select=*` as anon
returns 401.

**sync_snapshots.** favorites ≤ 1 MB and recents ≤ 512 KB (else 400). The server may lower `updated_at` to
its own clock.

## After applying (owner steps)

1. **Digest secret.**
   - Set a new `DIGEST_SECRET` on the `tower-digest` function. Rotate it: the old one sat in `cron.job`.
   - Store the same value in Vault, typed into the SQL editor: `select vault.create_secret('<new secret>', 'digest_secret');`
   - Test it with `select kova_private.run_digest();`.
   - If the migration raised the notice about `cron.job_run_details`, run
     `delete from cron.job_run_details where command like '%x-digest-secret%';`.
2. **Push secret.**
   - Run `select vault.create_secret('<TOWER_PUSH_SECRET>', 'tower_push_secret');`.
   - Then remove the old copy: `delete from kova_private.settings where key = 'push_secret';`.
   - Rotate it the same way if it may have leaked.
3. **IP header.** Per-address limits for signed-out apps start **off** (`ip_header = none`): until you turn
   them on, signed-out feedback, error reports and check-ins are held only by the global daily ceilings.
   In Tower, System → Security shows `admin_request_ip_source()`, e.g.
   `using none · cf-connecting-ip 1a2b3c4d · x-real-ip -`: for each candidate header, an 8-character
   fingerprint of the address it carried (never the address).
   - Prove a header cannot be forged: call the RPC twice with your owner token, once plainly and once with
     a made-up value for that header, e.g.
     `curl -s -X POST "$SUPABASE_URL/rest/v1/rpc/admin_request_ip_source" -H "apikey: $ANON" -H "Authorization: Bearer $OWNER_JWT" -H "cf-connecting-ip: 192.0.2.1"`.
     Its fingerprint must be the same both times. Repeat from a second network.
   - Only then choose it in System → Security (or `select admin_set_ip_header('cf-connecting-ip');`).
     If both fingerprints change with a forged value, leave it at `none`.
4. **MFA.**
   - Turn on TOTP in Supabase (Authentication → Multi-Factor). It is on by default on current projects.
   - Each admin enrols in Tower (System → Security). Revoke admins who will not.
   - On the Admins page, check every admin's authenticators (name and date) with them, outside Tower.
     Remove any nobody recognises: requiring two-factor approves every authenticator that exists then.
   - Then an owner, signed in with a code, turns on "Require two-factor for every admin". The SQL
     equivalent is `admin_set_require_mfa(true)`; it refuses while any admin has not enrolled.
   - From then on, approve new authenticators on the Admins page only after the admin confirms them to you
     out of band.
5. **Magic links.**
   - Tower now uses the PKCE flow. The link in the e-mail (`{{ .ConfirmationURL }}`) works in the browser
     that asked for it.
   - Tower no longer redeems a pasted link (that would bypass PKCE's binding to the requesting browser). The
     iPhone home-screen app signs in with Google, or with the 6-digit code: make sure the Magic Link e-mail
     template shows `{{ .Token }}` (Authentication → Emails → Magic Link).
   - Keep `https://tower.kovamaps.com/**` in the redirect allow list.
6. **Framing.** Tower breaks out of frames in script (GitHub Pages cannot send headers, and a meta CSP
   ignores `frame-ancestors`). If Tower is ever served through Cloudflare or another proxy, add the header
   `Content-Security-Policy: frame-ancestors 'none'` there.
7. **Edge Functions.** Deploy `tower-push` and `tower-digest` from this branch. The first digest run
   removes orphaned screenshots older than a day.

## Trade-offs to know

- The global ceilings protect cost and storage, but someone determined can use them up. For example, 300
  screenshot uploads from many IPs block screenshots for everyone for up to 24 hours (the window rolls), and
  the `rate_hits` daily ceilings until the next UTC day. The values sit far above current volume; raise them in the migration if real traffic nears them.
- A signed-out check-in may still update the version of an install bound to an account. It needs the
  install's random UUID, and it cannot change the binding.
- The remaining `NOT VALID` checks (report sanity, sync size caps) hold new and updated rows only; old rows
  are left as they are.
- Screenshot quotas are checked against objects already stored. Uploads running at the same moment can
  each pass the same count, so a burst can overshoot a quota by the number of parallel uploads, and
  signed-out uploads share the global quota (60 an hour, 300 a day). A flood can therefore block screenshots
  for everyone for up to a day. The real fix is an Edge Function that reserves quota and hands out a signed
  upload URL; that needs an app release on iOS, Android and web.
- When a screenshot upload is refused (quota, a reused name), current iOS builds stop before inserting the
  feedback and retry it; after eight failures the report is dropped. The fix is an iOS change (send the text
  without the screenshot on a 403 from Storage), and it is a rollout dependency: see "Order of deployment".
- Push and digest re-check access just before each send. Access revoked in the milliseconds between that
  check and the outbound request can still let one notification or e-mail through.
- Tower's frame protection is a script (GitHub Pages cannot send `frame-ancestors`). See owner step 6.

## Tests

`supabase/tests/run.sh` (Postgres 15+ binaries on `PATH`, or Homebrew's at `/opt/homebrew/bin`):

1. Starts a throwaway cluster.
2. Loads Supabase stand-ins (`stubs.sql`: roles, `auth.uid()` from `request.jwt.claims`, storage, pg_net,
   Vault and pg_cron tables) and the reconstructed base schema.
3. Applies 0003–0026: this checkout's migrations, plus 0021–0026 from `origin/feat/android-sync` and
   `origin/feat/ios-b81-sync` when fetched. `--main` skips those.
4. Seeds pre-0027 data, then applies 0027 twice (rerunnable).
5. Runs `0027_security_test.sql`, about 240 assertions made as anon, drivers, viewer, editor, owner and
   the service role.
6. Applies the rollback and runs `0027_rollback_test.sql`.
7. Re-applies 0027 and runs the tests again.
8. Runs two two-session races: two owners leaving at once (`0027_owner_race_test.sh`) and a report hidden
   while its author's delete waits (`0027_report_race_test.sh`).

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
- execute on non-admin functions and Supabase's default function grants;
- MFA requirement off.

It keeps everything no app depends on and that would re-open a finding:

- viewer masking and owner-only actions;
- `admin_log` as internal and the `viewer` default;
- the push throttle, generic text and admin FK;
- the Vault-based digest job;
- the new admin RPCs;
- the `hidden_at` columns;
- the revoked unused grants;
- the pinned `search_path` on every definer function, and no `CREATE` on `public` for API roles.

To return fully to the old digest job, re-run the pre-0027 `digest-cron.sql` from git history with a new
secret. Re-apply 0027 afterwards with the migration file; it is rerunnable on top of the rollback, and
the tests do exactly that.
