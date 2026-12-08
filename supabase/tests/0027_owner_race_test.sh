#!/usr/bin/env bash
# Two sessions remove the last two owners at the same time; exactly one may succeed. Run by run.sh with
# PGHOST/PGPORT/PGUSER/PGDATABASE pointing at the throwaway cluster, after 0027 is applied.
set -euo pipefail
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
q "insert into auth.users (id, email) values ('00000000-0000-0000-0000-00000000f0a1', 'race-a@kova.test'), ('00000000-0000-0000-0000-00000000f0a2', 'race-b@kova.test');
   insert into public.admin_users (user_id, role) values ('00000000-0000-0000-0000-00000000f0a1', 'owner'), ('00000000-0000-0000-0000-00000000f0a2', 'owner');
   create table if not exists public._saved_owners as select user_id from public.admin_users where false;
   insert into public._saved_owners select user_id from public.admin_users where role = 'owner' and user_id not in ('00000000-0000-0000-0000-00000000f0a1', '00000000-0000-0000-0000-00000000f0a2');
   update public.admin_users set role = 'editor' where user_id in (select user_id from public._saved_owners);"
[ "$(q "select count(*) from public.admin_users where role = 'owner'")" = 2 ] || { echo "FAIL: race setup"; exit 1; }
# Session A deletes owner A and holds its transaction open; session B deletes owner B meanwhile.
psql -X -q -v ON_ERROR_STOP=1 -c "begin; delete from auth.users where id = '00000000-0000-0000-0000-00000000f0a1'; select pg_sleep(1.5); commit;" >/dev/null 2>&1 &
a=$!
sleep 0.4
b_out="$(psql -X -q -v ON_ERROR_STOP=1 -c "delete from auth.users where id = '00000000-0000-0000-0000-00000000f0a2';" 2>&1 || true)"
wait "$a" || true
owners="$(q "select count(*) from public.admin_users where role = 'owner'")"
echo "$b_out" | grep -q "at least one owner" || { echo "FAIL: the second concurrent owner removal was not refused: $b_out"; exit 1; }
[ "$owners" = 1 ] || { echo "FAIL: $owners owners left after the race"; exit 1; }
echo "ok - two owners leaving at once: one is refused, one owner remains"
# Put things back.
q "update public.admin_users set role = 'owner' where user_id in (select user_id from public._saved_owners);
   delete from auth.users where id in ('00000000-0000-0000-0000-00000000f0a1', '00000000-0000-0000-0000-00000000f0a2');
   drop table public._saved_owners;"
