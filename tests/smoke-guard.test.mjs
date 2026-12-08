// supabase/staging/smoke.sh must refuse anything that is not the named staging project before it makes a
// single request. Runs the script with a stub curl on PATH that records every call; no network is used.
import { spawnSync } from 'node:child_process';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, chmodSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';

const repo = join(dirname(fileURLToPath(import.meta.url)), '..');
const script = join(repo, 'supabase/staging/smoke.sh');
const prodKey = /anonKey:\s*"([^"]+)"/.exec(readFileSync(join(repo, 'config.js'), 'utf8'))[1];
const work = mkdtempSync(join(tmpdir(), 'kova-smoke-guard-'));
const log = join(work, 'curl.log');
writeFileSync(join(work, 'curl'), `#!/bin/sh
echo "$*" >> "${log}"
out=""; upload=""; for a in "$@"; do case "$a" in */storage/v1/object/*) upload=1 ;; esac; done
while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
body="$STUB_BODY"; code="$STUB_CODE"
if [ -n "$upload" ] && [ -n "\${STUB_QUOTA_AFTER:-}" ]; then
  n=$(( $(cat "${log}.uploads" 2>/dev/null || echo 0) + 1 )); echo "$n" > "${log}.uploads"
  if [ "$n" -gt "$STUB_QUOTA_AFTER" ]; then code=\${STUB_REFUSAL_CODE:-400}; body="\${STUB_REFUSAL_BODY:-{\"statusCode\":\"400\",\"error\":\"Error\",\"message\":\"Screenshot upload limit reached\"}}"; fi
fi
[ -n "$out" ] && printf '%s' "$body" > "$out"
printf '%s' "$code"
`);
chmodSync(join(work, 'curl'), 0o755);

const STAGING = 'abcdefghijklmnopqrst';
const b64 = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
const jwt = (payload) => `${b64({ alg: 'HS256', typ: 'JWT' })}.${b64(payload)}.sig`;
const good = (ref = STAGING) => jwt({ iss: `https://${ref}.supabase.co/auth/v1`, sub: '00000000-0000-0000-0000-0000000000aa', role: 'authenticated' });
const base = () => ({
  STAGING_PROJECT_REF: STAGING,
  SUPABASE_URL: `https://${STAGING}.supabase.co`,
  ANON_KEY: 'sb_publishable_stagingkeyonly',
  USER_JWT: good(), OWNER_JWT: good(), OWNER_AAL1_JWT: good(), REVOKED_JWT: good(),
  TOWER_ORIGINS: 'https://tower.example.org',
});
function run(env, stub = { STUB_CODE: '200', STUB_BODY: '[]' }) {
  rmSync(log, { force: true }); rmSync(log + '.uploads', { force: true });
  const r = spawnSync('bash', [script], { env: { PATH: `${work}:/usr/bin:/bin:/opt/homebrew/bin`, ...env, ...stub }, encoding: 'utf8' });
  return { code: r.status, err: r.stderr, out: r.stdout, calls: existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n') : [] };
}

let n = 0;
function refusesOffline(name, change, reason) {
  const r = run({ ...base(), ...change });
  assert.equal(r.code, 2, `${name}: exit 2 (got ${r.code}: ${r.err})`);
  assert.match(r.err, reason, `${name}: reason`);
  assert.equal(r.calls.length, 0, `${name}: no request made`);
  console.log(`ok - refused before any request: ${name}`); n++;
}

refusesOffline('no STAGING_PROJECT_REF', { STAGING_PROJECT_REF: '' }, /STAGING_PROJECT_REF is not set/);
refusesOffline('production ref as the staging ref', { STAGING_PROJECT_REF: 'fbumdslhguoytlhlrkyr', SUPABASE_URL: 'https://fbumdslhguoytlhlrkyr.supabase.co' }, /production project/);
refusesOffline('production URL', { SUPABASE_URL: 'https://fbumdslhguoytlhlrkyr.supabase.co' }, /must be exactly/);
refusesOffline('look-alike host', { SUPABASE_URL: `https://${STAGING}.supabase.co.evil.example` }, /must be exactly/);
refusesOffline('plain http', { SUPABASE_URL: `http://${STAGING}.supabase.co` }, /must be exactly/);
refusesOffline('trailing path', { SUPABASE_URL: `https://${STAGING}.supabase.co/rest/v1` }, /must be exactly/);
refusesOffline('custom domain fronting another project', { SUPABASE_URL: 'https://api.kovamaps.com' }, /must be exactly/);
refusesOffline('the production publishable key from config.js', { ANON_KEY: prodKey }, /production publishable key/);
refusesOffline('an anon JWT for another project', { ANON_KEY: jwt({ ref: 'fbumdslhguoytlhlrkyr', role: 'anon' }) }, /another project/);
refusesOffline('a user token issued by production', { OWNER_JWT: good('fbumdslhguoytlhlrkyr') }, /OWNER_JWT was not issued/);
refusesOffline('a token that is not a JWT', { REVOKED_JWT: 'not-a-token' }, /REVOKED_JWT was not issued/);
refusesOffline('a token carrying a production ref claim', { USER_JWT: jwt({ iss: `https://${STAGING}.supabase.co/auth/v1`, ref: 'fbumdslhguoytlhlrkyr' }) }, /carries ref/);
refusesOffline('a non-https Tower origin', { TOWER_ORIGINS: 'http://tower.example.org' }, /not an https origin/);

// Everything well-formed: exactly one request (the staging marker), HTTPS-only and without following redirects,
// and the run stops when the project does not say it is staging.
for (const [label, stub] of [['no marker row', { STUB_CODE: '200', STUB_BODY: '[]' }],
                             ['marker says production', { STUB_CODE: '200', STUB_BODY: '[{"value":"production"}]' }],
                             ['a redirect', { STUB_CODE: '301', STUB_BODY: '' }]]) {
  const r = run(base(), stub);
  assert.equal(r.code, 2, `${label}: exit 2`);
  assert.match(r.err, /does not report itself as staging/);
  assert.equal(r.calls.length, 1, `${label}: only the marker read`);
  assert.match(r.calls[0], /^-q -s --proto =https --max-redirs 0 /, 'curl -q first (no ~/.curlrc), https-only, no redirects');
  assert.match(r.calls[0], new RegExp(`^.*https://${STAGING}\\.supabase\\.co/rest/v1/app_config\\?key=eq\\.kova_environment`));
  console.log(`ok - stops after the staging marker read: ${label}`); n++;
}
// With the marker present the script goes on, and every request it makes stays on the staging origin or a Tower origin.
{
  const r = run(base(), { STUB_CODE: '200', STUB_BODY: '[{"value":"staging"}]' });
  assert.ok(r.calls.length > 20, 'the marker lets the run proceed');
  for (const c of r.calls) {
    assert.match(c, /^-q -s --proto =https --max-redirs 0 /, `every request ignores .curlrc, is https-only and never follows redirects: ${c}`);
    assert.ok(c.includes(`https://${STAGING}.supabase.co/`) || c.includes('https://tower.example.org/'), `stays on staging: ${c}`);
  }
  assert.equal(r.calls.filter(c => c.includes('/storage/v1/object/feedback-screenshots/5a0e5a0e-')).length, 11, 'eleven upload attempts');
  assert.match(r.out, /FAIL - exactly 10 uploads stored, then refused by the screenshot quota \(expected 10:1:none, got 11:0:none\)/,
               'an upload that is never refused by the quota fails the quota check');
  assert.match(r.out, /for checks\.sql: smoke_objects\(name\) as \(values \('5a0e5a0e-[0-9a-f-]+\.jpg'\)(, \('5a0e5a0e-[0-9a-f-]+\.jpg'\)){10}\),/,
               'the stored object names are printed for checks.sql');
  console.log('ok - with the marker every request stays on the staging origin, https-only, no redirects, and a missing quota refusal fails'); n++;
}
// Ten uploads stored, then the quota's own error: the quota check passes and prints exactly those ten names.
{
  const r = run(base(), { STUB_CODE: '200', STUB_BODY: '[{"value":"staging"}]', STUB_QUOTA_AFTER: '10' });
  assert.match(r.out, /ok - exactly 10 uploads stored, then refused by the screenshot quota/);
  const names = /smoke_objects\(name\) as \(values (.*)\),/.exec(r.out)[1].match(/5a0e5a0e-[0-9a-f-]+\.jpg/g);
  const uploaded = r.calls.filter(c => c.includes('/storage/v1/object/')).map(c => /(5a0e5a0e-[0-9a-f-]+\.jpg)/.exec(c)[1]);
  assert.deepEqual(names, uploaded.slice(0, 10), 'the printed names are the ten stored objects, in order');
  assert.match(r.out, /with smoke_uploader\(id\) as \(values \('00000000-0000-0000-0000-0000000000aa'::uuid\)\),/);
  assert.ok(r.out.includes(`for checks.sql: staging_ref(ref) as (values ('${STAGING}')),`), 'the staging project ref is printed for checks.sql');
  console.log('ok - ten stored uploads then the quota error pass, and exactly those object names and the project ref are printed for checks.sql'); n++;
}
// A quota refusal from the first upload (account already used this hour) fails, with a hint.
{
  const r = run(base(), { STUB_CODE: '200', STUB_BODY: '[{"value":"staging"}]', STUB_QUOTA_AFTER: '0' });
  assert.match(r.out, /FAIL - exactly 10 uploads stored/); assert.match(r.out, /already uploaded this hour/);
  console.log('ok - quota refusals from the first upload fail the quota check'); n++;
}
// Ten stored, then a refusal that is not the quota's (a policy 403): not counted as the quota.
{
  const r = run(base(), { STUB_CODE: '200', STUB_BODY: '[{"value":"staging"}]', STUB_QUOTA_AFTER: '10', STUB_REFUSAL_CODE: '403',
                          STUB_REFUSAL_BODY: '{"statusCode":"403","error":"Unauthorized","message":"new row violates row-level security policy"}' });
  assert.match(r.out, /FAIL - exactly 10 uploads stored, then refused by the screenshot quota \(expected 10:1:none, got 10:0: 403:/);
  console.log('ok - a refusal other than the quota error does not count as the quota'); n++;
}
rmSync(work, { recursive: true, force: true });
console.log(`smoke guard: ${n} passed`);
