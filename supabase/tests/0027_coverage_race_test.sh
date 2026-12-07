#!/usr/bin/env bash
# An install is bound to an account (report_client while signed in) while someone else sends coverage for it.
# The coverage call must wait for the binding (seen in pg_locks, no timing guess) and then be ignored, not slip
# in while the install still reads as unbound. Run by run.sh against the throwaway cluster, after 0027 is applied.
set -euo pipefail
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
owner='00000000-0000-0000-0000-00000000f0d1'
install='dddddddd-0000-0000-0000-00000000f0d2'
q "insert into auth.users (id, email, created_at) values ('$owner', 'race-coverage@kova.test', now() - interval '30 days');"
# Session A: the install's owner checks in (binding it) and keeps the transaction open until session B is seen
# waiting on the install's advisory lock (pg_locks), then commits. If B never waits, A fails the test.
psql -X -q -v ON_ERROR_STOP=1 -c "begin;
  select set_config('request.jwt.claims', json_build_object('sub', '$owner', 'role', 'authenticated')::text, true);
  set local role authenticated;
  select public.report_client('$install', 'ios', '1.0', '1', null, 'production');
  reset role;
  do \$\$ begin
    for i in 1..400 loop
      exit when exists (select 1 from pg_locks where locktype = 'advisory' and not granted and pid <> pg_backend_pid());
      perform pg_sleep(0.025);
    end loop;
    if not exists (select 1 from pg_locks where locktype = 'advisory' and not granted and pid <> pg_backend_pid()) then
      raise exception 'coverage session never waited on the install lock';
    end if;
  end \$\$;
  commit;" >"${TMPDIR:-/tmp}/kova-coverage-race-a.$$" 2>&1 &
a=$!
# Start B only once A holds the install lock (granted advisory lock in another session).
for i in $(seq 1 200); do
  [ "$(q "select count(*) from pg_locks where locktype = 'advisory' and granted and pid <> pg_backend_pid()")" -ge 1 ] && break
  sleep 0.025
done
# Session B: a signed-out caller sends coverage for the same install meanwhile.
psql -X -q -v ON_ERROR_STOP=1 -c "begin;
  select set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
  select set_config('request.headers', json_build_object('cf-connecting-ip', '192.0.2.77')::text, true);
  set local role anon;
  select public.report_coverage('$install', 'ios', '1.0', '[{\"lat\": 40, \"lon\": -74, \"miles\": 5}]'::jsonb);
  commit;" >/dev/null &
b=$!
if ! wait "$a"; then cat "${TMPDIR:-/tmp}/kova-coverage-race-a.$$"; rm -f "${TMPDIR:-/tmp}/kova-coverage-race-a.$$"; wait "$b" || true
  echo "FAIL: coverage did not wait for the install's binding"; exit 1; fi
rm -f "${TMPDIR:-/tmp}/kova-coverage-race-a.$$"
wait "$b"
[ "$(q "select user_id from public.app_clients where install_id = '$install'")" = "$owner" ] \
  || { echo "FAIL: the binding did not commit"; exit 1; }
[ "$(q "select count(*) from public.coverage_cells where install_id = '$install'")" = 0 ] \
  || { echo "FAIL: coverage from another caller slipped in while the install was being bound"; exit 1; }
echo "ok - coverage racing an install's binding waits for it and is then ignored"
q "delete from public.app_client_days where install_id = '$install'; delete from public.app_clients where install_id = '$install'; delete from auth.users where id = '$owner';"
