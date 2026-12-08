// System: database and storage health, retention tools.
'use strict';
import { html, raw, qs, qsa, fmtDate, fmtNum, fmtBytes, rel, table, badge, upgradeCard } from '../util.js';
import * as api from '../api.js';
import { state } from '../app.js';
import { versionsCard, loadSiteLive } from '../versions.js';
import * as push from '../push.js';
import * as mfa from '../mfa.js';

export default async function system(ctx) {
  let s;
  try { s = await api.system(); } catch (e) { if (e.needsUpgrade) { ctx.el.innerHTML = upgradeCard(); return; } throw e; }
  if (!ctx.alive()) return;
  const tile = (v, l, sub) => html`<div class="tile"><strong>${v}</strong><span>${l}</span>${sub ? html`<em class="delta muted" style="color:var(--muted)">${sub}</em>` : ''}</div>`;
  ctx.el.innerHTML = html`
    <div class="tiles">
      ${tile(fmtBytes(s.database_bytes), 'Database size', 'Postgres ' + String(s.postgres_version).split(' ')[0])}
      ${tile(fmtNum(s.reports?.count), 'Traffic reports', s.reports?.oldest ? 'oldest ' + rel(s.reports.oldest) : 'none')}
      ${tile(fmtNum(s.feedback?.count), 'Feedback items', fmtNum(s.feedback?.with_screenshot) + ' with screenshots')}
      ${tile(fmtBytes(s.screenshots?.bytes), 'Screenshot storage', fmtNum(s.screenshots?.count) + ' files')}
      ${tile(fmtNum(s.sessions?.count), 'Active sessions', fmtNum(s.sessions?.users) + ' users signed in')}
      ${tile(fmtNum(s.audit_rows), 'Audit entries', 'since migration 0003')}
    </div>
    <div data-versions style="margin-top:18px"></div>
    <section class="card" style="margin-top:18px" data-sources><div class="card-head"><h2>Install sources · 30 days</h2><span class="muted small">Every build that checked in, and whether it counts</span></div><div data-sources-body><p class="loading">Loading…</p></div></section>
    <section class="card" style="margin-top:18px" data-security><div class="card-head"><h2>Security</h2><span class="muted small">Two-factor sign-in for Tower</span></div><div data-security-body><p class="loading">Checking…</p></div></section>
    <section class="card" style="margin-top:18px" data-push><div class="card-head"><h2>Notifications on this device</h2><span data-push-badge></span></div><div data-push-body><p class="loading">Checking…</p></div></section>
    <section class="card" style="margin-top:18px"><div class="card-head"><h2>Tower on your iPhone</h2>${matchMedia('(display-mode: standalone)').matches || navigator.standalone ? badge('Installed here', 'ok') : ''}</div>
      <ol class="steps"><li>Open <strong>tower.kovamaps.com</strong> in Safari on the iPhone.</li><li>Tap Share, then <strong>Add to Home Screen</strong>, then Add.</li><li>Open Tower from the new icon and sign in with Google, or request an email and type the 6-digit code it contains.</li></ol>
      <p class="muted small" style="margin:8px 0 0">It is the same Tower, full screen, talking to the same Supabase project, with every change live. Pull down to refresh; it also refreshes when you come back to it. Updates arrive on their own the next time you open it.</p></section>
    <div class="grid two" style="margin-top:18px">
      <section class="card"><div class="card-head"><h2>Tables</h2><span class="muted small">Live row estimates</span></div>
        ${table(['Table', 'Rows', 'Size'], (s.tables || []).map(t => [html`<span class="mono">${t.name}</span>`, fmtNum(t.rows), fmtBytes(t.bytes)]))}</section>
      <section class="card danger-zone"><div class="card-head"><h2>Retention</h2></div>
        <p class="muted small">Traffic reports are short-lived by design. Purging old ones keeps the table small and removes stale pins from the map. Feedback is never purged from here; delete items one at a time from their record page.</p>
        <form data-purge class="row" style="margin-top:12px"><label class="narrow" style="flex:0 1 220px">Delete reports older than<select name="days">${[7, 14, 30, 90].map(d => html`<option value="${d}" ${raw(d === 30 ? 'selected' : '')}>${d} days</option>`)}</select></label><button class="danger" type="submit">Purge reports</button></form>
        <p class="muted small" style="margin-top:12px">Every purge is written to the audit log with the count removed.</p>
        <p class="muted small" style="margin-top:14px">Generated ${fmtDate(s.generated_at)}. <a href="#/system">Refresh</a></p></section>
    </div>`.s;
  renderPush(ctx);
  renderSecurity(ctx);
  renderSources(ctx);
  api.versions().then(v => { if (ctx.alive()) { const host = qs('[data-versions]', ctx.el); host.innerHTML = versionsCard(v, { detailed: true }).s; loadSiteLive(host, v.released); } }).catch(e => { if (!e.needsUpgrade) ctx.fail(e); });
  if (state.role === 'viewer') qs('[data-purge]', ctx.el)?.remove();
  const purge = qs('[data-purge]', ctx.el); if (purge) purge.onsubmit = async e => {
    e.preventDefault(); if (state.role === 'viewer') return; const days = Number(new FormData(e.currentTarget).get('days'));
    if (!confirm(`Permanently delete every traffic report older than ${days} days? This cannot be undone.`)) return;
    const b = e.currentTarget.querySelector('button'); b.disabled = true;
    try { const n = await api.purgeReports(days); ctx.notice(`${n} report${n === 1 ? '' : 's'} purged.`); await ctx.refreshStats(); if (ctx.alive()) await system(ctx); } catch (err) { ctx.fail(err); b.disabled = false; }
  };
}

// Two-factor for the signed-in admin, the owner's switch that requires it for everyone (0027), and which
// request header the database rate limits key signed-out apps on.
async function renderSecurity(ctx) {
  const card = ctx.el.querySelector('[data-security]'); if (!card) return;
  const body = card.querySelector('[data-security-body]'), db = api.client();
  let f, aal, who, ipSource = null;
  try { [f, aal, who] = await Promise.all([mfa.factors(db), mfa.assurance(db), api.whoami().catch(() => null)]); }
  catch (e) { if (ctx.alive()) body.innerHTML = html`<p class="muted">Two-factor status is unavailable: ${e.message}</p>`; return; }
  if (state.role === 'owner') { try { ipSource = await api.requestIpSource(); } catch { ipSource = null; } }
  if (!ctx.alive()) return;
  const enrolled = f.verified.length > 0, level = aal?.currentLevel || 'aal1';
  const known = !!who && 'mfa_required' in who, required = known && !!who.mfa_required;
  body.innerHTML = html`<dl class="kv">
      <dt>Your two-factor</dt><dd>${enrolled ? html`${badge('On', 'ok')} <span class="muted small">${level === 'aal2' ? 'this session used a code' : 'this session has not used a code yet'}</span>` : badge('Off')}</dd>
      <dt>Required for every admin</dt><dd>${known ? (required ? badge('Yes', 'ok') : badge('No')) : html`<span class="muted small">Needs migration 0027</span>`}</dd>
      ${ipSource ? html`<dt>Rate limits key signed-out apps on</dt><dd><span class="mono small">${ipSource}</span>${/^using none/.test(ipSource) ? html`<br><span class="muted small">Per-address limits are off; only the global daily limits apply. Check a header as described in docs/security-migration.md (IP header), then choose it:</span>` : ''}
        <form class="row" data-ip-form style="margin-top:6px"><select name="header">${['none', 'cf-connecting-ip', 'x-real-ip'].map(h => html`<option ${raw(ipSource.startsWith('using ' + h + ' ') ? 'selected' : '')}>${h}</option>`)}</select><button class="sm">Save</button></form></dd>` : ''}
    </dl>
    <div data-enrol hidden style="margin-top:12px"><p class="muted small" style="margin:0">Scan with an authenticator app (1Password, Google Authenticator, Authy…), then enter the 6-digit code it shows.</p>
      <img data-qr class="mfa-qr" alt="QR code that adds Kova Tower to an authenticator app"><p class="muted small">Or enter this key: <code data-secret></code></p>
      <form class="row" data-enrol-form><input data-code inputmode="numeric" autocomplete="one-time-code" pattern="[0-9 ]{6,7}" maxlength="7" required placeholder="123456" style="max-width:140px"><button class="sm">Turn on</button></form></div>
    <div class="row" style="margin-top:12px">
      ${enrolled ? html`<button type="button" class="sm ghost" data-mfa-remove>Remove two-factor</button>` : html`<button type="button" class="sm" data-mfa-enrol>Set up two-factor</button>`}
      ${known ? html`<button type="button" class="sm owner-only" data-mfa-require="${required ? 'off' : 'on'}">${required ? 'Stop requiring two-factor' : 'Require two-factor for every admin'}</button>` : ''}
    </div>
    <p class="muted small owner-only" style="margin:10px 0 0">Before two-factor can be required, every admin sets it up and an owner approves each authenticator on the Admins page (your own one from a session where you entered a code from it). Turning it on approves nothing by itself. Then each admin enters a code before Tower opens, and any authenticator added later (a new admin, a new phone) waits for an owner's approval.</p>`;
  const again = () => { if (ctx.alive()) renderSecurity(ctx); };
  const ipForm = body.querySelector('[data-ip-form]');
  if (ipForm) ipForm.onsubmit = async ev => {
    ev.preventDefault(); const h = new FormData(ipForm).get('header'), b = ipForm.querySelector('button');
    if (!confirm(h === 'none' ? 'Turn per-address limits off?' : `Key signed-out limits on ${h}? Only do this after checking that a forged ${h} does not change its fingerprint.`)) return;
    b.disabled = true;
    try { await api.setIpHeader(h); ctx.notice('Saved.'); again(); } catch (err) { ctx.fail(err); b.disabled = false; }
  };
  const enrolBtn = body.querySelector('[data-mfa-enrol]');
  if (enrolBtn) enrolBtn.onclick = async () => {
    enrolBtn.disabled = true;
    try {
      const e = await mfa.startEnrol(db); if (!ctx.alive()) return;
      const box = body.querySelector('[data-enrol]'), qr = box.querySelector('[data-qr]');
      qr.hidden = !e.qr; if (e.qr) qr.src = e.qr;
      box.querySelector('[data-secret]').textContent = e.secret; box.hidden = false; enrolBtn.hidden = true;
      const form = box.querySelector('[data-enrol-form]');
      form.onsubmit = async ev => { ev.preventDefault(); const b = form.querySelector('button'); b.disabled = true;
        try { await mfa.verifyCode(db, e.id, form.querySelector('[data-code]').value); ctx.notice('Two-factor is on.'); again(); } catch (err) { ctx.fail(err); b.disabled = false; } };
    } catch (err) { ctx.fail(err); enrolBtn.disabled = false; }
  };
  const removeBtn = body.querySelector('[data-mfa-remove]');
  if (removeBtn) removeBtn.onclick = async () => {
    if (level !== 'aal2') { ctx.fail(new Error('Sign out and back in with your code first: removing two-factor needs a session that used it.')); return; }
    if (required) { ctx.fail(new Error('Two-factor is required for every admin, so it cannot be removed. An owner can stop requiring it first.')); return; }
    if (!confirm('Remove two-factor from your account?')) return;
    removeBtn.disabled = true;
    try { for (const x of f.verified) await mfa.remove(db, x.id); ctx.notice('Two-factor removed.'); again(); } catch (err) { ctx.fail(err); removeBtn.disabled = false; }
  };
  const requireBtn = body.querySelector('[data-mfa-require]');
  if (requireBtn) requireBtn.onclick = async () => {
    const on = requireBtn.dataset.mfaRequire === 'on';
    if (on && (!enrolled || level !== 'aal2')) { ctx.fail(new Error('Set up two-factor and sign in with a code first, so you are not locked out.')); return; }
    // Approvals made while two-factor was optional could have come from anyone holding a password (they enrol
    // a phone, then approve it from the session it made). The owner confirms each one by name; the database
    // refuses the switch if any is left out, including one made after this list was loaded.
    let pending = [];
    if (on) {
      try {
        const [factors, people] = await Promise.all([api.mfaFactors(), api.admins()]);
        // Names come from whoever enrolled the factor: one line each, no control characters, so a name cannot
        // pose as another entry in the dialog.
        const plain = v => String(v ?? '').replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]+/g, ' ').trim().slice(0, 80);
        const email = id => plain(people.find(p => p.user_id === id)?.email || id);
        pending = factors.filter(x => x.approved && x.confirmed === false)
          .map(x => {
            // When it was approved next to when the approver last really signed in: an approval at a time the
            // approver was not around stands out.
            const by = people.find(p => p.user_id === x.approved_by);
            const seen = by?.last_sign_in_at ? `last signed in ${fmtDate(by.last_sign_in_at)}` : 'no sign-in recorded';
            return { id: x.factor_id, line: `• ${email(x.user_id)}: ${plain(x.friendly_name) || 'Authenticator'}, added ${fmtDate(x.created_at)}, approved ${x.approved_at ? fmtDate(x.approved_at) : '(time unknown)'} by ${x.approved_by ? `${email(x.approved_by)} (${seen})` : 'unknown'}` };
          });
      } catch (err) { ctx.fail(err); return; }
      if (!ctx.alive()) return;
    }
    const ask = !on ? 'Stop requiring two-factor for admins?'
      : 'Require two-factor for every admin? Each admin must have an authenticator, and every verified authenticator must be approved first.'
        + (pending.length ? '\n\nThese authenticators were approved while two-factor was optional. Confirm only if you know each one belongs to that admin (remove any you do not recognise first):\n' + pending.map(p => p.line).join('\n') : '');
    if (!confirm(ask)) return;
    requireBtn.disabled = true;
    try { await api.setRequireMfa(on, pending.map(p => p.id)); ctx.notice(on ? 'Two-factor is now required.' : 'Two-factor is now optional.'); again(); } catch (err) { ctx.fail(err); requireBtn.disabled = false; }
  };
}

async function renderPush(ctx) {
  const card = ctx.el.querySelector('[data-push]'); if (!card) return;
  const body = card.querySelector('[data-push-body]'), badgeEl = card.querySelector('[data-push-badge]');
  const st = await push.status().catch(() => 'unsupported'); if (!ctx.alive()) return;
  const T = [['feedback', 'New feedback'], ['signups', 'New accounts']];
  badgeEl.innerHTML = st === 'on' ? badge('On', 'ok').s : '';
  if (st === 'install-first') { body.innerHTML = '<p class="muted">On iPhone, notifications work in the installed app. Add Tower to your Home Screen (steps below), open it from the icon, then turn notifications on here.</p>'; return; }
  if (st === 'unsupported') { body.innerHTML = '<p class="muted">This browser cannot receive push notifications.</p>'; return; }
  if (st === 'denied') { body.innerHTML = '<p class="muted">Notifications are blocked for Tower on this device. Allow them in the system settings (iPhone: Settings → Notifications → Tower), then reload.</p>'; return; }
  const on = st === 'on', current = on ? await push.topics() : ['feedback', 'signups'];
  body.innerHTML = html`<p class="muted small" style="margin-top:0">Get a notification on this device when something needs you. Each device is set up on its own.</p>
    <div class="switches">${T.map(([k, l]) => html`<label class="inline switch"><input type="checkbox" data-topic="${k}" ${raw(current.includes(k) ? 'checked' : '')}><span><strong>${l}</strong></span></label>`)}</div>
    <div class="row" style="margin-top:12px">${on ? html`<button type="button" class="primary" data-push-test>Send a test</button><button type="button" class="ghost" data-push-off>Turn off on this device</button>` : html`<button type="button" class="primary" data-push-on>Turn on notifications</button>`}</div>`.s;
  const chosen = () => [...body.querySelectorAll('[data-topic]:checked')].map(i => i.dataset.topic);
  const run = async (b, fn, msg) => { b.disabled = true; try { await fn(); if (msg) ctx.notice(msg); await renderPush(ctx); } catch (e) { ctx.fail(e); b.disabled = false; } };
  body.querySelector('[data-push-on]')?.addEventListener('click', e => run(e.currentTarget, () => push.enable(chosen()), 'Notifications are on for this device.'));
  body.querySelector('[data-push-off]')?.addEventListener('click', e => run(e.currentTarget, () => push.disable(), 'Notifications are off for this device.'));
  body.querySelector('[data-push-test]')?.addEventListener('click', e => run(e.currentTarget, async () => { const r = await push.test(); if (!r?.sent) throw new Error('No notification was delivered (' + (r?.devices ?? 0) + ' devices). Turn notifications off and on again.'); }, 'Test sent.'));
  if (on) body.querySelectorAll('[data-topic]').forEach(i => i.onchange = () => push.setTopics(chosen()).then(() => ctx.notice('Saved.')).catch(ctx.fail));
}

// Builds seen in the last 30 days with their channel; editors can mark a CI or test build so it never counts.
async function renderSources(ctx) {
  const host = ctx.el.querySelector('[data-sources-body]'); if (!host) return;
  let rows, tests;
  try { [rows, tests] = await Promise.all([api.recentClients(), api.testBuilds()]); } catch (e) { host.innerHTML = e.needsUpgrade ? '<p class="muted small">Needs migration 0016.</p>' : html`<p class="muted small">${e.message}</p>`.s; return; }
  if (!ctx.alive()) return;
  const marked = new Map(tests.map(t => [`${t.platform}|${t.app_version}|${t.build}`, t]));
  const groups = new Map();
  for (const r of rows) { const k = `${r.platform}|${r.app_version}|${r.build ?? ''}|${r.channel}`; const g = groups.get(k) || { ...r, n: 0 }; g.n++; if (r.last_seen > g.last_seen) g.last_seen = r.last_seen; groups.set(k, g); }
  const list = [...groups.values()].sort((a, b) => b.last_seen.localeCompare(a.last_seen));
  const P = { ios: 'iOS', android: 'Android', web: 'Web' };
  const status = g => { const t = marked.get(`${g.platform}|${g.app_version}|${g.build}`);
    if (!g.build || g.build === 'dev') return [badge('Dev build'), ''];
    if (state.role === 'viewer') return [t ? badge('Test build', 'tone-seen') : !['production', 'beta'].includes(g.channel) ? badge(g.channel + ' channel') : badge('Counted', 'ok'), ''];
    if (t) return [badge('Test build', 'tone-seen'), html`<button type="button" class="sm ghost" data-unmark="${g.platform}|${g.app_version}|${g.build}" title="${t.note || ''}">Count it</button>`];
    if (!['production', 'beta'].includes(g.channel)) return [badge(g.channel + ' channel'), ''];
    return [badge('Counted', 'ok'), html`<button type="button" class="sm ghost" data-mark="${g.platform}|${g.app_version}|${g.build}">Mark as test</button>`]; };
  host.innerHTML = html`${table(['App', 'Version', 'Build', 'Channel', 'Installs', 'Last seen', 'Status', ''], list.map(g => { const [st, btn] = status(g); return [P[g.platform] || g.platform, g.app_version, g.build || '—', g.channel, fmtNum(g.n), rel(g.last_seen), st, btn]; }), { emptyText: 'No check-ins in 30 days.' })}
    <p class="muted small" style="margin:10px 0 0">Only counted builds appear in Users by platform and the version registry. Apps can also send <code>channel: "test"</code> from CI (see the contract), which is excluded automatically. ${fmtNum(tests.length)} builds are marked as test.</p>`.s;
  const act = async (b, fn, msg) => { b.disabled = true; try { await fn(); ctx.notice(msg); await renderSources(ctx); } catch (e) { ctx.fail(e); b.disabled = false; } };
  qsa('[data-mark]', host).forEach(b => b.onclick = () => { const [p, v, bu] = b.dataset.mark.split('|'); if (confirm(`Stop counting ${P[p]} ${v} build ${bu}? Its installs leave every count.`)) act(b, () => api.markTestBuild(p, v, bu, 'Marked in Tower'), 'Marked as a test build.'); });
  qsa('[data-unmark]', host).forEach(b => b.onclick = () => { const [p, v, bu] = b.dataset.unmark.split('|'); act(b, () => api.unmarkTestBuild(p, v, bu), 'This build counts again.'); });
}
