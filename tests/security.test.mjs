// Security helpers in Tower: escaping, URL checks, sign-in callbacks, the two-factor gate and the service
// worker's notification target. No dependencies: node tests/security.test.mjs
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { createHash } from 'node:crypto';
import { html, raw, table, extLink, safeURL, safeImageURL, isRaw, upgradeCard } from '../js/util.js';
import { icon } from '../js/icons.js';
import { readCallback, callbackMessage, parsePastedSignIn } from '../js/auth-url.js';
import { gateFor, wipeEnrolment, mustReaccept, pickChallengeFactor } from '../js/mfa.js';

let failed = 0, passed = 0;
const ok = (c, m) => { if (c) passed++; else { failed++; console.log('FAIL ' + m); } };
const eq = (a, b, m) => ok(JSON.stringify(a) === JSON.stringify(b), `${m}\n   got ${JSON.stringify(a)}\n  want ${JSON.stringify(b)}`);

// ---- Escaping -------------------------------------------------------------------------------------
const evil = '"><img src=x onerror=alert(1)>';
const t = String(table(['A'], [['cell']], { rowId: () => evil }));
ok(t.includes('data-id="&quot;&gt;&lt;img src=x onerror=alert(1)&gt;"') && !t.includes('<img'), 'table rowId is escaped into data-id');
ok(!String(table(['A'], [['x']], { rowAttr: () => 'onclick="alert(1)"' })).includes('onclick'), 'the old rowAttr option is gone');
ok(String(table(['A'], [[evil]])).includes('&lt;img'), 'table cells are escaped');
ok(String(html`<p title="${evil}">${evil}</p>`) === '<p title="&quot;&gt;&lt;img src=x onerror=alert(1)&gt;">&quot;&gt;&lt;img src=x onerror=alert(1)&gt;</p>', 'html`` escapes text and attributes');
ok(String(html`${[html`<b>a</b>`, '<i>']}`) === '<b>a</b>&lt;i&gt;', 'html`` keeps Raw items in arrays and escapes strings');
ok(isRaw(icon('flag')) && String(icon('flag')).startsWith('<svg') && String(icon('__proto__')) === String(icon('dot')), 'icon() is trusted markup and only from the table');
ok(isRaw(upgradeCard()), 'upgradeCard() returns markup, not a string');

// ---- URLs -----------------------------------------------------------------------------------------
ok(safeURL('javascript:alert(1)') === null && safeURL('data:text/html,x') === null && safeURL('https://u:p@example.com/') === null, 'safeURL refuses script, data and credential URLs');
ok(safeURL('https://example.com/a?b=1') === 'https://example.com/a?b=1', 'safeURL keeps https links');
ok(safeImageURL('http://example.com/a.png') === null && safeImageURL('https://lh3.googleusercontent.com/a') === 'https://lh3.googleusercontent.com/a', 'avatars must be https');
ok(String(extLink('javascript:alert(1)', '<b>x</b>')) === '&lt;b&gt;x&lt;/b&gt;', 'extLink with a bad URL renders escaped text');
ok(String(extLink('https://kovamaps.com/', 'Kova')).includes('rel="noopener noreferrer"'), 'extLink opens safely');

// ---- Sign-in callbacks ----------------------------------------------------------------------------
eq(readCallback('https://tower.kovamaps.com/?code=abc123#/feedback?status=new'),
  { code: 'abc123', error: null, touched: true, cleaned: '/#/feedback?status=new' }, 'PKCE callback: code read, Tower route kept');
const expired = readCallback('https://tower.kovamaps.com/?error=access_denied&error_code=otp_expired&error_description=Email+link+is+invalid+or+has+expired');
ok(expired.error?.code === 'otp_expired' && expired.cleaned === '/' && /expired/.test(callbackMessage(expired.error)), 'expired link error is read and cleaned');
const hashErr = readCallback('https://tower.kovamaps.com/#error=unauthorized_client&error_description=bad');
ok(hashErr.error && hashErr.cleaned === '/', 'implicit-flow errors in the hash are read and cleared');
eq(readCallback('https://tower.kovamaps.com/#/users?q=a').touched, false, 'ordinary routes are untouched');
ok(callbackMessage({ code: 'x', message: '<script>' }).includes('<script>') === true, 'callback messages are plain text (shown with textContent)');

eq(parsePastedSignIn('https://abc.supabase.co/auth/v1/verify?token=pkce_0123abcd&type=magiclink&redirect_to=https://tower.kovamaps.com/'),
  { kind: 'link' }, 'pasted email verify links are not redeemed (PKCE binding)');
eq(parsePastedSignIn('https://tower.kovamaps.com/?token_hash=abc&type=email'), { kind: 'link' }, 'pasted token_hash links are not redeemed');
eq(parsePastedSignIn(' 123456 '), { kind: 'otp', token: '123456' }, 'typed code');
eq(parsePastedSignIn('https://tower.kovamaps.com/?code=xyz'), { kind: 'code', code: 'xyz' }, 'pasted Tower callback');
ok(!/verifyOtp\(\{\s*token_hash/.test(readFileSync(new URL('../js/app.js', import.meta.url), 'utf8')), 'Tower never redeems a token_hash');
eq(parsePastedSignIn('javascript:alert(1)'), null, 'non-http links are refused');
eq(parsePastedSignIn('hello'), null, 'other text is refused');

// ---- Two-factor gate ------------------------------------------------------------------------------
eq(gateFor({ listed: true, required: false, aal: 'aal1' }, { currentLevel: 'aal1', nextLevel: 'aal1' }), 'none', 'no factor, not required: no gate');
eq(gateFor({ listed: true, required: false, aal: 'aal1' }, { currentLevel: 'aal1', nextLevel: 'aal2' }), 'challenge', 'enrolled: always asked for the code');
eq(gateFor({ listed: true, required: true, aal: 'aal1' }, { currentLevel: 'aal1', nextLevel: 'aal1' }), 'enrol', 'required, no factor: set one up');
eq(gateFor({ listed: true, required: true, aal: 'aal2' }, { currentLevel: 'aal2', nextLevel: 'aal2' }), 'none', 'aal2 session passes');
eq(gateFor(null, null), 'none', 'database without 0027 and no MFA info: no gate');
// A sole owner who added a second phone: the waiting phone is listed first, the approved one second.
eq(pickChallengeFactor([{ id: 'new-phone' }, { id: 'old-phone' }], ['old-phone']), 'old-phone', 'the challenge prefers an approved factor even when a waiting one is listed first');
eq(pickChallengeFactor([{ id: 'only' }], []), 'only', 'with nothing approved yet the first verified factor is challenged');
eq(pickChallengeFactor([{ id: 'a' }, { id: 'b' }], undefined), 'a', 'a database without approved_factors falls back to the first factor');
eq(pickChallengeFactor([], ['x']), null, 'no verified factor: nothing to challenge');
{
  const app = readFileSync(new URL('../js/app.js', import.meta.url), 'utf8');
  ok(/factorId = mfa\.pickChallengeFactor\(verified, status\?\.approved_factors\)/.test(app) && !/verified\[0\]\?\.id/.test(app), 'the sign-in challenge uses the approved-first choice');
  ok(/verified\.length > 1/.test(app) && /mfa-factor/.test(app), 'two or more authenticators get a picker');
  ok(/else await offerOtherFactor\(db, status, epoch\)/.test(app), 'the waiting screen offers the other, approved authenticator');
}
eq(gateFor({ listed: true, required: true, aal: 'aal2', approved: false }, { currentLevel: 'aal2', nextLevel: 'aal2' }), 'approval',
  'required, aal2 with an authenticator no owner approved: wait for an owner');
eq(gateFor({ listed: true, required: true, aal: 'aal1', approved: false }, { currentLevel: 'aal1', nextLevel: 'aal2' }), 'challenge', 'the code is asked before approval is checked');
eq(gateFor({ listed: true, required: false, aal: 'aal2', approved: false }, { currentLevel: 'aal2', nextLevel: 'aal2' }), 'none', 'approval only matters while two-factor is required');
{
  const removed = [];
  const qr = { src: 'data:image/svg+xml;utf-8,seed', hidden: false, removeAttribute: a => removed.push(a) };
  const secret = { textContent: 'SEEDSECRET' }, code = { value: '123456' }, form = { onsubmit: () => {} }, box = { hidden: false };
  wipeEnrolment({ qr, secret, code, form, box });
  ok(removed.includes('src') && qr.hidden && secret.textContent === '' && code.value === '' && form.onsubmit === null && box.hidden,
    'the enrolment panel forgets its QR code, key, typed code and handler');
  wipeEnrolment({}); wipeEnrolment(null);
  ok(true, 'wiping tolerates missing elements');
  const app = readFileSync(new URL('../js/app.js', import.meta.url), 'utf8');
  const clear = app.slice(app.indexOf('function clearPrivate()'), app.indexOf('function clearPrivate()') + 400);
  ok(/wipeMfaPanel\(\)/.test(clear), 'signing out (clearPrivate) wipes the two-factor panel');
  ok(/const e = await mfa\.startEnrol\(db\);\s*\/\/[^\n]*\n\s*if \(epoch !== state\.epoch \|\| !mfaPending\) return;/.test(app), 'a late enrolment answer is dropped before its seed is shown');
  ok(/state\.user\?\.id === session\.user\.id\) return revalidate\(session\)/.test(app), 'a token refresh for the same account re-checks access and role');
}
eq(mustReaccept('editor', { role: 'editor' }, null), false, 'same role after a refresh: keep the console');
eq(mustReaccept('editor', { role: 'viewer' }, null), true, 'demoted: rebuild the console (caches and pages were made for the old role)');
eq(mustReaccept('viewer', null, { code: '42501', message: 'Not an admin' }), true, 'access gone: run the sign-in gate again');
eq(mustReaccept('owner', null, { message: 'Failed to fetch' }), false, 'network trouble keeps the current state');

// ---- Service worker notification target -----------------------------------------------------------
for (const fn of ['tower-push', 'tower-digest']) {
  const src = readFileSync(new URL(`../supabase/functions/${fn}/index.ts`, import.meta.url), 'utf8');
  const specs = [...src.matchAll(/from\s+['"]((?:npm|jsr):[^'"]+)['"]/g)].map(m => m[1]);
  ok(specs.length > 0 && specs.every(s => /@\d+\.\d+\.\d+$/.test(s)), `${fn} pins exact package versions (${specs.join(', ')})`);
}
{
  const push = readFileSync(new URL('../supabase/functions/tower-push/index.ts', import.meta.url), 'utf8');
  ok(/rpc\('push_test_allowed'/.test(push) && /429/.test(push), 'tower-push rate limits test sends per admin');
}
const swSrc = readFileSync(new URL('../sw.js', import.meta.url), 'utf8');
const sandbox = { self: { registration: { scope: 'https://tower.kovamaps.com/' }, location: new URL('https://tower.kovamaps.com/sw.js'), addEventListener() {} }, URL };
vm.createContext(sandbox);
vm.runInContext(swSrc + '\n;globalThis.__target = notificationTarget;', sandbox);
const target = sandbox.__target;
eq(target('/#/feedback/1'), 'https://tower.kovamaps.com/#/feedback/1', 'notification opens a Tower page');
eq(target('https://evil.example/phish'), 'https://tower.kovamaps.com/', 'another origin opens Tower home');
eq(target('//evil.example/x'), 'https://tower.kovamaps.com/', 'protocol-relative URL opens Tower home');
eq(target('javascript:alert(1)'), 'https://tower.kovamaps.com/', 'javascript: opens Tower home');
eq(target(undefined), 'https://tower.kovamaps.com/', 'no URL opens Tower home');
ok(/tower-shell-v3/.test(swSrc) && /vendor\/supabase-js-2\.49\.1\/supabase\.js/.test(swSrc), 'service worker cache bumped and caches the vendored client');

// ---- Label cache is per session -------------------------------------------------------------------
{
  const api = await import('../js/api.js');
  let n = 0;
  api.init({ rpc: async (name, args) => ({ data: args.ids.map(id => ({ user_id: id, email: (n++ ? 'o•••@x.com' : 'owner@x.com') })), error: null }) });
  const first = await api.labels(['u1']);
  ok(first('u1').email === 'owner@x.com', 'labels are cached');
  api.clearCaches();
  ok(api.labelFor('u1') === null, 'clearCaches forgets labels from the previous admin');
  const second = await api.labels(['u1']);
  ok(second('u1').email === 'o•••@x.com', 'the next admin gets their own (masked) labels');
}

// ---- Framing --------------------------------------------------------------------------------------
{
  const boot = readFileSync(new URL('../js/theme-boot.js', import.meta.url), 'utf8');
  const self = { location: { href: 'https://tower.kovamaps.com/' } }, top = { location: 'https://evil.example/' };
  self.top = top; self.self = self;
  const root = { style: {}, dataset: {} };
  vm.runInNewContext(boot, { window: self, document: { documentElement: root }, localStorage: { getItem: () => null } });
  ok(root.style.display === 'none' && top.location === 'https://tower.kovamaps.com/', 'framed Tower hides itself and breaks out');
  const alone = { location: { href: 'https://tower.kovamaps.com/' } }; alone.top = alone; alone.self = alone;
  const root2 = { style: {}, dataset: {} };
  vm.runInNewContext(boot, { window: alone, document: { documentElement: root2 }, localStorage: { getItem: () => 'dark' } });
  ok(root2.style.display === undefined && root2.dataset.theme === 'dark', 'unframed Tower renders normally');
}

// ---- index.html -----------------------------------------------------------------------------------
const index = readFileSync(new URL('../index.html', import.meta.url), 'utf8');
const csp = index.match(/http-equiv="Content-Security-Policy" content="([^"]+)"/)?.[1] || '';
ok(/script-src 'self';/.test(csp) && !/script-src[^;]*(unsafe-inline|unsafe-eval|https:)/.test(csp), 'CSP allows scripts from Tower only');
ok(/object-src 'none'/.test(csp) && /base-uri 'none'/.test(csp) && /default-src 'none'/.test(csp), 'CSP default-deny with base-uri and object-src locked');
const sri = index.match(/vendor\/supabase-js-2\.49\.1\/supabase\.js" integrity="(sha384-[^"]+)"/)?.[1];
const vendored = readFileSync(new URL('../vendor/supabase-js-2.49.1/supabase.js', import.meta.url));
ok(sri && sri === 'sha384-' + createHash('sha384').update(vendored).digest('base64'), 'the vendored supabase-js carries a matching SRI hash');
ok(!/cdn\.jsdelivr\.net/.test(index) && /vendor\/supabase-js-2\.49\.1\/supabase\.js/.test(index), 'supabase-js is self-hosted');

console.log(`${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
