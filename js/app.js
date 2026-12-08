// Boot, sign-in, theme, navigation and the hash router. Pages live in ./pages/*.js and export
// a default async render(ctx). Nothing private renders until is_admin() says yes.
'use strict';
import { $, qsa, html, raw, upgradeCard } from './util.js';
import { icon } from './icons.js';
import * as api from './api.js';
import { VERSION, BUILD } from './version.js';
import { readCallback, callbackMessage, parsePastedSignIn } from './auth-url.js';
import * as mfa from './mfa.js';
// Pages load on first visit, so the first paint only waits for the shell and one page.
const lazy = (file, name = 'default') => async ctx => (await import(`./pages/${file}.js`))[name](ctx);
const home = lazy('home'), activity = lazy('activity'), users = lazy('users'), userProfile = lazy('users', 'userProfile');
const feedback = lazy('feedback'), feedbackDetail = lazy('feedback', 'feedbackDetail'), reports = lazy('reports'), reportDetail = lazy('reports', 'reportDetail');
const venues = lazy('venues'), venueDetail = lazy('venues', 'venueDetail'), feeds = lazy('feeds'), feedDetail = lazy('feeds', 'feedDetail');
const mapDataPage = lazy('mapdata'), errorsPage = lazy('errors'), moderationPage = lazy('moderation');
const admins = lazy('admins'), search = lazy('search'), controls = lazy('controls'), system = lazy('system'), messagesPage = lazy('messages');

const routes = [
  [/^\/?$/, home, 'Home'],
  [/^\/activity$/, activity, 'Activity'],
  [/^\/users$/, users, 'Users'],
  [/^\/users\/([^/]+)$/, userProfile, 'User'],
  [/^\/feedback$/, feedback, 'Feedback'],
  [/^\/feedback\/([^/]+)$/, feedbackDetail, 'Feedback'],
  [/^\/reports$/, reports, 'Reports'],
  [/^\/reports\/([^/]+)$/, reportDetail, 'Report'],
  [/^\/map-data$/, mapDataPage, 'Map data'],
  [/^\/errors$/, errorsPage, 'Errors'],
  [/^\/moderation$/, moderationPage, 'Moderation', 'editor'],  // reporter ids and hidden report locations: editors and owners
  [/^\/venues$/, venues, 'Venues'],
  [/^\/venues\/([^/]+)$/, venueDetail, 'Venue'],
  [/^\/feeds$/, feeds, 'Incident feeds'],
  [/^\/feeds\/([^/]+)$/, feedDetail, 'Incident feed'],
  [/^\/admins$/, admins, 'Admins'],
  [/^\/search$/, search, 'Search'],
  [/^\/controls$/, controls, 'App controls'],
  [/^\/system$/, system, 'System'],
  [/^\/messages$/, messagesPage, 'Messages'],
];

const NAV = [
  ['/', 'Home', 'home'], ['/activity', 'Activity', 'activity'],
  ['group', 'Records'],
  ['/users', 'Users', 'users'], ['/feedback', 'Feedback', 'feedback', 'feedback_new'], ['/reports', 'Reports', 'reports'], ['/moderation', 'Moderation', 'flag', null, 'editor'],
  ['/map-data', 'Map data', 'map'], ['/venues', 'Venues', 'venues'], ['/feeds', 'Incident feeds', 'feeds'],
  ['group', 'Console'],
  ['/messages', 'Messages', 'message'], ['/controls', 'App controls', 'controls'], ['/system', 'System', 'system'], ['/errors', 'Errors', 'bug'], ['/admins', 'Admins', 'admins'],
];

// role starts (and falls back) at 'viewer': the UI never shows write controls it cannot confirm. The database decides anyway.
export const state = { session: null, authorized: false, epoch: 0, stats: null, user: null, role: 'viewer' };

export const fail = error => { const b = $('banner'); b.textContent = error?.message || String(error); b.hidden = false; console.error(error); };
export const clearBanner = () => { $('banner').hidden = true; };
let noticeTimer;
export const notice = text => { const n = $('notice'); n.textContent = text; n.hidden = false; clearTimeout(noticeTimer); noticeTimer = setTimeout(() => { n.hidden = true; }, 3200); };

// ---- Theme -------------------------------------------------------------------------------------
function applyTheme(next) {
  if (next) document.documentElement.dataset.theme = next; else delete document.documentElement.dataset.theme;
  try { next ? localStorage.setItem('tower-theme', next) : localStorage.removeItem('tower-theme'); } catch {}
}
$('theme').innerHTML = icon('theme'); $('menu').innerHTML = icon('menu'); $('refresh').innerHTML = icon('refresh'); $('search-form').insertAdjacentHTML('afterbegin', icon('search'));
$('theme').onclick = () => {
  const dark = matchMedia('(prefers-color-scheme: dark)').matches;
  const current = document.documentElement.dataset.theme || (dark ? 'dark' : 'light');
  applyTheme(current === 'dark' ? 'light' : 'dark');
};

// ---- Sidebar ----------------------------------------------------------------------------------
const sidebar = $('sidebar'), scrim = $('scrim');
function openMenu(open) { sidebar.classList.toggle('open', open); scrim.hidden = !open; $('menu').setAttribute('aria-expanded', String(open)); }
$('menu').onclick = () => openMenu(!sidebar.classList.contains('open'));
scrim.onclick = () => openMenu(false);

// A route or nav entry marked 'editor' is for editors and owners only (the database refuses viewers too).
const allowed = minRole => minRole !== 'editor' || state.role === 'editor' || state.role === 'owner';

export function renderNav() {
  const path = currentPath();
  const counts = { ...(state.stats || {}) };
  if (counts.feedback_new == null) counts.feedback_new = counts.feedback_by_status?.new;
  $('nav').innerHTML = html`${NAV.filter(e => allowed(e[4])).map(([p, label, iconName, countKey]) => p === 'group'
    ? html`<div class="group">${label}</div>`
    : html`<a href="#${p}" ${raw(path === p || (p !== '/' && path.startsWith(p + '/')) ? 'aria-current="page"' : '')}><span class="ico">${icon(iconName)}</span><span>${label}</span>${countKey && counts[countKey] ? html`<span class="badge accent count">${counts[countKey]}</span>` : ''}</a>`
  )}`;
  const tab = (p, label, iconName, count) => html`<a href="#${p}" ${raw(path === p || (p !== '/' && path.startsWith(p + '/')) ? 'aria-current="page"' : '')}>${icon(iconName)}<span>${label}</span>${count ? html`<span class="badge accent count">${count}</span>` : ''}</a>`;
  $('tabbar').innerHTML = html`${tab('/', 'Home', 'home')}${tab('/users', 'Users', 'users')}${tab('/feedback', 'Feedback', 'feedback', counts.feedback_new)}${tab('/controls', 'Controls', 'controls')}<button type="button" data-more>${icon('more')}<span>More</span></button>`.s;
  $('tabbar').querySelector('[data-more]').onclick = () => openMenu(true);
}
let statsAt = 0, statsInFlight = null;
export async function refreshStats({ maxAge = 0 } = {}) {
  if (state.stats && Date.now() - statsAt < maxAge) return state.stats;
  // Callers arriving while a fetch is running share it instead of starting another.
  statsInFlight ||= api.stats().then(s => { state.stats = s; statsAt = Date.now(); renderNav(); return s; }).finally(() => { statsInFlight = null; });
  try { await statsInFlight; } catch (e) { if (!e.needsUpgrade) throw e; }
  return state.stats;
}

// ---- Search box --------------------------------------------------------------------------------
document.addEventListener('keydown', e => { if (e.key === '/' && !e.metaKey && !e.ctrlKey && !/^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement?.tagName) && state.authorized) { e.preventDefault(); $('search').focus(); $('search').select(); } });
$('search-form').onsubmit = e => { e.preventDefault(); const q = $('search').value.trim(); if (q) location.hash = '/search?q=' + encodeURIComponent(q); };

// ---- Refresh, pull to refresh, home-screen app ----------------------------------------------------
let refreshing = null;
export function refreshNow() {
  if (!state.authorized) return Promise.resolve();
  refreshing ||= (async () => {
    // Re-check admin access and role first: a demotion or revocation since sign-in rebuilds the console.
    const epoch = state.epoch;
    try { const { data } = await api.client().auth.getSession(); if (data?.session) await acceptSession(data.session); } catch {}
    if (epoch !== state.epoch || !state.authorized) return;
    await Promise.all([refreshStats().catch(() => {}), route()]);
  })().finally(() => { refreshing = null; });
  return refreshing;
}
$('refresh').onclick = async () => { const b = $('refresh'); b.disabled = true; try { await refreshNow(); notice('Up to date.'); } finally { b.disabled = false; } };
(() => {
  const ptr = document.createElement('div'); ptr.id = 'ptr'; ptr.setAttribute('aria-hidden', 'true'); ptr.innerHTML = icon('refresh'); document.body.append(ptr);
  let startY = null, pull = 0;
  addEventListener('touchstart', e => { startY = scrollY <= 0 && state.authorized && !sidebar.classList.contains('open') ? e.touches[0].clientY : null; pull = 0; }, { passive: true });
  addEventListener('touchmove', e => { if (startY == null) return; pull = Math.max(0, Math.min(120, e.touches[0].clientY - startY)); ptr.style.transform = `translate(-50%, ${pull - 60}px) rotate(${pull * 3}deg)`; }, { passive: true });
  addEventListener('touchend', async () => {
    if (startY == null) return; startY = null;
    if (pull < 70) { ptr.style.transform = ''; return; }
    ptr.style.transform = 'translate(-50%, 10px)'; ptr.classList.add('spin');
    try { await refreshNow(); } finally { ptr.classList.remove('spin'); ptr.style.transform = ''; }
  });
})();
// Coming back to the app after a while (switching apps on the phone) reloads what is on screen.
let hiddenAt = 0;
document.addEventListener('visibilitychange', () => { if (document.hidden) hiddenAt = Date.now(); else if (hiddenAt && Date.now() - hiddenAt > 60000) refreshNow(); });
if ('serviceWorker' in navigator && (location.protocol === 'https:' || location.hostname === 'localhost')) addEventListener('load', () => navigator.serviceWorker.register('./sw.js').catch(() => {}));

// ---- Router -----------------------------------------------------------------------------------
const currentPath = () => (location.hash.replace(/^#/, '') || '/').split('?')[0];
let renderToken = 0;
export async function route() {
  if (!state.authorized) return;
  const hash = location.hash.replace(/^#/, '') || '/';
  const [path, qsPart] = hash.split('?');
  const query = Object.fromEntries(new URLSearchParams(qsPart || ''));
  const token = ++renderToken, epoch = state.epoch;
  openMenu(false); clearBanner();
  // Keep sidebar counts (new feedback) fresh while moving around, without a call per click.
  if (Date.now() - statsAt > 30000) refreshStats().catch(() => {});
  const outlet = $('outlet');
  for (const [re, page, title, minRole] of routes) {
    const m = path.match(re);
    if (!m) continue;
    renderNav();
    setTitle(title);
    if (!allowed(minRole)) {
      outlet.innerHTML = html`<section class="card" data-not-allowed><h2>Not available</h2><p class="muted">${title} is for editors and owners. <a href="#/">Go home</a>.</p></section>`.s;
      return;
    }
    outlet.innerHTML = '<p class="loading">Loading…</p>';
    const ctx = {
      el: outlet, params: m.slice(1).map(decodeURIComponent), query, user: state.user,
      alive: () => token === renderToken && epoch === state.epoch && state.authorized,
      title: setTitle, notice, fail, refreshStats,
    };
    try { await page(ctx); } catch (e) { if (ctx.alive()) renderError(outlet, e); }
    if (ctx.alive()) $('main').focus({ preventScroll: true });
    return;
  }
  renderNav(); setTitle('Not found');
  outlet.innerHTML = '<section class="card"><h2>Not found</h2><p class="muted">That page does not exist. <a href="#/">Go home</a>.</p></section>';
}
export function renderError(el, e) {
  if (e?.needsUpgrade) el.innerHTML = upgradeCard();
  else { el.innerHTML = html`<section class="card"><h2>Something went wrong</h2><p class="muted">${e?.message || String(e)}</p></section>`.s; }
}
function setTitle(text) { $('page-title').textContent = text; document.title = text === 'Home' ? 'Kova Tower' : text + ' · Kova Tower'; }
window.addEventListener('hashchange', route);

// ---- Auth -------------------------------------------------------------------------------------
function showLogin(show) {
  $('login').hidden = !show; $('mfa').hidden = true; $('outlet').hidden = show; $('search-form').hidden = show; $('signed-in').hidden = show; $('signout').hidden = show;
  document.body.classList.toggle('authed', !show); $('tabbar').hidden = show; $('refresh').hidden = show;
  if (show) { $('nav').innerHTML = ''; $('tabbar').innerHTML = ''; setTitle('Kova Tower'); }
}
// The two-factor screen's enrolment seed (QR code and key) must not outlive the session that made it.
const wipeMfaPanel = () => {
  mfa.wipeEnrolment({ qr: $('mfa-qr'), secret: $('mfa-secret'), code: $('mfa-code'), form: $('mfa-form'), box: $('mfa-enrol') });
  const a = $('mfa-approve'); if (a) { a.replaceChildren(); a.hidden = true; }
  const l = $('mfa-factor-label'); if (l) { l.hidden = true; $('mfa-factor').replaceChildren(); $('mfa-factor').onchange = null; }
};
function clearPrivate() {
  state.authorized = false; state.user = null; state.stats = null; state.role = 'viewer'; state.epoch++; mfaPending = false; api.clearCaches();
  wipeMfaPanel();
  document.body.classList.remove('role-viewer', 'role-editor', 'role-owner'); $('role-note').hidden = true;
  $('outlet').replaceChildren(); showLogin(true);
}
let accepting = null;
function acceptSession(session) {
  if (!session) { clearPrivate(); return Promise.resolve(); }
  // Same account (a token refresh): keep the console only while its admin access and role are unchanged.
  if (state.authorized && state.user?.id === session.user.id) return revalidate(session);
  if (accepting?.id === session.user.id) return accepting.promise;
  const promise = doAccept(session).finally(() => { if (accepting?.promise === promise) accepting = null; });
  accepting = { id: session.user.id, promise };
  return promise;
}
let mfaPending = false;
let revalidating = null;
function revalidate(session) {
  revalidating ||= (async () => {
    const epoch = state.epoch;
    let who = null, error = null;
    try { who = await api.whoami(); } catch (e) { error = e; }
    if (epoch !== state.epoch || !state.authorized) return;
    if (mfa.mustReaccept(state.role, who, error)) await doAccept(session);
  })().finally(() => { revalidating = null; });
  return revalidating;
}
async function notAdmin() { clearPrivate(); notice('This account is not an admin.'); await api.client().auth.signOut(); }
async function doAccept(session) {
  clearPrivate(); const epoch = state.epoch;
  try {
    // Two-factor first: with require_admin_mfa on, is_admin() is false until the session is aal2 (0027).
    const [status, aal] = await Promise.all([api.mfaStatus(), mfa.assurance(api.client()).catch(() => null)]);
    if (epoch !== state.epoch) return;
    if (status && !status.listed) { await notAdmin(); return; }
    const gate = mfa.gateFor(status, aal);
    if (gate !== 'none') { await showMfa(gate, epoch, status); return; }
    const [admin, who] = await Promise.all([api.isAdmin(), api.whoami().catch(() => null)]);
    if (epoch !== state.epoch) return;
    if (!admin) { await notAdmin(); return; }
    state.authorized = true; state.user = session.user;
    state.role = ['owner', 'editor', 'viewer'].includes(who?.role) ? who.role : ['owner', 'editor', 'viewer'].includes(status?.role) ? status.role : 'viewer';
    state.mfa = { required: !!(who?.mfa_required ?? status?.required), aal: who?.aal || status?.aal || aal?.currentLevel || 'aal1' };
    document.body.classList.toggle('role-viewer', state.role === 'viewer');
    document.body.classList.toggle('role-editor', state.role === 'editor');
    document.body.classList.toggle('role-owner', state.role === 'owner');
    $('role-note').hidden = state.role !== 'viewer';
    showLogin(false);
    $('signed-in').textContent = 'Signed in as ' + (session.user.email || session.user.id);
    refreshStats().catch(fail);
    await route();
  } catch (e) { if (epoch === state.epoch) { clearPrivate(); fail(e); } }
}

// Signed in through an authenticator still waiting for approval while another one is approved: offer to use
// that one instead (a new challenge moves the session onto it).
// Only owners are offered the switch; anyone else is told that an owner approves authenticators.
async function offerOtherFactor(db, status, epoch) {
  const approved = status?.approved_factors || [];
  const box = $('mfa-approve');
  if (status?.role !== 'owner') {
    const p = document.createElement('p'); p.className = 'muted small'; p.dataset.ownerMustApprove = '1';
    p.textContent = 'Only a Tower owner can approve an authenticator. Ask one to approve yours on the Admins page.';
    box.replaceChildren(p); box.hidden = false;
    return;
  }
  if (!approved.length) return;
  const b = document.createElement('button'); b.type = 'button'; b.className = 'sm'; b.dataset.otherFactor = '1';
  b.textContent = 'Use my other authenticator';
  b.onclick = () => { if (epoch === state.epoch) showMfa('challenge', epoch, status); };
  const p = document.createElement('p'); p.className = 'muted small';
  p.textContent = 'You signed in with an authenticator that is still waiting for approval. Enter a code from your approved one instead.';
  box.replaceChildren(p, b); box.hidden = false;
}

async function offerOwnApproval(epoch) {
  const box = $('mfa-approve'), me = (await api.client().auth.getUser()).data?.user?.id;
  const waiting = (await api.mfaFactors()).filter(f => f.user_id === me && !f.approved);
  if (epoch !== state.epoch || !mfaPending || !waiting.length) return;
  $('mfa-text').textContent = 'Two-factor is required, and a new authenticator on your account is waiting for approval. Approve it only if you added it yourself. If you did not, remove it in your authenticator settings and tell another owner.';
  box.replaceChildren(...waiting.map(f => {
    const row = document.createElement('div'); row.className = 'row';
    const label = document.createElement('span'); label.textContent = `${f.friendly_name || 'Authenticator'} · added ${new Date(f.created_at).toLocaleString()}`;
    const b = document.createElement('button'); b.type = 'button'; b.className = 'sm'; b.textContent = 'Approve'; b.dataset.approveOwn = f.factor_id;
    b.onclick = async () => {
      if (!confirm('Approve this authenticator? Only if you added it yourself.')) return;
      b.disabled = true;
      try { await api.approveMfaFactor(f.factor_id); notice('Authenticator approved.'); const s = await api.client().auth.getSession(); if (s.data?.session) await acceptSession(s.data.session); }
      catch (e) { fail(e); b.disabled = false; }
    };
    row.append(label, b); return row;
  }));
  box.hidden = false;
}

// The two-factor screen: 'challenge' asks for a code from an enrolled app; 'enrol' sets one up first.
async function showMfa(mode, epoch, status) {
  const db = api.client();
  mfaPending = true;
  showLogin(true); $('login').hidden = true; $('mfa').hidden = false;
  let factorId = null;
  wipeMfaPanel(); $('mfa-form').hidden = false;
  if (mode === 'approval') {
    $('mfa-title').textContent = 'Waiting for an owner';
    $('mfa-text').textContent = 'Two-factor is required, and an authenticator on this account has not been approved yet. Ask a Tower owner to approve it (Admins page). If you did not add a new authenticator, tell an owner now. Once approved, reload this page.';
    $('mfa-form').hidden = true;
    // An owner who signed in with an approved authenticator can approve their own new one here (the Admins page
    // stays closed until they do). The database checks the session again on approval.
    if (status?.can_approve) await offerOwnApproval(epoch);
    else await offerOtherFactor(db, status, epoch);
    return;
  }
  if (mode === 'challenge') {
    const { verified } = await mfa.factors(db);
    if (epoch !== state.epoch || !mfaPending) return;
    factorId = mfa.pickChallengeFactor(verified, status?.approved_factors);
    $('mfa-title').textContent = 'Enter your two-factor code';
    $('mfa-text').textContent = 'Open your authenticator app and type the 6-digit code for Kova Tower.';
    $('mfa-enrol').hidden = true;
    // With two or more authenticators, let the admin choose (approved ones first, the waiting ones marked).
    if (verified.length > 1) {
      const ok = new Set(status?.approved_factors || []), sel = $('mfa-factor');
      sel.replaceChildren(...[...verified].sort((a, b) => ok.has(b.id) - ok.has(a.id)).map(f => {
        const o = document.createElement('option'); o.value = f.id;
        o.textContent = (f.friendly_name || 'Authenticator') + (ok.has(f.id) || !status?.required ? '' : ' (waiting for approval)');
        o.selected = f.id === factorId; return o;
      }));
      sel.onchange = () => { factorId = sel.value; };
      $('mfa-factor-label').hidden = false;
    }
  } else {
    $('mfa-title').textContent = 'Set up two-factor sign-in';
    $('mfa-text').textContent = 'Tower requires a second step for admins. Scan this code with an authenticator app (1Password, Google Authenticator, Authy…), then type the 6-digit code it shows.';
    const e = await mfa.startEnrol(db);
    // Signed out or switched account while the factor was being made: never show its seed.
    if (epoch !== state.epoch || !mfaPending) return;
    factorId = e.id;
    const qr = $('mfa-qr'); qr.hidden = !e.qr; if (e.qr) qr.src = e.qr;
    $('mfa-secret').textContent = e.secret;
    $('mfa-enrol').hidden = false;
  }
  if (epoch !== state.epoch) return;
  $('mfa-code').value = ''; $('mfa-code').focus();
  $('mfa-form').onsubmit = async ev => {
    ev.preventDefault(); const b = $('mfa-verify'); b.disabled = true; clearBanner();
    try {
      await mfa.verifyCode(db, factorId, $('mfa-code').value);
      if (epoch !== state.epoch) return;
      mfaPending = false; wipeMfaPanel();
      const { data } = await db.auth.getSession();
      await acceptSession(data.session);
    } catch (err) { fail(err); } finally { b.disabled = false; }
  };
}

window.addEventListener('DOMContentLoaded', async () => {
  $('tower-version').textContent = `Tower ${VERSION} (build ${BUILD})`;
  const config = window.KOVA_SUPABASE;
  if (!window.supabase || !config?.url || !config?.anonKey || config.anonKey === 'REPLACE_ME') {
    fail(new Error('Setup required: set the public anon key in config.js and make sure the Supabase client loaded.'));
    showLogin(true); qsa('#login button').forEach(b => { b.disabled = true; }); return;
  }
  // Sign-in redirects: PKCE brings ?code= (exchanged by supabase-js during start-up); failures bring error
  // parameters. Either way the parameters leave the address bar once handled.
  const callback = readCallback(location.href);
  if (callback.error) fail(new Error(callbackMessage(callback.error)));
  if (callback.touched && !callback.code) history.replaceState(null, '', callback.cleaned);
  const db = window.supabase.createClient(config.url, config.anonKey, { auth: { flowType: 'pkce', detectSessionInUrl: true, persistSession: true, autoRefreshToken: true } });
  api.init(db);
  $('mfa-cancel').onclick = async () => { clearPrivate(); try { api.unwrap(await db.auth.signOut()); } catch (e) { fail(e); } };
  const redirect = () => { const u = new URL('./', location.href); u.hash = ''; u.search = ''; return u.href; };
  $('google-signin').onclick = async () => { clearBanner(); try { api.unwrap(await db.auth.signInWithOAuth({ provider: 'google', options: { redirectTo: redirect() } })); } catch (e) { fail(e); } };
  $('login-form').onsubmit = async e => {
    e.preventDefault(); $('send-link').disabled = true; clearBanner();
    try { api.unwrap(await db.auth.signInWithOtp({ email: $('email').value.trim(), options: { emailRedirectTo: redirect(), shouldCreateUser: false } })); notice('Check your email.'); $('login-form').hidden = true; $('code-form').hidden = false; $('code').focus(); }
    catch (err) { fail(err); } finally { $('send-link').disabled = false; }
  };
  $('code-form').onsubmit = async e => {
    e.preventDefault(); $('verify-code').disabled = true; clearBanner();
    try {
      // The home-screen app cannot receive the email link, so the 6-digit code from the email is typed here.
      // Supabase verify links are not redeemed here: that would skip PKCE's binding to the requesting browser.
      const pasted = parsePastedSignIn($('code').value);
      if (pasted?.kind === 'link') throw new Error('Open the link in the browser you asked from, or type the 6-digit code from the email.');
      if (pasted?.kind === 'otp') api.unwrap(await db.auth.verifyOtp({ email: $('email').value.trim(), token: pasted.token, type: 'email' }));
      else if (pasted?.kind === 'code') api.unwrap(await db.auth.exchangeCodeForSession(pasted.code));
      else throw new Error('Type the 6-digit code from the email.');
      $('code').value = '';
    }
    catch (err) { fail(err.message?.includes('expired') || err.message?.includes('invalid') ? new Error('That link or code is wrong or has expired. Request a new email.') : err); }
    finally { $('verify-code').disabled = false; }
  };
  $('code-back').onclick = () => { $('code-form').hidden = true; $('login-form').hidden = false; $('email').focus(); };
  $('signout').onclick = async () => { clearPrivate(); try { api.unwrap(await db.auth.signOut()); notice('Signed out.'); } catch (e) { fail(e); } };
  // Do not await Supabase calls inside onAuthStateChange: schedule them after its auth lock releases.
  db.auth.onAuthStateChange((event, session) => {
    if (event === 'SIGNED_OUT') { clearPrivate(); return; }
    // While the two-factor screen is up, a token refresh must not restart it (a new QR code mid-scan).
    if (event === 'TOKEN_REFRESHED' && mfaPending) return;
    if (event === 'INITIAL_SESSION' || event === 'SIGNED_IN' || event === 'TOKEN_REFRESHED' || event === 'MFA_CHALLENGE_VERIFIED') setTimeout(() => acceptSession(session), 0);
  });
  try {
    const { data, error } = await db.auth.getSession();
    if (callback.code && readCallback(location.href).touched) history.replaceState(null, '', readCallback(location.href).cleaned);
    if (error) throw error;
    await acceptSession(data.session);
  } catch (e) { fail(e); }
});
