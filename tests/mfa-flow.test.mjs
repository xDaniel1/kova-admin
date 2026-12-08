// Behaviour of Tower's two-factor waiting screen (js/app.js, the real file) against a stubbed Supabase client:
//   1. An owner signed in through their new, unapproved phone is offered "Use my other authenticator"; using it
//      challenges the approved factor, the session moves to aal2 through it, and the owner lands back on the
//      waiting screen with their own approval offered, approves the new phone, and gets into Tower.
//   2. An editor in the same position is not offered the switch and is told an owner must approve.
// The stub's database answers follow migration 0027's rules for the session the stub is in. Run:
//   node tests/mfa-flow.test.mjs
import { JSDOM } from 'jsdom';
import { readFileSync } from 'node:fs';
import assert from 'node:assert/strict';

const root = new URL('../', import.meta.url);
const markup = readFileSync(new URL('index.html', root), 'utf8');
const body = markup.slice(markup.indexOf('<body'), markup.lastIndexOf('</body>') + 7).replace(/<script[\s\S]*?<\/script>/g, '');
const tick = () => new Promise(r => setTimeout(r, 0));
async function settle(n = 25) { for (let i = 0; i < n; i++) await tick(); }

function makeDb(role) {
  const OLD = 'f-old', NEW = 'f-new';
  const s = { factor: NEW, aal: 'aal2', approvals: new Set([OLD]), calls: [] };
  const user = { id: 'u-1', email: 'owner@kova.test' };
  const listeners = [];
  const session = () => ({ user, access_token: `t-${s.factor}-${s.aal}` });
  const allApproved = () => [OLD, NEW].every(f => s.approvals.has(f));
  const sessionApproved = () => s.approvals.has(s.factor);
  const answers = {
    admin_mfa_status: () => ({
      listed: true, role, required: true, aal: s.aal,
      approved: allApproved() && sessionApproved(),
      unapproved: [OLD, NEW].filter(f => !s.approvals.has(f)).length,
      can_approve: role === 'owner' && s.aal === 'aal2' && sessionApproved(),
      approved_factors: [OLD, NEW].filter(f => s.approvals.has(f)),
    }),
    is_admin: () => allApproved() && sessionApproved(),
    admin_whoami: () => ({ role, aal: s.aal, mfa_required: true }),
    admin_mfa_factors: () => [OLD, NEW].map(f => ({ factor_id: f, user_id: user.id, friendly_name: f === NEW ? 'New phone' : 'Old phone',
                                                     created_at: '2026-12-01T00:00:00Z', approved: s.approvals.has(f), confirmed: s.approvals.has(f) })),
    admin_approve_mfa_factor: ({ factor }) => {
      if (!answers.admin_mfa_status().can_approve) return { error: { message: 'Owners only', code: '42501' } };
      s.approvals.add(factor); return null;
    },
  };
  const db = {
    state: s,
    rpc(name, args) {
      s.calls.push(name);
      const f = answers[name];
      const out = f ? f(args || {}) : null;
      const result = out && out.error ? { data: null, error: out.error } : { data: out, error: null };
      // Thenable that also allows the query-builder calls some pages chain onto rpc().
      const p = Promise.resolve(result);
      const chain = { then: p.then.bind(p), catch: p.catch.bind(p), order: () => chain, range: () => chain, limit: () => chain, eq: () => chain };
      return chain;
    },
    from() { const r = Promise.resolve({ data: [], error: null, count: 0 }); const q = new Proxy({}, { get: (_, k) => k === 'then' ? r.then.bind(r) : () => q }); return q; },
    channel() { const c = { on: () => c, subscribe: () => c, unsubscribe() {} }; return c; },
    removeChannel() {},
    storage: { from: () => ({ createSignedUrl: async () => ({ data: null, error: null }) }) },
    functions: { invoke: async () => ({ data: null, error: null }) },
    auth: {
      getSession: async () => ({ data: { session: session() }, error: null }),
      getUser: async () => ({ data: { user }, error: null }),
      onAuthStateChange(cb) { listeners.push(cb); return { data: { subscription: { unsubscribe() {} } } }; },
      signOut: async () => ({ error: null }),
      mfa: {
        listFactors: async () => ({ data: { all: [OLD, NEW].map(id => ({ id, factor_type: 'totp', status: 'verified', friendly_name: id === NEW ? 'New phone' : 'Old phone' })) }, error: null }),
        getAuthenticatorAssuranceLevel: async () => ({ data: { currentLevel: s.aal, nextLevel: 'aal2' }, error: null }),
        challengeAndVerify: async ({ factorId, code }) => {
          s.calls.push(`verify:${factorId}:${code}`);
          s.factor = factorId; s.aal = 'aal2';
          return { data: { access_token: 'x' }, error: null };
        },
        enroll: async () => { throw new Error('must not enrol'); },
        unenroll: async () => ({ data: null, error: null }),
      },
    },
  };
  return db;
}

async function boot(role) {
  const dom = new JSDOM(`<!doctype html><html>${body}</html>`, { url: 'https://tower.kovamaps.com/#/' });
  const { window } = dom;
  for (const k of ['window', 'document', 'location', 'HTMLElement', 'Element', 'Node', 'NodeFilter', 'CustomEvent', 'Event', 'FormData', 'getComputedStyle', 'localStorage', 'sessionStorage', 'history']) {
    Object.defineProperty(globalThis, k, { value: window[k], configurable: true, writable: true });
  }
  for (const k of ['addEventListener', 'removeEventListener', 'dispatchEvent']) globalThis[k] = window[k].bind(window);
  for (const k of ['scrollY', 'innerWidth', 'innerHeight']) Object.defineProperty(globalThis, k, { get: () => window[k], configurable: true });
  globalThis.scrollTo = window.scrollTo = () => {};
  Object.defineProperty(globalThis, 'navigator', { value: window.navigator, configurable: true, writable: true });
  globalThis.matchMedia = window.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {} });
  globalThis.confirm = window.confirm = () => true;
  globalThis.requestAnimationFrame = window.requestAnimationFrame = cb => setTimeout(cb, 0);
  globalThis.fetch = window.fetch = async () => { throw new Error('network disabled in tests'); };
  const db = makeDb(role);
  window.supabase = { createClient: () => db };
  window.KOVA_SUPABASE = { url: 'https://staging-example.supabase.co', anonKey: 'sb_publishable_test' };
  // A fresh module instance per boot (app.js keeps module state).
  const app = await import(new URL(`js/app.js?boot=${role}`, root).href);
  window.dispatchEvent(new window.Event('DOMContentLoaded'));
  await settle();
  return { window, doc: window.document, db, app };
}

let n = 0;
const ok = (cond, msg) => { assert.ok(cond, msg); console.log('ok - ' + msg); n++; };

{
  const { doc, db, app } = await boot('owner');
  ok(!doc.getElementById('mfa').hidden && doc.getElementById('mfa-title').textContent === 'Waiting for an owner',
     'an owner signed in through a new phone waits for approval');
  const other = doc.querySelector('#mfa-approve [data-other-factor]');
  ok(other && !doc.querySelector('#mfa-approve [data-approve-own]'), 'the owner is offered their other authenticator, not self-approval from the unapproved session');
  other.click(); await settle();
  ok(doc.getElementById('mfa-title').textContent === 'Enter your two-factor code' && doc.getElementById('mfa-factor').value === 'f-old',
     '"Use my other authenticator" challenges the approved factor');
  ok([...doc.getElementById('mfa-factor').options].some(o => o.textContent === 'New phone (waiting for approval)'), 'the waiting phone is marked while two-factor is required');
  doc.getElementById('mfa-code').value = '123456';
  doc.getElementById('mfa-form').dispatchEvent(new doc.defaultView.Event('submit', { cancelable: true }));
  await settle(40);
  ok(db.state.calls.includes('verify:f-old:123456') && db.state.factor === 'f-old', 'the session is upgraded through the approved factor');
  ok(doc.getElementById('mfa-title').textContent === 'Waiting for an owner' && doc.querySelector('#mfa-approve [data-approve-own="f-new"]'),
     'back on the waiting screen, the owner is now offered to approve the new phone');
  ok(!app.state.authorized, 'and Tower stays closed until they do');
  doc.querySelector('#mfa-approve [data-approve-own="f-new"]').click();
  await settle(60);
  ok(db.state.approvals.has('f-new') && app.state.authorized && app.state.role === 'owner', 'approving the new phone opens Tower');
}
{
  const { doc, app } = await boot('editor');
  ok(doc.getElementById('mfa-title').textContent === 'Waiting for an owner', 'an editor signed in through a new phone waits too');
  ok(!doc.querySelector('#mfa-approve [data-other-factor]') && !doc.querySelector('#mfa-approve [data-approve-own]')
     && doc.querySelector('#mfa-approve [data-owner-must-approve]')?.textContent.includes('owner'),
     'an editor is not offered the switch and is told an owner must approve');
  ok(!app.state.authorized, 'and stays out of Tower');
}
console.log(`mfa flow: ${n} passed`);
process.exit(0);
