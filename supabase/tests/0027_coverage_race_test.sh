#!/usr/bin/env bash
# An install is bound to an account (report_client while signed in) while someone else sends coverage for it.
# The coverage call must wait for the binding and then be ignored, not slip in while the install still reads as
# unbound. Run by run.sh against the throwaway cluster, after 0027 is applied.
set -euo pipefail
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
owner='00000000-0000-0000-0000-00000000f0d1'
install='dddddddd-0000-0000-0000-00000000f0d2'
q "insert into auth.users (id, email, created_at) values ('$owner', 'race-coverage@kova.test', now() - interval '30 days');"
# Session A: the install's owner checks in (binding it) and holds the transaction open.
psql -X -q -v ON_ERROR_STOP=1 -c "begin;
  select set_config('request.jwt.claims', json_build_object('sub', '$owner', 'role', 'authenticated')::text, true);
  set local role authenticated;
  select public.report_client('$install', 'ios', '1.0', '1', null, 'production');
  select pg_sleep(1.5);
  commit;" >/dev/null &
a=$!
sleep 0.4
# Session B: a signed-out caller sends coverage for the same install meanwhile.
psql -X -q -v ON_ERROR_STOP=1 -c "begin;
  select set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
  select set_config('request.headers', json_build_object('cf-connecting-ip', '192.0.2.77')::text, true);
  set local role anon;
  select public.report_coverage('$install', 'ios', '1.0', '[{\"lat\": 40, \"lon\": -74, \"miles\": 5}]'::jsonb);
  commit;" >/dev/null
wait "$a"
[ "$(q "select user_id from public.app_clients where install_id = '$install'")" = "$owner" ] \
  || { echo "FAIL: the binding did not commit"; exit 1; }
[ "$(q "select count(*) from public.coverage_cells where install_id = '$install'")" = 0 ] \
  || { echo "FAIL: coverage from another caller slipped in while the install was being bound"; exit 1; }
echo "ok - coverage racing an install's binding waits for it and is then ignored"
q "delete from public.app_client_days where install_id = '$install'; delete from public.app_clients where install_id = '$install'; delete from auth.users where id = '$owner';"
