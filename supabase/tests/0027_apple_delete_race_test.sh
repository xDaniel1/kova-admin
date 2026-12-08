#!/usr/bin/env bash
# Sign in with Apple linked to an account while it is being deleted. Both deletion RPCs (delete_my_account and
# Tower's admin_delete_user) lock the account row before checking for an Apple identity, so a link in flight
# (its foreign-key check holds a key-share lock on the row) finishes first and the check then sees it: the
# deletion is refused and goes to the delete-account function, which revokes the Apple grant. Checked the
# other way round, the deletion would see no identity, wait for the lock, and delete the account and its new
# Apple identity without revoking anything.
# Run by run.sh with PGHOST/PGPORT/PGUSER/PGDATABASE pointing at the throwaway cluster, after 0027 is applied.
set -euo pipefail
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
target='00000000-0000-0000-0000-00000000a9c1'
owner='00000000-0000-0000-0000-00000000a9c2'
session='00000000-0000-0000-0000-00000000a9c3'
owner_session='00000000-0000-0000-0000-00000000a9c5'
# The Apple refusal applies where the iOS delete-account function is installed. Over the full iOS schema it is;
# elsewhere a stand-in with its signature is made for this test and removed afterwards.
stub=0
if [ "$(q "select to_regprocedure('public.delete_account_queuing_revocation(uuid,uuid,text,text,text)') is null")" = t ]; then
  stub=1
  q "create function public.delete_account_queuing_revocation(target uuid, caller_session_id uuid, caller_aal text, apple_client_id text default null, apple_refresh_token text default null)
     returns uuid language sql security definer set search_path = '' as \$\$ select null::uuid \$\$;
     revoke all on function public.delete_account_queuing_revocation(uuid, uuid, text, text, text) from public, anon, authenticated;" >/dev/null
fi
cleanup() { q "delete from public.admin_users where user_id = '$owner'; delete from auth.users where id in ('$target', '$owner');" >/dev/null 2>&1 || true
            [ "$stub" = 1 ] && q "drop function if exists public.delete_account_queuing_revocation(uuid, uuid, text, text, text);" >/dev/null 2>&1 || true; }
trap cleanup EXIT

as_user() { # $1 user id, $2 session id
  echo "select set_config('request.jwt.claims', json_build_object('sub', '$1', 'role', 'authenticated', 'aal', 'aal1', 'session_id', '$2')::text, true);
        set local role authenticated;"
}

race() { # $1 label, $2 deleting statement
  q "insert into auth.users (id, email) values ('$target', 'race-apple@kova.test');
     insert into auth.sessions (id, user_id) values ('$session', '$target');" >/dev/null
  # Supabase Auth links Apple to the account: the identity insert holds its key-share lock for a moment.
  psql -X -q -v ON_ERROR_STOP=1 -c "begin; insert into auth.identities (user_id, provider) values ('$target', 'apple'); select pg_sleep(1.5); commit;" >/dev/null 2>&1 &
  local a=$!
  sleep 0.4
  local out rc=0
  out=$(psql -X -q -v ON_ERROR_STOP=1 -c "begin; $2 commit;" 2>&1) || rc=$?
  wait "$a" || { echo "FAIL ($1): linking the Apple identity failed"; exit 1; }
  [ "$rc" != 0 ] && grep -qi 'apple' <<<"$out" \
    || { echo "FAIL ($1): the deletion did not refuse the Apple account linked while it waited (rc=$rc): $out"; exit 1; }
  [ "$(q "select count(*) from auth.users where id = '$target'")" = 1 ] && [ "$(q "select count(*) from auth.identities where user_id = '$target' and provider = 'apple'")" = 1 ] \
    || { echo "FAIL ($1): the account or its Apple identity was deleted without revoking the grant"; exit 1; }
  q "delete from auth.users where id = '$target';" >/dev/null
  echo "ok - $1: an Apple identity linked while the deletion waits is seen, and the deletion is refused"
}

race "delete_my_account" "$(as_user "$target" "$session") select public.delete_my_account();"

q "insert into auth.users (id, email) values ('$owner', 'race-apple-owner@kova.test');
   insert into public.admin_users (user_id, role) values ('$owner', 'owner');
   insert into auth.sessions (id, user_id) values ('$owner_session', '$owner');" >/dev/null
race "admin_delete_user" "$(as_user "$owner" "$owner_session") select public.admin_delete_user('$target');"
