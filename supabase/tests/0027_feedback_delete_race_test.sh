#!/usr/bin/env bash
# Feedback filed while its account is being deleted: the deletion locks the account row before sweeping the
# feedback, so the new row's foreign-key check waits for the deletion and then fails. Without the lock the row
# lands between the sweep and the account delete and survives with user_id set to null (text and contact kept).
# Run by run.sh with PGHOST/PGPORT/PGUSER/PGDATABASE pointing at the throwaway cluster, after 0027 is applied.
set -euo pipefail
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
target='00000000-0000-0000-0000-00000000f0c1'
owner='00000000-0000-0000-0000-00000000f0c2'
session='00000000-0000-0000-0000-00000000f0c3'
other_session='00000000-0000-0000-0000-00000000f0c4'
owner_session='00000000-0000-0000-0000-00000000f0c5'
# Test-only: hold the deleting transaction open just after it sweeps the feedback (between the sweep and the
# account delete), only in a session that asks for it.
q "create schema if not exists racetest;
   create or replace function racetest.pause() returns trigger language plpgsql as \$\$
   begin if current_setting('racetest.pause', true) = 'on' then perform pg_sleep(1.5); end if; return null; end \$\$;
   create trigger racetest_pause after delete on public.feedback for each statement execute function racetest.pause();"
cleanup() { q "drop trigger if exists racetest_pause on public.feedback; drop schema if exists racetest cascade;
               delete from public.feedback where message like 'race-filed%';
               delete from public.admin_users where user_id = '$owner'; delete from auth.users where id in ('$target', '$owner');" >/dev/null 2>&1 || true; }
trap cleanup EXIT

as_user() { # $1 user id, $2 session id
  echo "select set_config('request.jwt.claims', json_build_object('sub', '$1', 'role', 'authenticated', 'aal', 'aal1', 'session_id', '$2')::text, true);
        set local role authenticated;"
}

race() { # $1 label, $2 deleting statement (run as postgres in a transaction, with the pause on)
  q "insert into auth.users (id, email) values ('$target', 'race-feedback@kova.test');
     insert into auth.sessions (id, user_id) values ('$session', '$target'), ('$other_session', '$target');
     insert into public.feedback (user_id, kind, message, contact) values ('$target', 'bug', 'race-filed before', 'race-feedback@kova.test');"
  psql -X -q -v ON_ERROR_STOP=1 -c "begin; set local racetest.pause = on; $2 commit;" >/dev/null 2>&1 &
  local a=$!
  sleep 0.4
  # The same person, on another device, sends feedback while the deletion is between its sweep and the delete.
  local out rc=0
  out=$(psql -X -q -v ON_ERROR_STOP=1 -c "begin; $(as_user "$target" "$other_session")
        insert into public.feedback (user_id, kind, message, contact) values ('$target', 'bug', 'race-filed during', 'race-feedback@kova.test');
        commit;" 2>&1) || rc=$?
  wait "$a" || { echo "FAIL ($1): the deletion itself failed"; exit 1; }
  [ "$(q "select count(*) from auth.users where id = '$target'")" = 0 ] || { echo "FAIL ($1): the account was not deleted"; exit 1; }
  [ "$(q "select count(*) from public.feedback where message like 'race-filed%' or contact = 'race-feedback@kova.test'")" = 0 ] \
    || { echo "FAIL ($1): feedback filed during the deletion survived it"; exit 1; }
  [ "$rc" != 0 ] && grep -q 'violates foreign key constraint' <<<"$out" \
    || { echo "FAIL ($1): the racing insert did not fail on the foreign key (rc=$rc): $out"; exit 1; }
  echo "ok - $1: feedback filed during the deletion waits for it, then fails; nothing survives"
}

race "delete_my_account" "$(as_user "$target" "$session") select public.delete_my_account();"

q "insert into auth.users (id, email) values ('$owner', 'race-owner@kova.test');
   insert into public.admin_users (user_id, role) values ('$owner', 'owner');
   insert into auth.sessions (id, user_id) values ('$owner_session', '$owner');"
race "admin_delete_user" "$(as_user "$owner" "$owner_session") select public.admin_delete_user('$target');"
