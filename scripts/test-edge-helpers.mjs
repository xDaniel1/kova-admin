// Tests the security helpers inside the Edge Functions (secret comparison, push endpoint allowlist, push
// text). The functions are single files so they can be pasted into the Supabase dashboard; this script
// lifts the block between "// <helpers>" and "// </helpers>" out of each and runs it under Node (22.18+,
// which strips TypeScript types). Run: node scripts/test-edge-helpers.mjs
import { readFileSync, writeFileSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import assert from 'node:assert/strict';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const dir = mkdtempSync(join(tmpdir(), 'kova-edge-'));
async function load(fn, names) {
  const src = readFileSync(join(root, 'supabase/functions', fn, 'index.ts'), 'utf8');
  const m = src.match(/\/\/ <helpers>[^\n]*\n([\s\S]*?)\/\/ <\/helpers>/);
  assert.ok(m, `${fn}: helpers block not found`);
  const file = join(dir, `${fn}-${names.join("-")}.ts`);
  writeFileSync(file, `${m[1]}\nexport { ${names.join(', ')} };\n`);
  return import(pathToFileURL(file).href);
}

let passed = 0;
const check = async (name, fn) => { await fn(); passed++; console.log(`ok - ${name}`); };
try {
  for (const fn of ['tower-push', 'tower-digest']) {
    const { secretMatches } = await load(fn, ['secretMatches']);
    await check(`${fn}: matching secret`, async () => assert.equal(await secretMatches('s3cret-value', 's3cret-value'), true));
    await check(`${fn}: wrong secret`, async () => assert.equal(await secretMatches('s3cret-valuf', 's3cret-value'), false));
    await check(`${fn}: prefix of the secret`, async () => assert.equal(await secretMatches('s3cret', 's3cret-value'), false));
    await check(`${fn}: missing header`, async () => assert.equal(await secretMatches(null, 's3cret-value'), false));
    await check(`${fn}: unset secret never matches`, async () => assert.equal(await secretMatches('', ''), false));
    const src = readFileSync(join(root, 'supabase/functions', fn, 'index.ts'), 'utf8');
    await check(`${fn}: no plain comparison of secrets`, async () => assert.doesNotMatch(src, /secret['"]?\)\s*[!=]==|[!=]==\s*(env\(['"]|Deno\.env\.get\(['"])[A-Z_]*SECRET/));
  }

  const { pushEndpointAllowed, eventMessage } = await load('tower-push', ['pushEndpointAllowed', 'eventMessage']);
  for (const ok of ['https://fcm.googleapis.com/fcm/send/abc', 'https://web.push.apple.com/QK2', 'https://api.push.apple.com/x',
                    'https://updates.push.services.mozilla.com/wpush/v2/x', 'https://wns2-by3p.notify.windows.com/w/?token=1',
                    'https://fcm.googleapis.com:443/x']) {
    await check(`allowed endpoint ${ok}`, async () => assert.equal(pushEndpointAllowed(ok), true));
  }
  for (const bad of ['http://fcm.googleapis.com/x', 'https://evil.example.com/x', 'https://fcm.googleapis.com@evil.example.com/x',
                     'https://push.apple.com.evil.example/x', 'https://push.apple.com/x', 'https://fcm.googleapis.com:8443/x',
                     'https://user:pw@fcm.googleapis.com/x', 'https://169.254.169.254/latest', 'not a url', '']) {
    await check(`refused endpoint ${JSON.stringify(bad)}`, async () => assert.equal(pushEndpointAllowed(bad), false));
  }
  await check('push notification carries no event data', async () => assert.deepEqual(eventMessage(),
    { title: 'Kova Tower', body: 'Open Tower to review.', url: '/' }));
  const { PUSH_TTL } = await load('tower-push', ['PUSH_TTL']);
  await check('push messages are not held for offline devices (TTL 0)', async () => assert.equal(PUSH_TTL, 0));
  const pushSrc = readFileSync(join(root, 'supabase/functions/tower-push/index.ts'), 'utf8');
  await check('push sends to the endpoint and keys re-read at dispatch', async () => assert.match(pushSrc, /sendNotification\(\{ endpoint: now\.endpoint, keys: \{ p256dh: now\.p256dh, auth: now\.auth \} \}/));
  const { recipientEmail, render } = await load('tower-digest', ['recipientEmail', 'render']);
  await check('digest: no longer a recipient, nothing sent', async () => assert.equal(recipientEmail(null), null));
  await check('digest: use the address read at dispatch', async () => assert.equal(recipientEmail({ email: 'new@kova.test' }), 'new@kova.test'));
  await check('digest: malformed addresses are skipped', async () => assert.equal(recipientEmail({ email: 'a@b.com, c@d.com' }), null));
  await check('digest renders only aggregates, even if service data includes private fields', async () => {
    const message = render({
      signups: 1, feedback: 2, reports: 3, total_users: 4, active_users: 5, feedback_new_total: 2,
      admin_actions: 6, reports_by_kind: { Hazard: 3 }, signups_list: [{ email: 'private@kova.test' }],
      feedback_list: [{ message: 'private feedback', contact: 'private contact' }],
    });
    assert.doesNotMatch(JSON.stringify(message), /private/);
    assert.match(message.html, /1 sign-up|New sign-ups/);
  });
  const digestSrc = readFileSync(join(root, 'supabase/functions/tower-digest/index.ts'), 'utf8');
  await check('digest sends to the current address', async () => assert.match(digestSrc, /to: \[to\]/));

  // The real request handlers (Deno.serve callbacks), run under Node with Deno, the Supabase client, web-push
  // and fetch stubbed. The npm:/jsr: imports are swapped for the stubs; nothing else in the file changes.
  async function handler(fn, stubs) {
    let src = readFileSync(join(root, 'supabase/functions', fn, 'index.ts'), 'utf8');
    src = src.replace(/^import webpush from ['"]npm:web-push@[^'"]+['"];$/m, 'const webpush = globalThis.__edge.webpush;')
             .replace(/^import \{ createClient \} from ['"](npm|jsr):@supabase\/supabase-js@[^'"]+['"];$/m, 'const createClient = globalThis.__edge.createClient;');
    assert.doesNotMatch(src, /^import /m, `${fn}: every import is stubbed`);
    let serve = null;
    globalThis.Deno = { env: { get: k => stubs.env[k] }, serve: h => { serve = h; } };
    globalThis.__edge = stubs;
    const file = join(dir, `${fn}-handler-${Math.random().toString(36).slice(2)}.ts`);
    writeFileSync(file, src);
    await import(pathToFileURL(file).href);
    assert.ok(serve, `${fn}: Deno.serve was called`);
    return serve;
  }
  // A Supabase client stand-in: the service client answers as the database would for the service role; a
  // client made with a caller's token answers is_admin() for that token.
  function supabaseStub(db) {
    return (url, key, opts) => {
      const token = (opts?.global?.headers?.Authorization ?? '').replace(/^Bearer /, '');
      const result = v => Promise.resolve(v);
      // Filters are applied for real: eq() and contains() narrow the rows, so a handler that forgets to filter
      // reaches other admins' devices and the test sees it.
      const query = (all) => { let rows = all; const q = { select: () => q, match: () => q, delete: () => q, update: () => q,
                                 eq: (col, v) => { rows = rows.filter(r => r[col] === v); return q; },
                                 contains: (col, v) => { rows = rows.filter(r => v.every(x => (r[col] ?? []).includes(x))); return q; },
                                 then: (a, b) => result({ data: rows.map(({ id }) => ({ id })), error: null }).then(a, b) }; return q; };
      return {
        auth: { getUser: async t => ({ data: { user: db.users[t] ?? null }, error: null }) },
        rpc: async (name, args) => {
          db.calls.push(name);
          if (name === 'is_admin') return { data: key === 'anon-key' && db.admins.has(token), error: null };
          // is_admin() and an aal2 token and session, whatever the two-factor switch says.
          if (name === 'admin_tiles_ok') return { data: key === 'anon-key' && db.admins.has(token) && (db.aal2 ?? new Set()).has(token), error: null };
          if (key !== 'service-key') return { data: null, error: { message: 'permission denied' } };
          if (name === 'tiles_check_allowed') { const n = (db.tileChecks[args.who] ?? 0) + 1; db.tileChecks[args.who] = n; return { data: n <= 60, error: null }; }
          if (name === 'push_test_allowed') { const n = (db.pushTests[args.who] ?? 0) + 1; db.pushTests[args.who] = n; return { data: n <= 5, error: null }; }
          if (name === 'push_recipient_now') { const sub = db.subs.find(x => x.id === args.subscription); return { data: sub ? { id: sub.id, endpoint: sub.endpoint, p256dh: 'k', auth: 'a' } : null, error: null }; }
          if (name === 'storage_orphan_screenshots') return { data: [], error: null };
          if (name === 'admin_digest') return { data: db.digest, error: null };
          if (name === 'digest_recipient_now') return { data: db.recipients[args.target] ?? null, error: null };
          return { data: null, error: { message: 'unknown ' + name } };
        },
        from: () => query(db.subs ?? []),
        storage: { from: () => ({ remove: async () => ({ error: null }) }) },
      };
    };
  }
  const env = { SUPABASE_URL: 'https://staging.example', SUPABASE_ANON_KEY: 'anon-key', SUPABASE_SERVICE_ROLE_KEY: 'service-key',
                VAPID_PUBLIC_KEY: 'pub', VAPID_PRIVATE_KEY: 'priv', TOWER_PUSH_SECRET: 'push-secret', DIGEST_SECRET: 'digest-secret', RESEND_API_KEY: 're_test' };
  {
    const db = { calls: [], users: { 'owner-aal2': { id: 'owner' }, 'owner-aal1': { id: 'owner' }, 'revoked': { id: 'gone' } }, admins: new Set(['owner-aal2']), pushTests: {},
                 subs: [{ id: 's-owner', user_id: 'owner', topics: ['feedback'], endpoint: 'https://fcm.googleapis.com/fcm/send/owner' },
                        { id: 's-other', user_id: 'other-admin', topics: ['feedback', 'signups'], endpoint: 'https://web.push.apple.com/other' },
                        { id: 's-quiet', user_id: 'third-admin', topics: [], endpoint: 'https://fcm.googleapis.com/fcm/send/quiet' }] };
    const sends = [];
    const serve = await handler('tower-push', { env, createClient: supabaseStub(db), webpush: { setVapidDetails() {}, sendNotification: async (sub, msg) => { sends.push({ ...JSON.parse(msg), to: sub.endpoint }); } } });
    const post = (headers, body = { event: 'test' }) => serve(new Request('https://fn.example/tower-push', { method: 'POST', headers: { 'Content-Type': 'application/json', ...headers }, body: JSON.stringify(body) }));
    await check('tower-push handler: no token is 401', async () => assert.equal((await post({ Authorization: 'Bearer anon-key' })).status, 401));
    await check('tower-push handler: a revoked admin is 403', async () => assert.equal((await post({ Authorization: 'Bearer revoked' })).status, 403));
    await check('tower-push handler: an aal1 owner (is_admin false under required two-factor) is 403', async () => assert.equal((await post({ Authorization: 'Bearer owner-aal1' })).status, 403));
    await check('tower-push handler: a wrong push secret is treated as an unsigned caller', async () => assert.equal((await post({ 'x-tower-secret': 'nope' }, { event: 'feedback' })).status, 401));
    const codes = []; for (let i = 0; i < 6; i++) codes.push((await post({ Authorization: 'Bearer owner-aal2' })).status);
    await check('tower-push handler: an owner\'s first five test pushes succeed, the sixth is 429', async () => assert.deepEqual(codes, [200, 200, 200, 200, 200, 429]));
    await check('tower-push handler: test pushes reach only the caller\'s devices, with fixed text', async () => {
      assert.equal(sends.length, 5); assert.ok(sends.every(m => m.tag === 'test' && m.title === 'Tower notifications are on'));
      assert.deepEqual([...new Set(sends.map(m => m.to))], ['https://fcm.googleapis.com/fcm/send/owner']);
    });
    sends.length = 0;
    const r = await post({ 'x-tower-secret': 'push-secret' }, { event: 'feedback', title: '<b>attacker</b>', body: 'private message text' });
    await check('tower-push handler: a database event sends the fixed message, never the caller\'s text', async () => {
      assert.equal(r.status, 200); assert.equal(sends.length, 2);
      assert.ok(sends.every(m => m.title === 'Kova Tower' && m.body === 'Open Tower to review.'));
      assert.deepEqual(sends.map(m => m.to).sort(), ['https://fcm.googleapis.com/fcm/send/owner', 'https://web.push.apple.com/other'], 'only devices subscribed to the topic');
    });
    await check('tower-push handler: an unknown database event is 400', async () => assert.equal((await post({ 'x-tower-secret': 'push-secret' }, { event: 'everything' })).status, 400));
  }
  {
    const db = { calls: [], users: {}, admins: new Set(), pushTests: {},
                 digest: { signups: 1, feedback: 0, reports: 0, admin_actions: 0, total_users: 9, active_users: 2, feedback_new_total: 0, reports_by_kind: {},
                           recipient_list: [{ user_id: 'a1' }, { user_id: 'a2' }, { user_id: 'a3' }] },
                 recipients: { a1: { email: 'owner@kova.test' }, a2: { email: 'editor@kova.test' }, a3: null } };
    const mails = [];
    const realFetch = globalThis.fetch;
    globalThis.fetch = async (url, init) => { assert.equal(url, 'https://api.resend.com/emails'); mails.push(JSON.parse(init.body)); return new Response('{}', { status: 200 }); };
    try {
      const serve = await handler('tower-digest', { env, createClient: supabaseStub(db) });
      const post = headers => serve(new Request('https://fn.example/tower-digest', { method: 'POST', headers, body: '{}' }));
      const none = await post({});
      await check('tower-digest handler: no secret is 401 before touching the database', async () => {
        assert.equal(none.status, 401); assert.deepEqual(await none.json(), { error: 'unauthorized' }); assert.equal(db.calls.length, 0);
      });
      await check('tower-digest handler: a wrong secret is 401', async () => assert.equal((await post({ 'x-digest-secret': 'digest-secreT' })).status, 401));
      const ok = await post({ 'x-digest-secret': 'digest-secret' });
      await check('tower-digest handler: the right secret sends one mail per current recipient, aggregates only', async () => {
        assert.equal(ok.status, 200); assert.equal((await ok.json()).sent, 2);
        assert.deepEqual(mails.map(m => m.to), [['owner@kova.test'], ['editor@kova.test']], 'one mail each, to that recipient alone; none to a former admin');
        assert.ok(mails.every(m => !/owner@kova|editor@kova/.test(m.html + m.text)), 'no addresses in the body');
        assert.ok(db.calls.includes('storage_orphan_screenshots') && db.calls.includes('digest_recipient_now'));
      });
    } finally { globalThis.fetch = realFetch; }
  }
  {
    // tower-tiles: admins on an aal2 session only (admin_tiles_ok() asked with the caller's token), 60 checks an hour each.
    // 'owner-aal1-optional' is an owner's first-factor token while two-factor is optional: is_admin() is true for it.
    const db = { calls: [], users: { 'owner-aal2': { id: 'owner' }, 'owner-aal1': { id: 'owner' }, 'owner-aal1-optional': { id: 'owner' }, 'app-user': { id: 'driver' } },
                 admins: new Set(['owner-aal2', 'owner-aal1-optional']), aal2: new Set(['owner-aal2']), tileChecks: {} };
    const fetched = [];
    const realFetch = globalThis.fetch;
    globalThis.fetch = async (url, init) => {
      fetched.push(String(url)); assert.ok(String(url).startsWith('https://tiles.kovamaps.com/'), `only the tile host is fetched: ${url}`);
      return init?.method === 'HEAD' ? new Response(null, { status: 200, headers: { 'content-length': '10' } })
                                     : new Response(JSON.stringify({ generation: 7, tile_count: 2, covered: { 1: [[1, 2]] }, populated: { 1: [[1, 1]] }, sources: [] }), { status: 200 });
    };
    try {
      const serve = await handler('tower-tiles', { env, createClient: supabaseStub(db) });
      const get = (token, method = 'GET') => serve(new Request('https://fn.example/tower-tiles?x=4823&y=6160', { method, headers: token ? { Authorization: `Bearer ${token}` } : {} }));
      const codes = async (...tokens) => { const out = []; for (const t of tokens) out.push((await get(t)).status); return out; };
      await check('tower-tiles handler: no token or the anon key is 401, before any tile request', async () => {
        assert.deepEqual(await codes(null, 'anon-key'), [401, 401]); assert.equal(fetched.length, 0);
      });
      await check('tower-tiles handler: a signed-in app user is 403 (admins only), before any tile request', async () => {
        assert.deepEqual(await codes('app-user'), [403]); assert.equal(fetched.length, 0); assert.equal(db.tileChecks.driver, undefined, 'and is not counted');
      });
      await check('tower-tiles handler: an aal1 owner (is_admin false under required two-factor) is 403', async () => assert.deepEqual(await codes('owner-aal1'), [403]));
      await check('tower-tiles handler: an aal1 owner is 403 even while two-factor is optional (is_admin true), before any tile request', async () => {
        db.calls.length = 0;
        assert.deepEqual(await codes('owner-aal1-optional'), [403]); assert.equal(fetched.length, 0); assert.ok(db.calls.includes('admin_tiles_ok'));
        assert.ok(!db.calls.includes('tiles_check_allowed'), 'and is not counted');
      });
      await check('tower-tiles handler: only GET', async () => assert.equal((await get('owner-aal2', 'POST')).status, 405));
      const first = await get('owner-aal2');
      await check('tower-tiles handler: an admin gets the lane summary and the sample tiles', async () => {
        assert.equal(first.status, 200); const body = await first.json();
        assert.equal(body.lanes.generation, 7); assert.equal(body.lanes.covered, 2); assert.equal(body.sample.trees.status, 200);
      });
      const rest = []; for (let i = 0; i < 60; i++) rest.push((await get('owner-aal2')).status);
      await check('tower-tiles handler: an admin\'s 61st check in an hour is 429', async () => {
        assert.ok(rest.slice(0, 59).every(c => c === 200)); assert.equal(rest[59], 429);
      });
    } finally { globalThis.fetch = realFetch; }
  }
  console.log(`\n${passed} edge helper checks passed`);
} finally {
  rmSync(dir, { recursive: true, force: true });
}
