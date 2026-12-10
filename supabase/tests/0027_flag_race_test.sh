#!/usr/bin/env bash
# Three accounts flag one report at the same moment, each transaction still open while the next arrives. The
# third flag must hide the report: flags on one report take turns, so its trigger counts the two before it.
# The flag limiter's shared counter row happens to serialise flaggers too, so a second check holds the report's
# row lock directly and confirms a flag waits for it (the guard's own lock, independent of the limiter).
set -euo pipefail
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
author='00000000-0000-0000-0000-00000000f0e0'
report='00000000-0000-0000-0000-00000000f0ef'
flaggers=(00000000-0000-0000-0000-00000000f0e1 00000000-0000-0000-0000-00000000f0e2 00000000-0000-0000-0000-00000000f0e3)
q "insert into auth.users (id, email, created_at) values ('$author', 'flag-author@kova.test', now() - interval '3 days'),
     ('${flaggers[0]}', 'flag-1@kova.test', now() - interval '3 days'), ('${flaggers[1]}', 'flag-2@kova.test', now() - interval '3 days'),
     ('${flaggers[2]}', 'flag-3@kova.test', now() - interval '3 days');
   insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at) values ('$report', '$author', 'Hazard', 40, -74, now());"
flag() {  # $1 user, $2 seconds to hold the transaction open after flagging
    psql -X -q -v ON_ERROR_STOP=1 -c "begin;
      select set_config('request.jwt.claims', json_build_object('sub', '$1', 'role', 'authenticated')::text, true);
      set local role authenticated;
      insert into public.traffic_report_flags (report_id, flagged_by) values ('$report', '$1');
      select pg_sleep($2);
      commit;" >/dev/null
}
flag "${flaggers[0]}" 1 & a=$!
sleep 0.2
flag "${flaggers[1]}" 1 & b=$!
sleep 0.2
flag "${flaggers[2]}" 0
wait "$a" "$b"
[ "$(q "select count(*) from public.traffic_report_flags where report_id = '$report'")" = 3 ] \
  || { echo "FAIL: not every flag was recorded"; exit 1; }
[ "$(q "select count(*) from kova_private.traffic_reports where id = '$report' and hidden_at is not null")" = 1 ] \
  || { echo "FAIL: three concurrent flags left the report visible"; exit 1; }
echo "ok - three flags arriving together hide the report"
report2='00000000-0000-0000-0000-00000000f0ee'
q "insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at) values ('$report2', '$author', 'Hazard', 40, -74, now());"
psql -X -q -v ON_ERROR_STOP=1 -c "begin; select 1 from kova_private.traffic_reports where id = '$report2' for no key update; select pg_sleep(1.2); commit;" >/dev/null & a=$!
sleep 0.3
waited="$(q "begin;
  select set_config('kova.t0', clock_timestamp()::text, true);
  select set_config('request.jwt.claims', json_build_object('sub', '${flaggers[0]}', 'role', 'authenticated')::text, true);
  set local role authenticated;
  insert into public.traffic_report_flags (report_id, flagged_by) values ('$report2', '${flaggers[0]}');
  select clock_timestamp() - current_setting('kova.t0')::timestamptz > interval '0.6 seconds';
  commit;" | tail -1)"
wait "$a"
[ "$waited" = t ] || { echo "FAIL: a flag did not wait for the report's row lock"; exit 1; }
echo "ok - a flag takes the report's row lock before counting"
q "delete from auth.users where id in ('$author', '${flaggers[0]}', '${flaggers[1]}', '${flaggers[2]}');
   delete from kova_private.held_reports where report_id = '$report';"
