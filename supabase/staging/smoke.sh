#!/usr/bin/env bash
# HTTP smoke test for migration 0027 and the Tower Edge Functions, against a STAGING project only.
# Read every line before running it. It uploads screenshots and sends test pushes to the staging project.
#
# Environment (all required unless marked optional):
#   STAGING_PROJECT_REF  the staging project's ref (20 lowercase letters/digits; never the production ref)
#   SUPABASE_URL         exactly https://$STAGING_PROJECT_REF.supabase.co (no path, no trailing slash)
#   ANON_KEY             the staging publishable/anon key (the production key in config.js is refused)
#   USER_JWT             access token of an ordinary signed-in staging account
#   OWNER_JWT            access token of a staging owner, aal2 through an approved factor
#   OWNER_AAL1_JWT       access token of the same owner before entering a code (two-factor required on staging)
#   REVOKED_JWT          access token of an account whose admin access was revoked
#   TOWER_ORIGINS        space-separated origins serving Tower, e.g. "https://tower.kovamaps.com https://<user>.github.io"
#   DIGEST_SECRET        optional: the staging digest secret, to check the right secret is accepted
#
# Before any request it checks the ref, the exact origin, the key and every token's issuer, and then refuses
# to go on unless the project itself says it is staging: app_config row kova_environment = "staging", which
# exists on staging only (docs/security-migration.md, "Staging rehearsal"). Redirects are never followed.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
PRODUCTION_REF=fbumdslhguoytlhlrkyr
refuse() { echo "Refusing: $1" >&2; exit 2; }
for v in STAGING_PROJECT_REF SUPABASE_URL ANON_KEY USER_JWT OWNER_JWT OWNER_AAL1_JWT REVOKED_JWT TOWER_ORIGINS; do
    [ -n "${!v:-}" ] || refuse "$v is not set."
done

# 1. Target guard (no network).
[[ "$STAGING_PROJECT_REF" =~ ^[a-z0-9]{20}$ ]] || refuse "STAGING_PROJECT_REF is not a project ref."
[ "$STAGING_PROJECT_REF" != "$PRODUCTION_REF" ] || refuse "STAGING_PROJECT_REF is the production project. Staging only."
origin="https://$STAGING_PROJECT_REF.supabase.co"
[ "$SUPABASE_URL" = "$origin" ] || refuse "SUPABASE_URL must be exactly $origin."
prod_key="$(sed -nE 's/^[[:space:]]*anonKey:[[:space:]]*"([^"]+)".*/\1/p' "$here/../../config.js" 2>/dev/null)"
[ -n "$prod_key" ] || refuse "could not read the production key from config.js to rule it out."
[ "$ANON_KEY" != "$prod_key" ] || refuse "ANON_KEY is the production publishable key from config.js."
# JWT payload claim, or empty. Only base64url-decodes the middle part; nothing is verified or trusted beyond
# the comparison below.
claim() {
    python3 -I -c 'import base64, json, sys
parts = sys.argv[1].split(".")
if len(parts) != 3: sys.exit(1)
p = parts[1] + "=" * (-len(parts[1]) % 4)
v = json.loads(base64.urlsafe_b64decode(p)).get(sys.argv[2])
print("" if v is None else v)' "$1" "$2" 2>/dev/null
}
case "$ANON_KEY" in
    sb_publishable_*) ;;
    *.*.*) [ "$(claim "$ANON_KEY" ref)" = "$STAGING_PROJECT_REF" ] || refuse "ANON_KEY is a JWT for another project (ref claim)." ;;
    *) refuse "ANON_KEY is neither a publishable key nor an anon JWT." ;;
esac
for v in USER_JWT OWNER_JWT OWNER_AAL1_JWT REVOKED_JWT; do
    [ "$(claim "${!v}" iss)" = "$origin/auth/v1" ] || refuse "$v was not issued by $origin/auth/v1."
    ref="$(claim "${!v}" ref)"
    [ -z "$ref" ] || [ "$ref" = "$STAGING_PROJECT_REF" ] || refuse "$v carries ref $ref."
done
for o in $TOWER_ORIGINS; do [[ "$o" =~ ^https://[A-Za-z0-9.-]+$ ]] || refuse "TOWER_ORIGINS entry $o is not an https origin."; done

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
# Every request: -q first so no ~/.curlrc applies, HTTPS only, never follow a redirect.
c() { curl -q -s --proto '=https' --max-redirs 0 "$@"; }
status() { c -o "$tmp/body" -w '%{http_code}' "$@"; }
body() { cat "$tmp/body" 2>/dev/null; }
rest="$origin/rest/v1" fn="$origin/functions/v1" st="$origin/storage/v1"

# 2. The project must say it is staging (one read of app_config, which signed-out apps may read).
code="$(status "$rest/app_config?key=eq.kova_environment&select=value" -H "apikey: $ANON_KEY")"
[ "$code" = 200 ] && [ "$(body | tr -d ' \n')" = '[{"value":"staging"}]' ] \
    || refuse "$origin does not report itself as staging (HTTP $code). Set the kova_environment marker on staging only."

pass=0 fail=0
check() { if [ "$2" = "$3" ]; then echo "ok - $1"; pass=$((pass+1)); else echo "FAIL - $1 (expected $3, got $2)"; fail=$((fail+1)); fi; }

# 3. kova_policy is not reachable through the Data API (not in the exposed schemas).
check "kova_policy helpers are not RPCs" "$(status -X POST "$rest/rpc/feedback_screenshot_slot_open" -H "apikey: $ANON_KEY" -H 'Content-Type: application/json' -d '{"object_name":"x.jpg"}')" 404
check "kova_policy is not an API profile" "$(status -X POST "$rest/rpc/feedback_screenshot_slot_open" -H "apikey: $ANON_KEY" -H 'Content-Profile: kova_policy' -H 'Content-Type: application/json' -d '{"object_name":"x.jpg"}')" 406
check "push_test_allowed is service-role only" "$(status -X POST "$rest/rpc/push_test_allowed" -H "apikey: $ANON_KEY" -H "Authorization: Bearer $USER_JWT" -H 'Content-Type: application/json' -d '{"who":null}')" 403

# 4. request.headers provenance: the configured header yields a fingerprint, and a forged header changes nothing.
# Cloudflare itself refuses a request that already carries cf-connecting-ip (403, "error code: 1000") before it
# reaches the project, so that forgery is sent on its own and counts as stopped either way: refused at the edge,
# or answered with the same fingerprint. A forged x-real-ip does reach the project and must not change it.
ip() { status -X POST "$rest/rpc/admin_request_ip_source" -H "apikey: $ANON_KEY" -H "Authorization: Bearer $OWNER_JWT" -H 'Content-Type: application/json' -d '{}' "$@"; }
plain_code="$(ip)"; plain="$(body)"
cf_code="$(ip -H 'cf-connecting-ip: 192.0.2.1')"; cf_forged="$(body)"
xr_code="$(ip -H 'x-real-ip: 192.0.2.1')"; xr_forged="$(body)"
echo "   ip source: $plain"
header="$(echo "$plain" | sed -nE 's/.*using ([a-z-]+).*/\1/p')"
fp() { echo "$1" | grep -oE "$header [0-9a-f]{8}" | head -1; }
# No `case` inside $( ): macOS's bash 3.2 reads the pattern's `)` as the end of the substitution.
trusted="${header:-none}"
case "$header" in cf-connecting-ip|x-real-ip) trusted=yes ;; esac
if [ "$cf_code" = 403 ] && echo "$cf_forged" | grep -q 'error code: 1000'; then cf_result=stopped
elif [ "$cf_code" = 200 ] && [ -n "$(fp "$plain")" ] && [ "$(fp "$cf_forged")" = "$(fp "$plain")" ]; then cf_result=stopped
else cf_result="HTTP $cf_code: $(echo "$cf_forged" | tr -d '\n' | cut -c1-120)"; fi
check "the IP probe answers (plain, and with a forged x-real-ip)" "$plain_code:$xr_code" "200:200"
check "a trusted IP header is configured" "$trusted" yes
check "the configured header ($header) yields a fingerprint" "$([ -n "$(fp "$plain")" ] && echo yes || echo no)" yes
check "a forged cf-connecting-ip is refused by Cloudflare or leaves the fingerprint alone" "$cf_result" stopped
check "a forged x-real-ip does not change the fingerprint" "$(fp "$xr_forged")" "$(fp "$plain")"

# 5. Screenshot quota over HTTP. Needs an account that uploaded nothing in the past hour (a fresh hour, or a
# fresh account): exactly 10 uploads are stored, then the 11th is refused with the quota's own error. Any other
# refusal (policy, size, type, auth) is a failure, not a quota hit.
printf '\xff\xd8\xff\xe0\x00\x10JFIF\x00\xff\xd9' > "$tmp/shot.jpg"
uploader="$(claim "$USER_JWT" sub)"
stored=() quota=0 other="" codes=""
for i in $(seq 1 11); do
    id="5a0e5a0e-$(uuidgen | tr 'A-Z' 'a-z' | cut -c10-)"
    code="$(status -X POST "$st/object/feedback-screenshots/$id.jpg" -H "apikey: $ANON_KEY" -H "Authorization: Bearer $USER_JWT" -H 'Content-Type: image/jpeg' --data-binary @"$tmp/shot.jpg")"
    codes="$codes $code"
    if { [ "$code" = 200 ] || [ "$code" = 201 ]; } && [ "$quota" = 0 ]; then stored+=("$id.jpg")
    elif [[ "$code" =~ ^[45][0-9][0-9]$ ]] && body | grep -q 'Screenshot upload limit reached'; then quota=$((quota+1))
    else other="$other $code:$(body | tr -d '\n' | cut -c1-120)"; fi
done
echo "   upload codes:$codes"
n_stored=${#stored[@]}
check "exactly 10 uploads stored, then refused by the screenshot quota" "$n_stored:$quota:${other:-none}" "10:1:none"
[ "$n_stored" = 0 ] && [ "$quota" -gt 0 ] && echo "   note: refused from the first upload: this account already uploaded this hour; wait an hour or use a fresh account"
# The three lines that replace checks.sql's placeholders, as they are to be pasted.
echo "   for checks.sql: with smoke_uploader(id) as (values ('$uploader'::uuid)),"
echo "   for checks.sql: smoke_objects(name) as (values $(printf "('%s'), " ${stored[@]+"${stored[@]}"} | sed 's/, $//')),"
echo "   for checks.sql: staging_ref(ref) as (values ('$STAGING_PROJECT_REF')),"

# 6. tower-push: unauthenticated, revoked, password-only and over-limit callers are turned away; an owner's
# first five test pushes in an hour go through (run at most once an hour).
push() { status -X POST "$fn/tower-push" -H 'Content-Type: application/json' -d '{"event":"test"}' "$@"; }
check "tower-push without a token" "$(push -H "Authorization: Bearer $ANON_KEY")" 401
check "tower-push for a revoked admin" "$(push -H "Authorization: Bearer $REVOKED_JWT")" 403
check "tower-push for an owner without the code (two-factor required)" "$(push -H "Authorization: Bearer $OWNER_AAL1_JWT")" 403
codes=""; for i in 1 2 3 4 5 6; do codes="$codes $(push -H "Authorization: Bearer $OWNER_JWT")"; done
check "an owner's first five test pushes in an hour succeed" "$(echo $codes | cut -d' ' -f1-5)" "200 200 200 200 200"
check "the 6th test push in an hour is throttled" "$(echo $codes | cut -d' ' -f6)" 429

# 7. tower-digest: JWT verification off (the cron sends no JWT) and the shared secret required.
code="$(status -X POST "$fn/tower-digest" -H 'Content-Type: application/json' -d '{}')"
check "tower-digest without the secret is refused by the function itself" "$code:$(body | grep -o unauthorized)" "401:unauthorized"
check "tower-digest with a wrong secret" "$(status -X POST "$fn/tower-digest" -H 'x-digest-secret: wrong' -H 'Content-Type: application/json' -d '{}')" 401
if [ -n "${DIGEST_SECRET:-}" ]; then
    check "tower-digest with the staging secret" "$(status -X POST "$fn/tower-digest" -H "x-digest-secret: $DIGEST_SECRET" -H 'Content-Type: application/json' -d '{}')" 200
fi

# 8. Framing: every origin that serves Tower sends frame-ancestors 'none' (or X-Frame-Options DENY).
for o in $TOWER_ORIGINS; do
    h="$(c -I "$o/" | tr 'A-Z' 'a-z')"
    if echo "$h" | grep -q "frame-ancestors 'none'" || echo "$h" | grep -q 'x-frame-options: deny'; then r=sent; else r=missing; fi
    check "framing header on $o" "$r" sent
done

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
