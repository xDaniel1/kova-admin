# Changelog

Tower uses the shared Kova version (semantic version plus a build number that only goes up). Releases are tagged `tower-v<version>`. Database migrations in `supabase/migrations/` are numbered separately.

## Unreleased

### 1.0.0 (build 11) · security hardening (branch `sec/hardening`)

Deploy this Tower before applying database migration 0027 (see `docs/security-migration.md`).

- Database migration 0027 (written and tested locally, **not applied**):
  - Traffic reports: the server sets the id, reporter and time, and posts and flags are rate-limited per account. Three flags hide a report until an editor removes or restores it. Blocked accounts can neither post nor flag. Reads go only through the owner-run view.
  - Rate limits and size caps on feedback, screenshot uploads, error reports (which can only name the sender), check-ins and coverage. Speed-limit and camera boxes are capped at 0.6° a side.
  - New-feedback pushes are throttled to one a minute, with fixed text.
  - Admin functions are closed to signed-out callers. Viewers see masked e-mail addresses and no phone numbers or synced places.
  - Signing users out and acting on another admin are owner-only, and there is always at least one owner. Signing an admin out ends their admin access at once, not when their token expires.
  - Per-address limits for signed-out apps start off; the owner turns them on in System → Security after checking the header.
  - The audit log is written only by the database. Two-factor can be required behind an owner switch.
  - Every `SECURITY DEFINER` function pins its `search_path`.
  - Requiring two-factor checks explicit owner approvals and the factor recorded on each live session. Disabling an admin revokes their sessions and push subscriptions. Revoking admin access removes factor approvals, including one in flight. Re-applying 0027 over an earlier revision (a staging rehearsal) re-keys approvals to admin access and drops the old cleanup trigger. Rejected analytics requests leave their counters unchanged, and coverage has a shared cell budget.
  - Screenshot uploads enforce rolling quotas at commit, including a separate signed-out budget. Pending uploads are private. Signed-out feedback uses a one-use proof to attach its screenshot. The iOS fallback keeps feedback text when Storage refuses the upload. The Storage trigger can be replaced and rolled back with managed-table privileges.
  - Review round 10: the database tests run break-glass A with the runbook's own SQL (an authenticator with no approval row and one with an unconfirmed row), check that break-glass B leaves two-factor off, and check that approving an already confirmed authenticator while two-factor is required changes nothing and logs nothing.
  - Review round 9: whenever two-factor is required, applying 0027 stops unless some owner who can sign in keeps access afterwards, also when an earlier revision left no approvals at all (the runbook's break-glass now also lets the owner switch two-factor off themselves first). "Approve again" shows only while two-factor is required, and approving an authenticator that is already approved changes nothing and writes no audit row. `checks.sql` prints false, not empty, when a setting or the staging marker is missing. The client contract notes that coverage from a bound install sent while signed out is dropped.
  - Review round 8: `checks.sql` requires ten distinct pasted object names and compares their object ids with the smoke account's last-hour quota rows in both directions. The coverage race test no longer relies on a sleep: the binding stays open until `pg_locks` shows the coverage call waiting on the install lock, and fails if it never waits.
  - Review round 7: when applying over an earlier revision, a disabled (banned) owner never counts as the owner who keeps access, and the break-glass steps add the `confirmed_at` column first when the earlier revision predates it (both rehearsed in the database tests). Install binding and coverage writes for one install take turns, so coverage cannot slip in while a binding commits (two-session test). An account's 10 screenshots an hour span pools, so turning a day old gives no second allowance. `smoke.sh` ignores `~/.curlrc`, requires exactly 10 stored uploads followed by the quota's own error, and prints the exact object names; `checks.sql` checks those objects and reports reviewed signatures that do not resolve. The Edge handler tests filter for real and check every destination.
  - Review round 6: applying 0027 never switches two-factor off. It drops stale approval rows (factor gone or unverified), keeps the requirement, names admins who must be approved again, and stops without changing anything if every owner would be locked out (break-glass steps in the runbook). Owners press "Approve again" on unconfirmed approvals. "Use my other authenticator" is offered to owners only; others are told an owner must approve, and "(waiting for approval)" shows only while two-factor is required. `admin_mfa_status.unapproved` uses the same confirmed-approval rule as `approved_factors`. The review list matches exact signatures, so a new overload of an internal name is reported. Coverage for an install bound to an account is taken only from that account. Screenshot uploads by accounts under a day old have their own pool (20 an hour, 60 a day). `smoke.sh` needs `STAGING_PROJECT_REF`, the exact staging origin, tokens issued by staging, a key other than production's, and the staging marker; it never follows redirects, requires a working IP fingerprint, counts only its own uploads, and checks five pushes succeed before the sixth is throttled. `checks.sql` compares effective grants with the reviewed list both ways and matches each smoke upload to its uploader and quota row. New tests: `tests/smoke-guard.test.mjs` (the staging guard, with no network), `tests/mfa-flow.test.mjs` (the waiting screen in the real `app.js`), and the `tower-push` and `tower-digest` request handlers run with stubbed dependencies.
  - Review round 5: while two-factor is required only confirmed approvals count, a null in the confirmed list is refused, and re-applying over unconfirmed approvals switches the requirement off with a warning instead of locking admins out. Listing authenticators as an owner whose phone waits needs aal2 through an approved factor. Tower challenges an approved authenticator first, offers a picker for two or more and "Use my other authenticator" on the waiting screen, and the confirmation shows approval times and the approver's last sign-in. Grants come from an exact reviewed signature list (`kova_private.api_grants()`); anything else is reported, not granted. The rollback grants back only the legacy app RPCs by signature. Ceilings and per-install counters are split by caller class (signed out, first-day accounts, established accounts, service role). Storage ownership prefers `owner_id`. New staging scripts: `supabase/staging/smoke.sh` (HTTP) and `supabase/staging/checks.sql`.
  - Review round 4: the Storage uploader is read from `owner` or `owner_id`, so screenshots still bind and count on Storage versions that fill only `owner_id`. Signed-in and signed-out callers have separate global ceilings (screenshots: signed out 30 an hour and 150 a day on their own), and accounts in their first day file at most 3 reports an hour. Authenticator approvals made while two-factor was optional must be confirmed by name before it can be required; Tower shows who approved each one. An owner can approve their own new phone while two-factor is required, from Tower's waiting screen and only from a session made with an already approved authenticator. Flags on one report take turns, so three at once always hide it. Feedback is deleted only through `admin_delete_feedback`. `admin_*` functions without a role check are not granted. Storage policy helpers moved to the unexposed `kova_policy` schema. Tower test pushes are limited to 5 an hour per admin, and `tower-digest` pins `supabase-js@2.49.1`. The runbook makes the staging rehearsal and choosing the IP header part of the deployment order.
  - Review round 3: deleting an account needs a session that still exists. With two-factor required, an authenticator counts only once an owner approves it; requiring two-factor is refused until every admin has enrolled, and owners approve or remove authenticators on the Admins page. Check-ins and coverage over their caller limit no longer write rate counters. A report hidden while its author deletes it stays hidden (checked in the delete itself, with a two-session test). A hidden report whose author deletes their account leaves an anonymous record for review. The moderation queue lists everything waiting, oldest first, paged. Purging old reports skips hidden ones. A screenshot is attached only if it is stored.
- Edge Functions:
  - `tower-push` sends only to current admins' devices on known push services, uses zero TTL, and re-checks the subscription before sending. Test sends respect two-factor.
  - `tower-digest` sends aggregate activity counts to each currently eligible admin's confirmed email. Feedback and sign-up details stay in Tower.
  - Secrets come from Vault and are compared in constant time.

- Fixed a stored cross-site scripting hole: table rows put a feed URL or venue short name into the page unescaped, so an editor could run script in an owner's session. Row ids are now escaped, every `raw()` takes literals only, and `scripts/lint-html.mjs` (run in CI) fails the build on unsafe markup.
- Content-Security-Policy: scripts only from Tower itself. supabase-js 2.49.1 is self-hosted under `vendor/` with a Subresource Integrity hash, and the inline theme script and font `onload` handler are gone. Message links must be http(s), and avatars https.
- Sign-in uses the PKCE flow. Email links and Google return a one-time `?code=`, not tokens in the address bar. Errors in the link (for example an expired link) are shown, then the address is cleaned. A pasted email link is no longer redeemed (that skipped PKCE's binding to the browser); the home-screen app types the 6-digit code from the email instead.
- Tower refuses to run inside another site's frame.
- Signing out wipes the two-factor setup code (QR and key) from the page. A late setup reply after sign-out is dropped. A token refresh re-checks admin access and role, and rebuilds the console (cached e-mail labels included) when either changed.
- Moderation: "Waiting for a decision" lists every hidden report and every record of one deleted before review, oldest first, with Previous/Next. Records can only be closed. "Flagged, still live" lists the rest.
- Admins: a Two-factor column shows each admin's authenticators. Owners approve or remove them (removing one signs that admin out). An admin whose authenticator waits for approval sees "Waiting for an owner" instead of Tower.
- Two-factor sign-in (TOTP). System → Security sets it up or removes it. When an owner requires it for every admin, Tower asks for a code, or asks to set one up, before opening. System → Security also shows which header the database rate limits key on.
- Moderation:
  - three flags hide a report until an editor removes or restores it;
  - viewers see e-mail addresses masked and no synced places or phone numbers;
  - signing users out, admin access and deleting accounts are owner-only (hidden for others);
  - new admins start as viewers.
- Feedback:
  - contacts load through `admin_feedback_contacts`, masked for viewers;
  - deleting feedback deletes the row first, then its screenshot, which can then never be re-attached (left-overs are cleaned daily);
  - error groups clear through `admin_clear_error_group` when the database has it.
- Notifications open only Tower pages. The service worker cache is `tower-shell-v3`.
- Tests: `npm test` runs the HTML-safety lint, the security helper tests, a jsdom smoke test that renders every page with hostile data as owner and viewer, the staging-guard and two-factor flow tests, and the Edge Function helper and handler checks. `npm run test:db` runs the database tests. GitHub Actions runs `npm test` on every push.

- Database migration 0020 (already applied to production): `speed_limits_in_box` no longer times out for signed-out apps. Row-level security stopped Postgres from using the overlap index, so every call scanned 1.86 M rows (about 5.2 s, past the 3 s limit). It now takes 0.2–0.5 s, and the Speed limits region and source switches still apply. Fixes database speed limits on iPhone and web.

## 1.0.0 (build 10) · 2026-11-13

- Home: new Live status card. It lists maintenance, switches that are off, and every counted build seen this week with the CarPlay switch it reads. It flags any build still on a switch whose builds crash when a trip starts.
- App controls: CarPlay is split into three switches by build: `carplay` (iOS 7–14), `carplay_safe` (15–16) and `carplay_b17` (17+). Place labels and rural detail now note that web 1.0.3+ reads them.
- Registry: iOS 1.0.0 build 17 (`ios-v1.0.0-b17`) and web 1.0.4 build 47. The New York State speed-limit region (NYSDOT, 63,036 segments) can now be switched off.
- Design refresh: calmer surfaces, card headers with a divider, an accent marker on the current page, softer tiles and tables.
- Migration 0019.

## 1.0.0 (build 9) · 2026-11-12

- Registry: iOS 1.0.0 build 11 (`ios-v1.0.0-b11`), public beta build 8; web 1.0.2 build 41. Newer web CI builds marked as test.
- Switches for place labels, flat map for turns and rural map detail; CarPlay and the extended switches note which builds honour them, with an estimated reach (installs on those builds) until apps send `config_keys`.
- Map data: to-do list of airports without Mapbox floor plans.
- Migrations 0017 and 0018 (config readers also list test builds, labelled).

## 1.0.0 (build 8) · 2026-11-12

- Registry shows the public beta build (iOS: build 10 released, public Kova Beta on build 8) and lets editors set it.

## 1.0.0 (build 7) · 2026-11-11

- Errors page: client error reports grouped by message, with page, browser, stack, a 30-day chart and clearing.
- Moderation page: flagged traffic reports (two flags remove one), top flaggers, blocked reporters with block and unblock.
- Map data: which speed-limit sources are authoritative (win over OpenStreetMap) and which are advisory.
- Trustworthy install counts: CI and test builds no longer count. Apps can send `channel`; known web CI builds are marked; System → Install sources lists every build seen with Mark as test / Count it.
- App controls show "last seen reading this" per control and per feature switch, from the `config_keys` apps send.
- Registry: iOS 1.0.0 build 5 released (`ios-v1.0.0-b5`), build 6 pending; pending build and release tag fields.
- Migration 0016.

## 1.0.0 (build 6) · 2026-11-11

- Push notifications for the installed app (iPhone 16.4+ from the Home Screen, Android, desktop): new feedback and new accounts, chosen per device on System → Notifications, with a test button. Migration 0014 and the `tower-push` Edge Function.
- iPhone launch screens (light and dark) for current iPhone sizes; Android home-screen shortcuts (Feedback, Controls, Users, Map data); no tap flashes or rubber-banding in the installed app.
- Speed-limit sources: each import (FDOT state roads, Miami-Dade, Orlando, Seminole and Tampa streets) has its own switch; new regions and sources register themselves on import (migration 0015).
- Coverage: speed limits by county in road miles, and a "Coverage from drives" view (miles by speed-limit source, rural miles, sparse map detail, biggest gaps) fed by the new `report_coverage` endpoint the apps can adopt (migration 0013).

## 1.0.0 (build 5) · 2026-11-11

- Map data page: speed-limit coverage by region (Florida DOT, 15,803 segments in 67 counties), transit by region and agency, indoor venues by kind with Mapbox coverage, the nightly indoor plan cells, and incident feeds. Speed limits and transit can be switched off per region; the database hides that region's rows from every app at once, with no app update.
- Feature switches gain speed limits, traffic colouring, transit, voice guidance, CarPlay and Android Auto. Saving keeps switches this page does not know.
- Platform overrides: switch features off, run maintenance, or post an announcement on iOS, Android or web alone.
- Migration 0012: the new switches and overrides (additive, existing keys unchanged), `data_regions` with restrictive read policies, `admin_map_data()`, and write grants removed from anon on public map data.

## 1.0.0 (build 4) · 2026-11-11

- Tower installs on the iPhone home screen (Share → Add to Home Screen): app icon, full-screen standalone mode, safe areas for the notch and home indicator, and a service worker so it opens instantly.
- Phone layout: bottom tab bar (Home, Users, Feedback with the new-feedback count, Controls, More), refresh button, pull to refresh, and automatic refresh when you come back to the app.
- Email sign-in works inside the home-screen app: paste the link from the email (or type the code once custom email is set up). New accounts are never created from Tower's sign-in.
- System page: "Tower on your iPhone" install steps.

## 1.0.0 (build 3) · 2026-11-09

- Users by platform: active today, 7 and 30 days, signed-in accounts, new installs and all-time installs for the iOS, Android and web apps, with a 30-day daily chart per app (Users page) and the summary on Home. Backed by migration 0011, which logs one row per install per day from each app's launch check-in.
- User profiles list the apps and devices that account has used.

## 1.0.0 (build 2) · 2026-11-09

- Version registry reads the marketing site's live version from kovamaps.com/version.json.
- Local and test builds (build `dev`) no longer count as installs or as the last reported version; they are listed separately.
- "Ahead of registry" flag when a client reports a newer version or build than the one recorded as released.
- Build numbers can only go up, now enforced in the database (migration 0010); web app build is editable.

## 1.0.0 (build 1) · 2026-11-09

First versioned release of the internal console at tower.kovamaps.com.

- Sidebar console with Home, Activity, Users, Feedback, Reports, Venues, Incident feeds, Messages, App controls, System and Admins, plus global search.
- User profiles with account actions (disable, sign out everywhere, delete), notes and tags on every record, and an audit log behind each record's history.
- Remote app controls: maintenance mode, per-platform minimum and latest versions, feature switches, announcement banner, and in-app messages.
- Admin roles (owner, editor, viewer), enforced in the database.
- Version registry: released version and build, latest, minimum supported and last reported client version for iOS, Android, the web app and the marketing site.
- Quality pass: indexes and server-side paging, pages load on demand, report filers hidden from other users, phone-width layout, accessibility 100 in Lighthouse.
- Tower's own version and build in the sidebar footer.
- Database migrations renamed to `supabase/migrations/0003_…` through `0009_version_registry.sql`.
