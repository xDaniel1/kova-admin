#!/usr/bin/env bash
# Runs the database tests on a throwaway local Postgres cluster (no Docker or Supabase CLI needed).
#
#   supabase/tests/run.sh            # migrations in this checkout, plus 0021-0026 from the feature branches if fetched
#   supabase/tests/run.sh --main     # migrations in this checkout only
#
# Needs initdb/pg_ctl/psql (Postgres 15+) on PATH or in /opt/homebrew/bin. The cluster lives in a temp
# directory and is removed on exit. Steps: Supabase stand-ins (stubs.sql), the pre-migration base schema
# (fixtures/base_schema.sql), every migration in order, 0027 a second time (rerunnable), the 0027 tests,
# then the rollback, the tests' "rolled back" checks, 0027 again and the tests again.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
export PATH="/opt/homebrew/bin:$PATH"
mode="${1:-all}"

work="$(mktemp -d "${TMPDIR:-/tmp}/kova-pgtest.XXXXXX")"
port=$((54000 + RANDOM % 1000))
cleanup() { [ -n "${KEEP:-}" ] && { echo "KEEP: cluster left running: PGHOST=$work PGPORT=$port"; return; }; pg_ctl -D "$work/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT

initdb -D "$work/data" -U postgres -A trust >/dev/null
pg_ctl -D "$work/data" -o "-p $port -k $work -c listen_addresses=''" -l "$work/log" -w start >/dev/null
export PGHOST="$work" PGPORT="$port" PGUSER=postgres PGDATABASE=postgres
# pg_net is not installable on a plain Postgres; stubs.sql provides net.http_post, so drop that one statement.
prep() { sed -E 's/^create extension if not exists pg_net.*$/-- (pg_net: stubbed in tests)/' "$1" >"$work/current.sql"; }
run() { echo "== $1"; prep "$2"; psql -X -q -v ON_ERROR_STOP=1 -f "$work/current.sql" >"$work/out" 2>&1 || { cat "$work/out"; exit 1; }; grep -E 'WARNING|FAIL' "$work/out" || true; }
run_quiet_notices() { echo "== $1"; prep "$2"; PGOPTIONS='-c client_min_messages=warning' psql -X -q -v ON_ERROR_STOP=1 -f "$work/current.sql" >"$work/out" 2>&1 || { cat "$work/out"; exit 1; }; cat "$work/out"; }

run stubs "$here/stubs.sql"
run "base schema" "$here/fixtures/base_schema.sql"
for f in "$repo"/supabase/migrations/*.sql; do
    case "$f" in *_rollback.sql|*/0027_*) continue ;; esac
    run "$(basename "$f")" "$f"
    case "$f" in */0020_*) run "enforcement_cameras (iOS import schema)" "$here/fixtures/after_0020_cameras.sql" ;; esac
done
if [ "$mode" != "--main" ]; then
    # Migrations that live on feature branches (applied live) but are not on main yet.
    for ref in origin/feat/android-sync origin/feat/ios-b81-sync; do
        git -C "$repo" rev-parse -q --verify "$ref" >/dev/null || { echo "(skipping $ref: not fetched)"; continue; }
        for f in $(git -C "$repo" ls-tree --name-only "$ref" supabase/migrations/ | grep -E '/002[1-6]_' | grep -v rollback); do
            [ -e "$repo/$f" ] && continue
            name="$(basename "$f")"
            [ -e "$work/applied-$name" ] && continue
            git -C "$repo" show "$ref:$f" >"$work/$name"
            run "$name ($ref)" "$work/$name"
            touch "$work/applied-$name"
        done
    done
fi
run "pre-0027 data" "$here/fixtures/before_0027.sql"
run_quiet_notices "0027 (first run)" "$repo/supabase/migrations/0027_security_hardening.sql"
run_quiet_notices "0027 (second run)" "$repo/supabase/migrations/0027_security_hardening.sql"
run_quiet_notices "0027 tests" "$here/0027_security_test.sql"
if [ -f "$repo/supabase/rollback/0027_security_hardening_rollback.sql" ]; then
    run_quiet_notices "0027 rollback" "$repo/supabase/rollback/0027_security_hardening_rollback.sql"
    run_quiet_notices "rollback checks" "$here/0027_rollback_test.sql"
    run "approvals as an earlier 0027 revision left them" "$here/fixtures/earlier_0027_mfa_approvals.sql"
    run_quiet_notices "0027 (after rollback)" "$repo/supabase/migrations/0027_security_hardening.sql"
    q1() { psql -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
    [ "$(q1 "select value from kova_private.settings where key = 'require_admin_mfa'")" = true ] \
        || { echo "FAIL: stale unconfirmed approvals switched two-factor off"; exit 1; }
    [ "$(q1 "select count(*) from kova_private.admin_mfa_approvals where factor_id in ('00000000-0000-0000-0000-00000000e0a2', '00000000-0000-0000-0000-00000000e0a3')")" = 0 ] \
        || { echo "FAIL: stale approvals were kept"; exit 1; }
    echo "ok - stale approvals are dropped and never switch two-factor off"
    # Every owner's active approval unconfirmed: the migration stops and changes nothing.
    owner="$(q1 "select user_id from public.admin_users where role = 'owner' order by user_id limit 1")"
    q1 "delete from public.admin_users where role = 'owner' and user_id <> '$owner';" >/dev/null 2>&1 || true
    q1 "insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('00000000-0000-0000-0000-00000000e0f1', '$owner', 'owner phone', 'verified');
        insert into kova_private.admin_mfa_approvals (factor_id, user_id) values ('00000000-0000-0000-0000-00000000e0f1', '$owner');
        insert into auth.users (id, email, created_at) values ('00000000-0000-0000-0000-00000000e0e1', 'upgrade-editor@kova.test', now() - interval '9 days');
        insert into public.admin_users (user_id, role) values ('00000000-0000-0000-0000-00000000e0e1', 'editor');
        insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('00000000-0000-0000-0000-00000000e0f2', '00000000-0000-0000-0000-00000000e0e1', 'editor phone', 'verified');
        insert into kova_private.admin_mfa_approvals (factor_id, user_id) values ('00000000-0000-0000-0000-00000000e0f2', '00000000-0000-0000-0000-00000000e0e1');" >/dev/null
    prep "$repo/supabase/migrations/0027_security_hardening.sql"
    if PGOPTIONS='-c client_min_messages=warning' psql -X -q -v ON_ERROR_STOP=1 -f "$work/current.sql" >"$work/out" 2>&1; then
        echo "FAIL: 0027 applied although it would lock every owner out"; exit 1
    fi
    grep -q "would lock all owners out" "$work/out" || { cat "$work/out"; exit 1; }
    [ "$(q1 "select value from kova_private.settings where key = 'require_admin_mfa'")" = true ] \
      && [ "$(q1 "select count(*) from kova_private.admin_mfa_approvals where confirmed_at is null and factor_id in ('00000000-0000-0000-0000-00000000e0f1', '00000000-0000-0000-0000-00000000e0f2')")" = 2 ] \
        || { echo "FAIL: the stopped migration changed something"; exit 1; }
    echo "ok - applying over unconfirmed owner approvals stops with the break-glass hint and changes nothing"
    # A disabled (banned) owner with a confirmed approval never counts as the owner who keeps access.
    q1 "insert into auth.users (id, email, created_at, banned_until) values ('00000000-0000-0000-0000-00000000e0b1', 'banned-owner@kova.test', now() - interval '90 days', now() + interval '10 years');
        insert into public.admin_users (user_id, role) values ('00000000-0000-0000-0000-00000000e0b1', 'owner');
        insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('00000000-0000-0000-0000-00000000e0f3', '00000000-0000-0000-0000-00000000e0b1', 'banned phone', 'verified');
        insert into kova_private.admin_mfa_approvals (factor_id, user_id, confirmed_at) values ('00000000-0000-0000-0000-00000000e0f3', '00000000-0000-0000-0000-00000000e0b1', now());" >/dev/null
    if PGOPTIONS='-c client_min_messages=warning' psql -X -q -v ON_ERROR_STOP=1 -f "$work/current.sql" >"$work/out" 2>&1; then
        echo "FAIL: 0027 applied with only a disabled owner holding a confirmed approval"; exit 1
    fi
    grep -q "would lock all owners out" "$work/out" || { cat "$work/out"; exit 1; }
    echo "ok - a disabled owner's confirmed approval does not count: applying still stops"
    q1 "delete from auth.mfa_factors where id = '00000000-0000-0000-0000-00000000e0f3';
        delete from kova_private.admin_mfa_approvals where factor_id = '00000000-0000-0000-0000-00000000e0f3';
        delete from public.admin_users where user_id = '00000000-0000-0000-0000-00000000e0b1';
        delete from auth.users where id = '00000000-0000-0000-0000-00000000e0b1';" >/dev/null
    # A revision that predates confirmed_at: applying stops, and the stop rolls the new column back too.
    q1 "alter table kova_private.admin_mfa_approvals drop column confirmed_at;" >/dev/null
    if PGOPTIONS='-c client_min_messages=warning' psql -X -q -v ON_ERROR_STOP=1 -f "$work/current.sql" >"$work/out" 2>&1; then
        echo "FAIL: 0027 applied over a pre-confirmed_at revision although it would lock every owner out"; exit 1
    fi
    grep -q "would lock all owners out" "$work/out" || { cat "$work/out"; exit 1; }
    [ "$(q1 "select count(*) from information_schema.columns where table_schema = 'kova_private' and table_name = 'admin_mfa_approvals' and column_name = 'confirmed_at'")" = 0 ] \
        || { echo "FAIL: the stopped migration left confirmed_at behind"; exit 1; }
    echo "ok - over a revision without confirmed_at, applying stops and leaves the table as it was"
    # Break-glass A, running the runbook's own SQL (read from docs/security-migration.md, placeholders filled in):
    # add the column if missing, then insert-or-confirm each of the owner's authenticators. The owner also has
    # a second verified authenticator with no approval row at all, so the insert path runs as well as the
    # on-conflict path. Then 0027 applies; two-factor stays required and the editor is named for re-approval.
    doc="$repo/docs/security-migration.md"
    add_column="$(grep -o '`alter table kova_private.admin_mfa_approvals add column if not exists confirmed_at timestamptz;`' "$doc" | tr -d '`')"
    confirm="$(grep -o '`insert into kova_private.admin_mfa_approvals (factor_id, user_id, approved_by, confirmed_at) values .*on conflict (factor_id) do update set confirmed_at = now();`' "$doc" | tr -d '`')"
    [ -n "$add_column" ] && [ -n "$confirm" ] || { echo "FAIL: break-glass A SQL not found in the runbook"; exit 1; }
    q1 "insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('00000000-0000-0000-0000-00000000e0f4', '$owner', 'owner second phone', 'verified');" >/dev/null
    q1 "$add_column" >/dev/null
    for factor in 00000000-0000-0000-0000-00000000e0f1 00000000-0000-0000-0000-00000000e0f4; do
        q1 "$(echo "$confirm" | sed -e "s/<factor id>/$factor/g" -e "s/<your user id>/$owner/g")" >/dev/null
    done
    [ "$(q1 "select count(*) from kova_private.admin_mfa_approvals where user_id = '$owner' and approved_by = '$owner' and confirmed_at is not null and factor_id = '00000000-0000-0000-0000-00000000e0f4'")" = 1 ] \
      && [ "$(q1 "select count(*) from kova_private.admin_mfa_approvals where factor_id = '00000000-0000-0000-0000-00000000e0f1' and confirmed_at is not null")" = 1 ] \
        || { echo "FAIL: the runbook's break-glass SQL did not approve and confirm both authenticators"; exit 1; }
    PGOPTIONS='-c client_min_messages=warning' psql -X -q -v ON_ERROR_STOP=1 -f "$work/current.sql" >"$work/out" 2>&1 || { cat "$work/out"; exit 1; }
    grep -q "00000000-0000-0000-0000-00000000e0e1" "$work/out" && [ "$(q1 "select value from kova_private.settings where key = 'require_admin_mfa'")" = true ] \
        || { cat "$work/out"; echo "FAIL: break-glass re-apply"; exit 1; }
    echo "ok - after the break-glass steps 0027 applies, two-factor stays required, and admins to re-approve are named"
    # A revision from before approvals existed (rounds 1-2): two-factor required, owners with verified factors,
    # no approval rows at all. Applying must stop, not exit 0 with every owner locked out.
    q1 "delete from kova_private.admin_mfa_approvals;" >/dev/null
    if PGOPTIONS='-c client_min_messages=warning' psql -X -q -v ON_ERROR_STOP=1 -f "$work/current.sql" >"$work/out" 2>&1; then
        echo "FAIL: 0027 applied with two-factor required and no approvals, locking every owner out"; exit 1
    fi
    grep -q "would lock all owners out" "$work/out" || { cat "$work/out"; exit 1; }
    [ "$(q1 "select count(*) from kova_private.admin_mfa_approvals")" = 0 ] && [ "$(q1 "select value from kova_private.settings where key = 'require_admin_mfa'")" = true ] \
        || { echo "FAIL: the stopped migration changed something"; exit 1; }
    echo "ok - with two-factor required and no approvals at all, applying stops and changes nothing"
    # The other documented break-glass: the owner switches two-factor off themselves, applies, then approves
    # authenticators and requires two-factor again in Tower.
    q1 "update kova_private.settings set value = 'false' where key = 'require_admin_mfa';" >/dev/null
    PGOPTIONS='-c client_min_messages=warning' psql -X -q -v ON_ERROR_STOP=1 -f "$work/current.sql" >"$work/out" 2>&1 || { cat "$work/out"; exit 1; }
    [ "$(q1 "select value from kova_private.settings where key = 'require_admin_mfa'")" = false ] \
        || { echo "FAIL: applying switched two-factor back on by itself"; exit 1; }
    echo "ok - after the owner switches two-factor off themselves, 0027 applies and leaves it off"
    q1 "delete from auth.mfa_factors where id in ('00000000-0000-0000-0000-00000000e0f1', '00000000-0000-0000-0000-00000000e0f2', '00000000-0000-0000-0000-00000000e0f4');
        delete from public.admin_users where user_id = '00000000-0000-0000-0000-00000000e0e1';
        delete from auth.users where id = '00000000-0000-0000-0000-00000000e0e1';
        delete from kova_private.admin_mfa_approvals where factor_id in ('00000000-0000-0000-0000-00000000e0f1', '00000000-0000-0000-0000-00000000e0f2');
        update kova_private.settings set value = 'false' where key = 'require_admin_mfa';" >/dev/null
    run_quiet_notices "0027 tests (after rollback and re-apply)" "$here/0027_security_test.sql"
fi
echo "== staging checks parse (results only meaningful on staging)"
psql -X -q -v ON_ERROR_STOP=1 -f "$repo/supabase/staging/checks.sql" >/dev/null
bash -n "$repo/supabase/staging/smoke.sh"
echo "== owner race (two sessions)"
bash "$here/0027_owner_race_test.sh"
echo "== report hidden during its author's delete (two sessions)"
bash "$here/0027_report_race_test.sh"
echo "== screenshot quota race (two sessions)"
bash "$here/0027_screenshot_race_test.sh"
echo "== three flags at once (three sessions)"
bash "$here/0027_flag_race_test.sh"
echo "== coverage racing an install's binding (two sessions)"
bash "$here/0027_coverage_race_test.sh"
echo "== MFA approval and admin revocation race (two sessions)"
bash "$here/0027_mfa_race_test.sh"
echo "All database tests passed."
