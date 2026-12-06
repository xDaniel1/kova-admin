#!/usr/bin/env bash
# A report is hidden by its third flag while its author deletes it: the author's delete waits on the row, then
# must see the report as hidden and keep it. Run by run.sh with PGHOST/PGPORT/PGUSER/PGDATABASE pointing at the
# throwaway cluster, after 0027 is applied.
set -euo pipefail
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
author='00000000-0000-0000-0000-00000000f0b1'
report='00000000-0000-0000-0000-00000000f0b2'
q "insert into auth.users (id, email) values ('$author', 'race-author@kova.test');
   insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at) values ('$report', '$author', 'Hazard', 40, -74, now());"
# Session A hides the report (as the third flag's trigger does) and holds its transaction open.
psql -X -q -v ON_ERROR_STOP=1 -c "begin; update kova_private.traffic_reports set hidden_at = now(), hidden_reason = 'flags' where id = '$report'; select pg_sleep(1.5); commit;" >/dev/null 2>&1 &
a=$!
sleep 0.4
# Session B is the author deleting it through the view, as the apps do.
psql -X -q -v ON_ERROR_STOP=1 -c "begin;
  select set_config('request.jwt.claims', json_build_object('sub', '$author', 'role', 'authenticated')::text, true);
  set local role authenticated;
  delete from public.traffic_reports where id = '$report';
  commit;" >/dev/null
wait "$a"
[ "$(q "select count(*) from kova_private.traffic_reports where id = '$report' and hidden_at is not null")" = 1 ] \
  || { echo "FAIL: the author deleted a report that was hidden while the delete waited"; exit 1; }
echo "ok - a report hidden while its author's delete waits is kept for review"
q "delete from auth.users where id = '$author'; delete from kova_private.held_reports where report_id = '$report';"
