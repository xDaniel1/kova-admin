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

# An editor decides a hidden report while its author deletes their account: the decision must land on the held
# record (not report success on nothing), and the queue must be empty afterwards.
editor='00000000-0000-0000-0000-00000000f0b3'
q "insert into auth.users (id, email) values ('$author', 'race-author@kova.test'), ('$editor', 'race-editor@kova.test');
   insert into public.admin_users (user_id, role) values ('$editor', 'editor');
   insert into auth.sessions (id, user_id) values ('00000000-0000-0000-0000-00000000f0b4', '$editor');
   insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at, hidden_at, hidden_reason)
   values ('$report', '$author', 'Hazard', 40, -74, now(), now(), 'flags');"
# The audit log is append-only: count this run's entry against what an earlier run on this database left.
audited() { q "select count(*) from public.admin_audit_log where target_id = '$report' and action = 'report_flags_confirmed' and details ->> 'held' = 'true'"; }
audited_before="$(audited)"
psql -X -q -v ON_ERROR_STOP=1 -c "begin; delete from auth.users where id = '$author'; select pg_sleep(1.5); commit;" >/dev/null 2>&1 &
a=$!
sleep 0.4
psql -X -q -v ON_ERROR_STOP=1 -c "begin;
  select set_config('request.jwt.claims', json_build_object('sub', '$editor', 'role', 'authenticated', 'session_id', '00000000-0000-0000-0000-00000000f0b4')::text, true);
  set local role authenticated;
  select public.admin_resolve_flagged_report('$report', 'remove');
  commit;" >/dev/null
wait "$a"
[ "$(q "select count(*) from kova_private.held_reports where report_id = '$report'")" = 0 ] \
  || { echo "FAIL: the decision reported success but the held record is still waiting"; exit 1; }
[ "$(audited)" = $((audited_before + 1)) ] \
  || { echo "FAIL: the decision was not audited against the held record"; exit 1; }
echo "ok - a decision racing the author's account deletion closes the held record"
q "delete from public.admin_users where user_id = '$editor'; delete from auth.users where id = '$editor';"
