// Renders every Tower page in jsdom against a stubbed API (tests/stubs-security/api.js) whose text fields all
// carry markup, then checks that none of it became live markup: no injected elements, no event-handler
// attributes, no script URLs, and row ids that read back exactly as stored. Needs jsdom: npm install, then
//   node tests/pages-smoke.test.mjs
import { registerHooks } from 'node:module';
import { JSDOM } from 'jsdom';

const stubs = new URL('./stubs-security/', import.meta.url).href;
registerHooks({
  resolve(spec, ctx, next) {
    const r = next(spec, ctx);
    if (r.url.endsWith('/js/api.js')) return { ...r, url: stubs + 'api.js' };
    if (r.url.endsWith('/js/app.js')) return { ...r, url: stubs + 'app.js' };
    return r;
  },
});

const dom = new JSDOM('<!doctype html><html><body><main id="main"><div id="outlet"></div></main></body></html>', { url: 'https://tower.kovamaps.com/#/' });
const { window } = dom;
for (const k of ['window', 'document', 'location', 'HTMLElement', 'Element', 'Node', 'NodeFilter', 'customElements', 'CustomEvent', 'Event', 'FormData', 'getComputedStyle', 'requestAnimationFrame', 'localStorage', 'sessionStorage', 'history']) {
  try { Object.defineProperty(globalThis, k, { value: window[k], configurable: true, writable: true }); } catch {}
}
Object.defineProperty(globalThis, 'navigator', { value: window.navigator, configurable: true, writable: true });
globalThis.matchMedia = window.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {} });
globalThis.confirm = window.confirm = () => false;
globalThis.prompt = window.prompt = () => null;
globalThis.fetch = window.fetch = async () => { throw new Error('network disabled in tests'); };
globalThis.requestAnimationFrame ??= cb => setTimeout(cb, 0);

const api = await import(stubs + 'api.js');
const { state } = await import(stubs + 'app.js');

let failed = 0, passed = 0;
const ok = (c, m) => { if (c) passed++; else { failed++; console.log('FAIL ' + m); } };

const F = '55555555-5555-5555-5555-555555555555', R = '44444444-4444-4444-4444-444444444444', U = '00000000-0000-0000-0000-0000000000b1';
const PAGES = [
  ['home', 'default', []], ['activity', 'default', []], ['users', 'default', []], ['users', 'userProfile', [U]],
  ['feedback', 'default', []], ['feedback', 'feedbackDetail', [F]], ['reports', 'default', []],
  ['venues', 'default', []], ['feeds', 'default', []], ['mapdata', 'default', []], ['errors', 'default', []],
  ['moderation', 'default', []], ['admins', 'default', []], ['search', 'default', []], ['controls', 'default', []],
  ['system', 'default', []], ['messages', 'default', []],
];

// Anything the stub data could have turned into markup.
function audit(el, label) {
  const bad = [];
  for (const n of el.querySelectorAll('*')) {
    for (const a of n.attributes) {
      if (/^on/i.test(a.name)) bad.push(`${n.tagName.toLowerCase()}[${a.name}]`);
      if (/^(href|src|action|formaction|xlink:href)$/i.test(a.name) && /^\s*(javascript|vbscript|data:text)/i.test(a.value)) bad.push(`${n.tagName.toLowerCase()}[${a.name}=${a.value}]`);
    }
    if (n.tagName === 'IMG' && n.getAttribute('src') === 'x') bad.push('injected <img src=x>');
    if (n.tagName === 'SCRIPT') bad.push('<script>');
  }
  ok(bad.length === 0, `${label}: no live markup from data (${bad.join(', ')})`);
  ok(!window.__xss, `${label}: no injected handler ran`);
}

async function render(file, name, params, role) {
  state.role = role;
  const el = document.createElement('div'); document.body.append(el);
  const notices = [], fails = [];
  const ctx = { el, params, query: {}, user: state.user, alive: () => true, title() {}, notice: m => notices.push(m), fail: e => fails.push(e), refreshStats: async () => {} };
  const mod = await import(`../js/pages/${file}.js`);
  try { await mod[name](ctx); } catch (e) { fails.push(e); }
  await new Promise(r => setTimeout(r, 20));  // cards that load after the first paint
  return { el, fails };
}

for (const role of ['owner', 'viewer']) {
  for (const [file, name, params] of PAGES) {
    const label = `${file}${name === 'default' ? '' : '.' + name} as ${role}`;
    const { el, fails } = await render(file, name, params, role);
    const real = fails.filter(e => !/network disabled/.test(e?.message || ''));
    ok(real.length === 0, `${label}: renders without errors (${real.map(e => e?.stack || e).join(' | ')})`);
    ok(el.innerHTML.length > 0, `${label}: renders something`);
    audit(el, label);
    el.remove();
  }
}

// The confirmed hole: feed URLs and venue short names in row ids.
{
  const { el } = await render('feeds', 'default', [], 'owner');
  const ids = [...el.querySelectorAll('[data-id]')].map(n => n.dataset.id);
  ok(ids.includes('https://feeds.example/"><img src=x onerror="window.__xss=1">'), 'feeds: data-id reads back as the stored URL');
  el.remove();
}
{
  const { el } = await render('venues', 'default', [], 'owner');
  const ids = [...el.querySelectorAll('[data-id]')].map(n => n.dataset.id);
  ok(ids.includes('"><img src=x onerror="window.__xss=1">'), 'venues: data-id reads back as the stored short name');
  el.remove();
}
// Viewers: no synced-places tab when the database withholds personal data.
{
  const { el } = await render('users', 'userProfile', [U], 'viewer');
  ok(![...el.querySelectorAll('a,button')].some(n => /Saved places/.test(n.textContent)), 'profile without pii hides Saved places');
  el.remove();
}
// Moderation: hidden reports get Remove / Restore.
{
  const { el } = await render('moderation', 'default', [], 'owner');
  ok(el.querySelector(`[data-resolve="remove"][data-report="${R}"]`) && el.querySelector(`[data-resolve="restore"][data-report="${R}"]`), 'hidden flagged report offers Remove and Restore');
  el.remove();
}
// Moderation: held records (report already gone) can only be closed; the waiting queue pages.
{
  const { el } = await render('moderation', 'default', [], 'owner');
  const held = [...el.querySelectorAll('[data-resolve]')].filter(b => b.dataset.report === '"><img src=x onerror="window.__xss=1">');
  ok(held.length === 1 && held[0].dataset.resolve === 'remove', 'a held record offers Close only, and its id reads back exactly');
  ok(el.querySelector('[data-page="2"]'), 'the waiting queue offers the next page when more are waiting');
  ok(/150 waiting/.test(el.textContent), 'the waiting count covers the whole queue, not the page');
  el.remove();
}
// Admins: owners approve or remove other admins' authenticators; viewers see the state only.
{
  const realUser = state.user;
  state.user = { ...realUser, id: 'someone-else' };
  const { el } = await render('admins', 'default', [], 'owner');
  ok(el.querySelector('[data-approve="f1"]') && el.querySelector('[data-reject="f1"]'), 'owners can approve or remove an unapproved authenticator');
  ok(/Waiting for approval/.test(el.textContent), 'an unapproved authenticator is marked');
  el.remove();
  const v = await render('admins', 'default', [], 'viewer');
  ok(!v.el.querySelector('[data-approve]') && !v.el.querySelector('[data-reject]'), 'viewers get no authenticator controls');
  v.el.remove();
  state.user = { ...realUser, id: '00000000-0000-0000-0000-0000000000b1' };
  const own = await render('admins', 'default', [], 'owner');
  ok(own.el.querySelector('[data-approve="f1"][data-mine="1"]') && !own.el.querySelector('[data-reject="f1"]'), 'an owner can approve their own authenticator but removes it in System, not here');
  own.el.remove();
  state.user = realUser;
}
// Admins: approvals made while two-factor was optional show their approver and are marked unconfirmed.
{
  const { el } = await render('admins', 'default', [], 'owner');
  ok(/Unconfirmed/.test(el.textContent) && /by a•••@example\.com/.test(el.textContent), 'an approval made with two-factor optional shows its approver and is unconfirmed');
  ok(!el.querySelector('[data-approve="f2"]'), 'while two-factor is optional an unconfirmed approval offers no "Approve again" (it would change nothing)');
  el.remove();
  state.mfa.required = true;
  const req = await render('admins', 'default', [], 'owner');
  ok(req.el.querySelector('[data-approve="f2"]')?.textContent === 'Approve again', 'while two-factor is required an unconfirmed approval can be approved again (which confirms it)');
  req.el.remove();
  state.mfa.required = false;
}
// System: requiring two-factor lists those approvals by name (one line each) and sends exactly their ids.
{
  api.mfaState.factors = [{ id: 'mine', status: 'verified', factor_type: 'totp' }];
  api.mfaState.aal = { currentLevel: 'aal2', nextLevel: 'aal2' };
  let asked = '';
  window.confirm = globalThis.confirm = m => { asked = m; return true; };
  const { el } = await render('system', 'default', [], 'owner');
  const before = api.calls.length;
  el.querySelector('[data-mfa-require="on"]').click();
  await new Promise(r => setTimeout(r, 20));
  const sent = api.calls.slice(before).find(c => c[0] === 'setRequireMfa');
  ok(sent && sent[1] === true && JSON.stringify(sent[2]) === '["f2"]', 'requiring two-factor confirms exactly the unconfirmed approvals (' + JSON.stringify(sent) + ')');
  const lines = asked.split('\n').filter(l => l.startsWith('•'));
  ok(lines.length === 1 && /approved .* by a•••@example\.com \((last signed in|no sign-in recorded)/.test(lines[0]), 'each approval is one line with its time and the approver\'s last sign-in, whatever its name holds (' + lines[0] + ')');
  window.confirm = globalThis.confirm = () => false;
  api.mfaState.factors = []; api.mfaState.aal = { currentLevel: 'aal1', nextLevel: 'aal1' };
  el.remove();
}
// Profile actions that are owner-only carry the owner-only class (hidden by CSS for everyone else).
{
  const { el } = await render('users', 'userProfile', [U], 'owner');
  for (const act of ['signout', 'grant', 'delete']) ok(el.querySelector(`[data-act="${act}"]`)?.classList.contains('owner-only'), `profile "${act}" is owner-only`);
  el.remove();
}

// Usage heatmap filters: a filter change redraws only the chart (the select a keyboard user is on survives), and
// an older answer that arrives last never replaces the newer one.
{
  const pending = [];
  api.heatHook.fn = (days, platform) => new Promise(resolve => pending.push({ days, platform, resolve }));
  const { el } = await render('users', 'default', [], 'owner');
  const select = el.querySelector('[data-heat-filter] select[name="days"]');
  const body = el.querySelector('[data-heat-body]');
  ok(select && body && body.getAttribute('aria-busy') === 'true' && pending.length === 1 && pending[0].days === 28, 'heatmap: loads 28 days first, busy until it answers');
  select.value = '7'; select.dispatchEvent(new window.Event('change'));
  ok(pending.length === 2 && pending[1].days === 7 && pending[1].platform === '', 'heatmap: changing the window asks again with 7 days');
  pending[1].resolve([{ dow: 2, hour: 9, installs: 7 }]);
  await new Promise(r => setTimeout(r, 0));
  pending[0].resolve([{ dow: 1, hour: 22, installs: 3 }]);
  await new Promise(r => setTimeout(r, 0));
  ok(body.textContent.includes('Busiest: Tue 9 AM') && !body.textContent.includes('Busiest: Mon'), 'heatmap: the older answer arriving last is ignored');
  ok(el.querySelector('[data-heat-filter] select[name="days"]') === select && select.value === '7', 'heatmap: the filter select is the same element after the redraw');
  ok(!body.hasAttribute('aria-busy'), 'heatmap: no longer busy once answered');
  api.heatHook.fn = null;
  el.remove();
}

console.log(`${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
