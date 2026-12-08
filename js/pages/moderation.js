// Moderation: community traffic reports others flagged, who flags the most, and reporters blocked from posting.
// Since migration 0027 three flags from different drivers HIDE a report (database trigger) until an editor
// removes or restores it here; before 0027 two flags deleted it. Blocking stops a user from filing or flagging.
'use strict';
import { html, qsa, fmtNum, rel, href, table, badge, mapsLink, upgradeCard } from '../util.js';
import * as api from '../api.js';
import { state } from '../app.js';

export default async function moderation(ctx) {
  const offset = Math.max(0, Number(ctx.query?.offset) || 0);
  let d;
  try { d = await api.moderation(offset); } catch (e) { if (!ctx.alive()) return; if (e.needsUpgrade) { ctx.el.innerHTML = upgradeCard(); return; } throw e; }
  if (!ctx.alive()) return;
  // Since the queue fix, d.pending holds everything waiting (oldest first) and d.flagged only live reports.
  // An older database sends one flagged list with hidden reports in it.
  const paged = Array.isArray(d.pending);
  const pending = paged ? d.pending : (d.flagged || []).filter(f => f.hidden_at);
  const live = paged ? (d.flagged || []) : (d.flagged || []).filter(f => !f.hidden_at);
  const ids = [...pending, ...live].map(f => f.reporter).concat((d.flaggers || []).map(f => f.user_id), (d.blocked || []).map(b => b.user_id));
  const label = await api.labels(ids); if (!ctx.alive()) return;
  const who = id => id ? html`<a href="${href('/users/' + id)}">${label(id)?.email || id.slice(0, 8)}</a>` : '—';
  const canWrite = state.role !== 'viewer';
  const blocked = new Set((d.blocked || []).map(b => b.user_id));
  const blockBtn = id => canWrite && id && !blocked.has(id) ? html`<button type="button" class="sm ghost" data-block="${id}">Block</button>` : '';
  const reportCell = f => f.removed ? html`${f.kind || 'Report'} <span class="muted small">${f.report_id.slice(0, 8)}</span><br><span class="small">${mapsLink(f.latitude, f.longitude)}</span>`
    : html`<a href="${href('/reports/' + f.report_id)}">${f.kind || 'Report'}</a><br><span class="small">${mapsLink(f.latitude, f.longitude)}</span>`;
  const status = f => f.removed ? html`${badge('Deleted before review', 'tone-done')}<br><span class="muted small">hidden ${rel(f.hidden_at)}</span>`
    : f.hidden_at ? html`${badge('Hidden', 'danger')}<br><span class="muted small">since ${rel(f.hidden_at)}</span>` : badge('Live', 'tone-seen');
  const decide = f => f.removed
    ? html`<button type="button" class="sm" data-resolve="remove" data-report="${f.report_id}" title="Close this record: the report is already gone">Close</button>`
    : html`<button type="button" class="sm danger" data-resolve="remove" data-report="${f.report_id}" title="The flags were right: delete the report">Remove</button> <button type="button" class="sm ghost" data-resolve="restore" data-report="${f.report_id}" title="The flags were wrong: show the report again and clear its flags">Restore</button> `;
  const waiting = Number(d.hidden_count) || pending.length;
  const more = paged && offset + pending.length < waiting;
  ctx.el.innerHTML = html`
    <section class="card"><div class="card-head"><h2>Waiting for a decision</h2><span class="muted small">${d.hides ? `${d.threshold || 3} flags hide a report until an editor decides` : 'two flags remove a report'} · ${fmtNum(waiting)} waiting, oldest first</span></div>
      ${table(['Report', 'Flags', 'Last flag', 'Reporter', 'Status', ''], pending.map(f => [reportCell(f), fmtNum(f.flags), f.last ? rel(f.last) : '—', who(f.reporter), status(f), html`${canWrite ? decide(f) : ''}${blockBtn(f.reporter)}`]),
        { emptyText: 'Nothing is waiting.' })}
      ${paged && (offset > 0 || more) ? html`<div class="paging">${offset > 0 ? html`<button type="button" class="sm ghost" data-page="${Math.max(0, offset - api.PAGE)}">Previous</button>` : ''}${more ? html`<button type="button" class="sm" data-page="${offset + pending.length}">Next</button>` : ''}<span class="muted small">${fmtNum(offset + 1)}–${fmtNum(offset + pending.length)} of ${fmtNum(waiting)}</span></div>` : ''}</section>
    <section class="card" style="margin-top:18px"><div class="card-head"><h2>Flagged, still live</h2><span class="muted small">${fmtNum(d.flags_30d)} flags in 30 days</span></div>
      ${table(['Report', 'Flags', 'Last flag', 'Reporter', 'Status', ''], live.map(f => [reportCell(f), fmtNum(f.flags), f.last ? rel(f.last) : '—', who(f.reporter), status(f), blockBtn(f.reporter)]),
        { emptyText: 'No live report has flags.' })}</section>
    <div class="grid two" style="margin-top:18px">
      <section class="card"><div class="card-head"><h2>Most flags given · 30 days</h2></div>
        ${table(['User', 'Flags', 'Last'], (d.flaggers || []).map(f => [who(f.user_id), fmtNum(f.flags), rel(f.last)]), { emptyText: 'Nobody has flagged anything.' })}</section>
      <section class="card"><div class="card-head"><h2>Blocked reporters</h2><span class="muted small">Cannot file traffic reports</span></div>
        ${table(['User', 'Reason', 'Since', ''], (d.blocked || []).map(b => [who(b.user_id), b.reason || '—', rel(b.created_at), canWrite ? html`<button type="button" class="sm ghost" data-unblock="${b.user_id}" data-who="${label(b.user_id)?.email || b.user_id.slice(0, 8)}">Unblock</button>` : '']), { emptyText: 'No one is blocked.' })}
        ${canWrite ? html`<form class="row" data-block-form style="margin-top:12px;align-items:flex-end"><label style="flex:1">Block a reporter<input name="id" placeholder="Email or user ID" required autocomplete="off"></label><button class="danger sm">Block</button></form>` : ''}</section>
    </div>`.s;
  const act = async (b, fn, msg) => { b.disabled = true; try { await fn(); if (!ctx.alive()) return; ctx.notice(msg); await moderation(ctx); } catch (e) { if (ctx.alive()) { ctx.fail(e); b.disabled = false; } } };
  qsa('[data-block]', ctx.el).forEach(b => b.onclick = () => { if (!canWrite) return; const reason = prompt(`Block ${label(b.dataset.block)?.email || b.dataset.block.slice(0, 8)} from filing traffic reports?\nReason (shown to admins only):`, 'Repeated false reports'); if (reason !== null) act(b, () => api.blockReporter(b.dataset.block, reason), 'Reporter blocked.'); });
  qsa('[data-page]', ctx.el).forEach(b => b.onclick = () => { location.hash = '/moderation?offset=' + Number(b.dataset.page); });
  qsa('[data-unblock]', ctx.el).forEach(b => b.onclick = () => canWrite && confirm(`Unblock ${b.dataset.who}? They can file traffic reports again.`) && act(b, () => api.unblockReporter(b.dataset.unblock), 'Reporter unblocked.'));
  qsa('[data-resolve]', ctx.el).forEach(b => b.onclick = () => {
    if (!canWrite) return;
    const remove = b.dataset.resolve === 'remove';
    if (!confirm(remove ? 'Delete this report for everyone (or close the record if it is already gone)? The reporter can be blocked separately.' : 'Show this report again and clear its flags?')) return;
    act(b, () => api.resolveFlaggedReport(b.dataset.report, b.dataset.resolve), remove ? 'Report removed.' : 'Report restored.');
  });
  const form = ctx.el.querySelector('[data-block-form]');
  if (form) form.onsubmit = async e => { e.preventDefault(); if (!canWrite) return;
    const btn = form.querySelector('button'), q = new FormData(form).get('id').trim();
    btn.disabled = true;
    try {
      let id = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(q) ? q.toLowerCase() : null;
      if (!id) { if (!q.includes('@')) throw new Error('Enter an email address or a full user ID.'); id = await api.userByEmail(q); if (!id) throw new Error(`No account with the email ${q}.`); }
      if (!ctx.alive()) return;
      if (blocked.has(id)) { ctx.notice('Already blocked.'); return; }
      const reason = prompt(`Block ${q}${q.toLowerCase() === id ? '' : ' (' + id.slice(0, 8) + '…)'} from filing traffic reports?\nReason (shown to admins only):`, 'Repeated false reports');
      if (reason === null || !ctx.alive()) return;
      await api.blockReporter(id, reason); if (!ctx.alive()) return; ctx.notice('Reporter blocked.'); await moderation(ctx);
    } catch (err) { if (ctx.alive()) ctx.fail(err); } finally { btn.disabled = false; } };
}
