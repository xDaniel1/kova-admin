// Moderation is for editors and owners (js/app.js, the real file, against a stubbed Supabase client):
//   viewers get no Moderation nav item, and #/moderation shows "Not available" without calling admin_moderation;
//   editors and owners see the item and the page loads the queue. Run: node tests/role-nav.test.mjs
import { JSDOM } from 'jsdom';
import { readFileSync } from 'node:fs';
import assert from 'node:assert/strict';

const root = new URL('../', import.meta.url);
const markup = readFileSync(new URL('index.html', root), 'utf8');
const body = markup.slice(markup.indexOf('<body'), markup.lastIndexOf('</body>') + 7).replace(/<script[\s\S]*?<\/script>/g, '');
const tick = () => new Promise(r => setTimeout(r, 0));
async function settle(n = 40) { for (let i = 0; i < n; i++) await tick(); }

function makeDb(role) {
  const calls = [];
  const user = { id: '00000000-0000-0000-0000-0000000000a9', email: role + '@kova.test' };
  const answers = {
    admin_mfa_status: () => ({ listed: true, role, required: false, aal: 'aal1', approved: true, unapproved: 0, can_approve: false, approved_factors: [] }),
    is_admin: () => true,
    admin_whoami: () => ({ role, aal: 'aal1', mfa_required: false }),
    // The database's rule (0027): viewers are refused.
    admin_moderation: () => role === 'viewer' ? { error: { message: 'Editors only', code: '42501' } }
      : { threshold: 3, hides: true, flags_30d: 0, hidden_count: 0, pending_offset: 0, pending: [], flagged: [], flaggers: [], blocked: [] },
  };
  return {
    calls,
    rpc(name, args) {
      calls.push(name);
      const f = answers[name];
      const out = f ? f(args || {}) : null;
      const result = out && out.error ? { data: null, error: out.error } : { data: out, error: null };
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
      getSession: async () => ({ data: { session: { user, access_token: 't' } }, error: null }),
      getUser: async () => ({ data: { user }, error: null }),
      onAuthStateChange() { return { data: { subscription: { unsubscribe() {} } } }; },
      signOut: async () => ({ error: null }),
      mfa: {
        listFactors: async () => ({ data: { all: [], totp: [] }, error: null }),
        getAuthenticatorAssuranceLevel: async () => ({ data: { currentLevel: 'aal1', nextLevel: 'aal1' }, error: null }),
      },
    },
  };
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
  globalThis.confirm = window.confirm = () => false;
  globalThis.requestAnimationFrame = window.requestAnimationFrame = cb => setTimeout(cb, 0);
  globalThis.fetch = window.fetch = async () => { throw new Error('network disabled in tests'); };
  const db = makeDb(role);
  window.supabase = { createClient: () => db };
  window.KOVA_SUPABASE = { url: 'https://staging-example.supabase.co', anonKey: 'sb_publishable_test' };
  const app = await import(new URL(`js/app.js?nav=${role}`, root).href);
  window.dispatchEvent(new window.Event('DOMContentLoaded'));
  await settle();
  return { window, doc: window.document, db, app };
}

let n = 0;
const ok = (cond, msg) => { assert.ok(cond, msg); console.log('ok - ' + msg); n++; };
const navHas = (doc, path) => !!doc.querySelector(`#nav a[href="#${path}"]`);

{
  const { window, doc, db, app } = await boot('viewer');
  ok(app.state.authorized && app.state.role === 'viewer', 'a viewer is signed in');
  ok(!navHas(doc, '/moderation') && navHas(doc, '/reports'), 'a viewer has no Moderation nav item (Reports stays)');
  window.location.hash = '#/moderation'; await app.route(); await settle();
  ok(doc.querySelector('#outlet [data-not-allowed]') && !db.calls.includes('admin_moderation'), 'a viewer opening #/moderation gets "Not available" and no moderation call');
}
for (const role of ['editor', 'owner']) {
  const { window, doc, db, app } = await boot(role);
  ok(navHas(doc, '/moderation'), `an ${role} has the Moderation nav item`);
  window.location.hash = '#/moderation'; await app.route(); await settle();
  ok(!doc.querySelector('#outlet [data-not-allowed]') && db.calls.includes('admin_moderation') && doc.querySelector('#outlet h2')?.textContent === 'Waiting for a decision',
     `an ${role} opening #/moderation gets the queue`);
}
console.log(`role nav: ${n} passed`);
process.exit(0);
