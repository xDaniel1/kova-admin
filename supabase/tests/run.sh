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
    [ "$(psql -X -q -t -A -c "select value from kova_private.settings where key = 'require_admin_mfa'")" = false ] \
        || { echo "FAIL: re-applying over unconfirmed approvals left two-factor required"; exit 1; }
    echo "ok - re-applying over unconfirmed approvals switches two-factor off instead of locking admins out"
    psql -X -q -c "delete from kova_private.admin_mfa_approvals where confirmed_at is null and factor_id = '00000000-0000-0000-0000-00000000e0a3'" >/dev/null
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
echo "== MFA approval and admin revocation race (two sessions)"
bash "$here/0027_mfa_race_test.sh"
echo "All database tests passed."
