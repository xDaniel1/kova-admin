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
  console.log(`\n${passed} edge helper checks passed`);
} finally {
  rmSync(dir, { recursive: true, force: true });
}
