#!/usr/bin/env bash
# An approval racing revocation cannot survive and take effect if the account is later re-granted.
set -euo pipefail
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
owner='00000000-0000-0000-0000-00000000f0d1'
editor='00000000-0000-0000-0000-00000000f0d2'
session='00000000-0000-0000-0000-00000000f0d3'
owner_factor='00000000-0000-0000-0000-00000000f0d4'
editor_factor='00000000-0000-0000-0000-00000000f0d5'
# Remove the test's admins afterwards, so the suite can run again on the same database (the full-iOS legs).
cleanup() { q "delete from kova_private.admin_mfa_approvals where user_id in ('$owner', '$editor');
               delete from public.admin_users where user_id in ('$owner', '$editor');
               delete from auth.users where id in ('$owner', '$editor');" >/dev/null 2>&1 || true; }
trap cleanup EXIT
q "insert into auth.users (id, email) values ('$owner', 'mfa-owner@kova.test'), ('$editor', 'mfa-editor@kova.test');
   insert into public.admin_users (user_id, role) values ('$owner', 'owner'), ('$editor', 'editor');
   insert into auth.mfa_factors (id, user_id, status) values ('$owner_factor', '$owner', 'verified'), ('$editor_factor', '$editor', 'verified');
   insert into auth.sessions (id, user_id, aal, factor_id) values ('$session', '$owner', 'aal2', '$owner_factor');
   insert into kova_private.admin_mfa_approvals (factor_id, user_id) values ('$owner_factor', '$owner');"
psql -X -q -v ON_ERROR_STOP=1 -c "begin;
    delete from public.admin_users where user_id = '$editor';
    select pg_sleep(1.5);
    commit;" >/dev/null &
a=$!
sleep 0.4
if output="$(q "begin;
    select set_config('request.jwt.claims', json_build_object('sub', '$owner', 'role', 'authenticated', 'session_id', '$session', 'aal', 'aal2')::text, true);
    set local role authenticated;
    select public.admin_approve_mfa_factor('$editor_factor');
    commit;" 2>&1)"; then
    wait "$a"
    echo "FAIL: an approval committed after its admin membership was revoked"
    exit 1
fi
wait "$a"
[[ "$output" == *"foreign key constraint"* || "$output" == *"No such verified authenticator"* ]]
q "insert into public.admin_users (user_id, role) values ('$editor', 'editor');"
[ "$(q "select count(*) from kova_private.admin_mfa_approvals where user_id = '$editor';")" = 0 ]
echo "ok - MFA approval racing revocation does not survive re-grant"
