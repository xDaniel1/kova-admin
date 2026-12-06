#!/usr/bin/env bash
# HTTP smoke test for migration 0027 and the Tower Edge Functions, against a STAGING project only.
# Read every line before running it. It uploads screenshots and sends test pushes to the staging project.
#
# Environment (all required unless marked optional):
#   SUPABASE_URL       https://<staging-ref>.supabase.co   (refuses the production ref)
#   ANON_KEY           the staging publishable/anon key
#   USER_JWT           access token of an ordinary signed-in staging account
#   OWNER_JWT          access token of a staging owner, aal2 through an approved factor
#   OWNER_AAL1_JWT     access token of the same owner before entering a code (two-factor required on staging)
#   REVOKED_JWT        access token of an account whose admin access was revoked
#   TOWER_ORIGINS      space-separated origins serving Tower, e.g. "https://tower.kovamaps.com https://<user>.github.io"
#   DIGEST_SECRET      optional: the staging digest secret, to check the right secret is accepted
set -uo pipefail
: "${SUPABASE_URL:?}" "${ANON_KEY:?}" "${USER_JWT:?}" "${OWNER_JWT:?}" "${OWNER_AAL1_JWT:?}" "${REVOKED_JWT:?}" "${TOWER_ORIGINS:?}"
case "$SUPABASE_URL" in *fbumdslhguoytlhlrkyr*) echo "Refusing: that is the production project. Staging only."; exit 2 ;; esac
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
pass=0 fail=0
check() { if [ "$2" = "$3" ]; then echo "ok - $1"; pass=$((pass+1)); else echo "FAIL - $1 (expected $3, got $2)"; fail=$((fail+1)); fi; }
status() { curl -s -o $tmp/body -w '%{http_code}' "$@"; }
body() { cat $tmp/body 2>/dev/null; }
rest="$SUPABASE_URL/rest/v1" fn="$SUPABASE_URL/functions/v1" st="$SUPABASE_URL/storage/v1"

# 1. kova_policy is not reachable through the Data API (not in the exposed schemas).
check "kova_policy helpers are not RPCs" "$(status -X POST "$rest/rpc/feedback_screenshot_slot_open" -H "apikey: $ANON_KEY" -H 'Content-Type: application/json' -d '{"object_name":"x.jpg"}')" 404
check "kova_policy is not an API profile" "$(status -X POST "$rest/rpc/feedback_screenshot_slot_open" -H "apikey: $ANON_KEY" -H 'Content-Profile: kova_policy' -H 'Content-Type: application/json' -d '{"object_name":"x.jpg"}')" 406
check "push_test_allowed is service-role only" "$(status -X POST "$rest/rpc/push_test_allowed" -H "apikey: $ANON_KEY" -H "Authorization: Bearer $USER_JWT" -H 'Content-Type: application/json' -d '{"who":null}')" 403

# 2. request.headers provenance: a forged cf-connecting-ip must not change the fingerprint the database sees.
ip() { curl -s -X POST "$rest/rpc/admin_request_ip_source" -H "apikey: $ANON_KEY" -H "Authorization: Bearer $OWNER_JWT" -H 'Content-Type: application/json' -d '{}' "$@"; }
plain="$(ip)"; forged="$(ip -H 'cf-connecting-ip: 192.0.2.1' -H 'x-real-ip: 192.0.2.1')"
echo "   ip source: $plain"
check "a forged cf-connecting-ip does not change what the database sees" "$(echo "$forged" | grep -o 'cf-connecting-ip [0-9a-f-]*')" "$(echo "$plain" | grep -o 'cf-connecting-ip [0-9a-f-]*')"

# 3. Screenshot quota over HTTP: 10 uploads an hour for one account, the 11th refused by Storage.
printf '\xff\xd8\xff\xe0\x00\x10JFIF\x00\xff\xd9' > $tmp/shot.jpg
codes=""
for i in $(seq 1 11); do
    id="$(uuidgen | tr 'A-Z' 'a-z')"
    codes="$codes $(status -X POST "$st/object/feedback-screenshots/$id.jpg" -H "apikey: $ANON_KEY" -H "Authorization: Bearer $USER_JWT" -H 'Content-Type: image/jpeg' --data-binary @$tmp/shot.jpg)"
done
echo "   upload codes:$codes"
check "the 11th signed-in upload in an hour is refused" "$(echo $codes | awk '{print ($11 >= 400 && $10 < 300) ? "refused" : "not refused"}')" refused

# 4. tower-push: unauthenticated, revoked, password-only and over-limit callers are turned away.
push() { status -X POST "$fn/tower-push" -H 'Content-Type: application/json' -d '{"event":"test"}' "$@"; }
check "tower-push without a token" "$(push -H "Authorization: Bearer $ANON_KEY")" 401
check "tower-push for a revoked admin" "$(push -H "Authorization: Bearer $REVOKED_JWT")" 403
check "tower-push for an owner without the code (two-factor required)" "$(push -H "Authorization: Bearer $OWNER_AAL1_JWT")" 403
last=""; for i in 1 2 3 4 5 6; do last="$(push -H "Authorization: Bearer $OWNER_JWT")"; done
check "the 6th test push in an hour is throttled" "$last" 429

# 5. tower-digest: JWT verification off (the cron sends no JWT) and the shared secret required.
code="$(status -X POST "$fn/tower-digest" -H 'Content-Type: application/json' -d '{}')"
check "tower-digest without the secret is refused by the function itself" "$code:$(body | grep -o unauthorized)" "401:unauthorized"
check "tower-digest with a wrong secret" "$(status -X POST "$fn/tower-digest" -H 'x-digest-secret: wrong' -H 'Content-Type: application/json' -d '{}')" 401
if [ -n "${DIGEST_SECRET:-}" ]; then
    check "tower-digest with the staging secret" "$(status -X POST "$fn/tower-digest" -H "x-digest-secret: $DIGEST_SECRET" -H 'Content-Type: application/json' -d '{}')" 200
fi

# 6. Framing: every origin that serves Tower sends frame-ancestors 'none' (or X-Frame-Options DENY).
for o in $TOWER_ORIGINS; do
    h="$(curl -sI "$o/" | tr 'A-Z' 'a-z')"
    if echo "$h" | grep -q "frame-ancestors 'none'" || echo "$h" | grep -q 'x-frame-options: deny'; then r=sent; else r=missing; fi
    check "framing header on $o" "$r" sent
done

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
