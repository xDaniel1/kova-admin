#!/usr/bin/env bash
# Feedback WITH a screenshot filed while its account is being deleted, on every deletion path. Each path locks
# the account row first and then takes the screenshot's advisory lock (tombstoning the account's uploads). The
# insert must take its locks in the same order: its bind trigger takes a key-share lock on the account before
# the screenshot lock, so it waits for the deletion instead of holding the screenshot lock while its
# foreign-key check waits on the account (a deadlock, 40P01, when the deletion then asks for the screenshot).
# After each race: no deadlock, the insert fails on the foreign key, nothing of the account's feedback survives,
# and the screenshot is tombstoned and queued for removal.
# Run by run.sh with PGHOST/PGPORT/PGUSER/PGDATABASE pointing at the throwaway cluster, after 0027 is applied.
# REQUIRE_IOS=1 (the full-iOS legs) makes the iOS delete_account_queuing_revocation path mandatory; elsewhere
# it runs only where that function is installed.
set -euo pipefail
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
target='00000000-0000-0000-0000-00000000f5c1'
owner='00000000-0000-0000-0000-00000000f5c2'
session='00000000-0000-0000-0000-00000000f5c3'
other_session='00000000-0000-0000-0000-00000000f5c4'
owner_session='00000000-0000-0000-0000-00000000f5c5'
# Test-only: hold the deleting transaction open just after it sweeps the feedback rows (the account is locked,
# the screenshot not yet), only in a session that asks for it.
q "create schema if not exists racetest;
   create or replace function racetest.pause() returns trigger language plpgsql as \$\$
   begin if current_setting('racetest.pause', true) = 'on' then perform pg_sleep(1.5); end if; return null; end \$\$;
   create trigger racetest_pause after delete on public.feedback for each statement execute function racetest.pause();"
shots=()
cleanup() { q "drop trigger if exists racetest_pause on public.feedback; drop schema if exists racetest cascade;
               delete from public.feedback where message like 'race-shot%';
               delete from public.admin_users where user_id = '$owner'; delete from auth.users where id in ('$target', '$owner');" >/dev/null 2>&1 || true
            for s in "${shots[@]}"; do
              q "delete from storage.objects where bucket_id = 'feedback-screenshots' and name = '$s';
                 delete from kova_private.screenshot_tombstones where name = '$s';
                 delete from public.pending_screenshot_deletions where name = '$s';" >/dev/null 2>&1 || true
            done
            q "delete from kova_private.screenshot_uploads where caller_key = 'u:$target';" >/dev/null 2>&1 || true; }
trap cleanup EXIT

as_user() { # $1 user id, $2 session id
  echo "select set_config('request.jwt.claims', json_build_object('sub', '$1', 'role', 'authenticated', 'aal', 'aal1', 'session_id', '$2')::text, true);
        set local role authenticated;"
}

n=0
race() { # $1 label, $2 deleting statement (run as postgres in a transaction, with the pause on)
  n=$((n + 1))
  local id; id="$(printf '00000000-0000-0000-0000-0000f5d%05d' "$n")"
  local shot="$id.jpg"
  shots+=("$shot")
  q "insert into auth.users (id, email) values ('$target', 'race-shot@kova.test');
     insert into auth.sessions (id, user_id) values ('$session', '$target'), ('$other_session', '$target');
     insert into public.feedback (user_id, kind, message) values ('$target', 'bug', 'race-shot before');
     insert into storage.objects (bucket_id, name, owner, owner_id) values ('feedback-screenshots', '$shot', '$target', '$target');" >/dev/null
  psql -X -q -v ON_ERROR_STOP=1 -c "begin; set local racetest.pause = on; $2 commit;" >"${TMPDIR:-/tmp}/kova-shot-race.$$" 2>&1 &
  local a=$!
  sleep 0.4
  # The app uploaded the screenshot, then files the report naming it, while the deletion holds the account.
  local out rc=0
  out=$(psql -X -q -v ON_ERROR_STOP=1 -c "begin; $(as_user "$target" "$other_session")
        insert into public.feedback (id, user_id, kind, message, contact, screenshot_path)
        values ('$id', '$target', 'bug', 'race-shot during', 'race-shot@kova.test', '$shot');
        commit;" 2>&1) || rc=$?
  local drc=0; wait "$a" || drc=$?
  local dout; dout="$(cat "${TMPDIR:-/tmp}/kova-shot-race.$$")"; rm -f "${TMPDIR:-/tmp}/kova-shot-race.$$"
  if grep -qi 'deadlock' <<<"$out$dout"; then echo "FAIL ($1): deadlock between the report and the deletion: $out $dout"; exit 1; fi
  [ "$drc" = 0 ] || { echo "FAIL ($1): the deletion itself failed: $dout"; exit 1; }
  [ "$(q "select count(*) from auth.users where id = '$target'")" = 0 ] || { echo "FAIL ($1): the account was not deleted"; exit 1; }
  [ "$(q "select count(*) from public.feedback where message like 'race-shot%' or contact = 'race-shot@kova.test' or screenshot_path = '$shot'")" = 0 ] \
    || { echo "FAIL ($1): feedback filed during the deletion survived it"; exit 1; }
  [ "$rc" != 0 ] && grep -q 'violates foreign key constraint' <<<"$out" \
    || { echo "FAIL ($1): the racing report did not fail on the foreign key (rc=$rc): $out"; exit 1; }
  [ "$(q "select count(*) from kova_private.screenshot_tombstones where name = '$shot'")" = 1 ] \
    && [ "$(q "select count(*) from public.pending_screenshot_deletions where name = '$shot'")" = 1 ] \
    || { echo "FAIL ($1): the screenshot was not tombstoned and queued for removal"; exit 1; }
  echo "ok - $1: a report with a screenshot filed during the deletion waits for it, then fails; no deadlock, nothing survives"
}

race "delete_my_account" "$(as_user "$target" "$session") select public.delete_my_account();"

q "insert into auth.users (id, email) values ('$owner', 'race-shot-owner@kova.test');
   insert into public.admin_users (user_id, role) values ('$owner', 'owner');
   insert into auth.sessions (id, user_id) values ('$owner_session', '$owner');" >/dev/null
race "admin_delete_user" "$(as_user "$owner" "$owner_session") select public.admin_delete_user('$target');"

# Supabase Auth's admin API or the dashboard: a plain delete of the account row (its BEFORE trigger sweeps).
race "auth.users delete" "delete from auth.users where id = '$target';"

if [ "$(q "select to_regprocedure('public.delete_account_queuing_revocation(uuid,uuid,text,text,text)') is not null")" = t ]; then
  race "delete_account_queuing_revocation" \
       "select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true); set local role service_role;
        select public.delete_account_queuing_revocation('$target', '$session', 'aal1');"
elif [ -n "${REQUIRE_IOS:-}" ]; then
  echo "FAIL: delete_account_queuing_revocation is not installed on this database"; exit 1
else
  echo "skip - delete_account_queuing_revocation (not installed here; the full-iOS legs run it)"
fi
