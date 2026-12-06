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
  await check('push text is fixed', async () => assert.deepEqual(eventMessage('feedback', 'Secret: my password is hunter2', 'https://evil.example/'),
    { title: 'New feedback', body: 'Open Tower to review.', url: '/' }));
  await check('push keeps the count and a Tower path', async () => assert.deepEqual(eventMessage('signups', '3 new since the last notification. Open Tower to review.', '/#/users'),
    { title: 'New Kova account', body: '3 new since the last notification. Open Tower to review.', url: '/#/users' }));
  await check('push refuses script-ish paths', async () => assert.equal(eventMessage('feedback', null, '/#/x"><script>').url, '/'));
  await check('push refuses protocol-relative paths', async () => assert.equal(eventMessage('feedback', null, '//evil.example/#/').url, '/'));
  console.log(`\n${passed} edge helper checks passed`);
} finally {
  rmSync(dir, { recursive: true, force: true });
}
