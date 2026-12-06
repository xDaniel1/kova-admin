// Moderation: community traffic reports others flagged, who flags the most, and reporters blocked from posting.
// Since migration 0027 three flags from different drivers HIDE a report (database trigger) until an editor
// removes or restores it here; before 0027 two flags deleted it. Blocking stops a user from filing or flagging.
'use strict';
import { html, raw, qsa, fmtNum, fmtDate, rel, href, table, badge, mapsLink, upgradeCard, empty } from '../util.js';
import * as api from '../api.js';

export default async function moderation(ctx) {
  let d;
  try { d = await api.moderation(); } catch (e) { if (e.needsUpgrade) { ctx.el.innerHTML = upgradeCard(); return; } throw e; }
  if (!ctx.alive()) return;
  const ids = [...(d.flagged || []).map(f => f.reporter), ...(d.flaggers || []).map(f => f.user_id), ...(d.blocked || []).map(b => b.user_id)];
  const label = await api.labels(ids); if (!ctx.alive()) return;
  const who = id => id ? html`<a href="${href('/users/' + id)}">${label(id)?.email || id.slice(0, 8)}</a>` : '—';
  const blocked = new Set((d.blocked || []).map(b => b.user_id));
  const blockBtn = id => id && !blocked.has(id) ? html`<button type="button" class="sm ghost" data-block="${id}">Block</button>` : '';
  ctx.el.innerHTML = html`
    <section class="card"><div class="card-head"><h2>Flagged reports</h2><span class="muted small">${fmtNum(d.flags_30d)} flags in 30 days · ${d.hides ? `${d.threshold || 3} flags hide a report until an editor decides` : 'two flags remove a report'}${d.hidden_count ? ` · ${fmtNum(d.hidden_count)} waiting` : ''}</span></div>
      ${table(['Report', 'Flags', 'Last flag', 'Reporter', 'Status', ''], (d.flagged || []).map(f => [
        f.removed ? html`<span class="muted">${f.report_id.slice(0, 8)}</span>` : html`<a href="${href('/reports/' + f.report_id)}">${f.kind || 'Report'}</a><br><span class="small">${mapsLink(f.latitude, f.longitude)}</span>`,
        fmtNum(f.flags), rel(f.last), who(f.reporter),
        f.removed ? badge('Removed', 'tone-done') : f.hidden_at ? html`${badge('Hidden', 'danger')}<br><span class="muted small">since ${rel(f.hidden_at)}</span>` : badge('Live', 'tone-seen'),
        html`${!f.removed && f.hidden_at ? html`<button type="button" class="sm danger" data-resolve="remove" data-report="${f.report_id}" title="The flags were right: delete the report">Remove</button> <button type="button" class="sm ghost" data-resolve="restore" data-report="${f.report_id}" title="The flags were wrong: show the report again and clear its flags">Restore</button> ` : ''}${blockBtn(f.reporter)}`]),
        { emptyText: 'No reports have been flagged.' })}</section>
    <div class="grid two" style="margin-top:18px">
      <section class="card"><div class="card-head"><h2>Most flags given · 30 days</h2></div>
        ${table(['User', 'Flags', 'Last'], (d.flaggers || []).map(f => [who(f.user_id), fmtNum(f.flags), rel(f.last)]), { emptyText: 'Nobody has flagged anything.' })}</section>
      <section class="card"><div class="card-head"><h2>Blocked reporters</h2><span class="muted small">Cannot file traffic reports</span></div>
        ${table(['User', 'Reason', 'Since', ''], (d.blocked || []).map(b => [who(b.user_id), b.reason || '—', rel(b.created_at), html`<button type="button" class="sm ghost" data-unblock="${b.user_id}">Unblock</button>`]), { emptyText: 'No one is blocked.' })}
        <form class="row" data-block-form style="margin-top:12px"><input name="id" placeholder="User ID to block" required pattern="[0-9a-fA-F-]{36}" style="flex:1"><button class="danger sm">Block</button></form></section>
    </div>`.s;
  const act = async (b, fn, msg) => { b.disabled = true; try { await fn(); ctx.notice(msg); if (ctx.alive()) await moderation(ctx); } catch (e) { ctx.fail(e); b.disabled = false; } };
  qsa('[data-block]', ctx.el).forEach(b => b.onclick = () => { const reason = prompt('Reason (shown to admins only):', 'Repeated false reports'); if (reason !== null) act(b, () => api.blockReporter(b.dataset.block, reason), 'Reporter blocked.'); });
  qsa('[data-unblock]', ctx.el).forEach(b => b.onclick = () => act(b, () => api.unblockReporter(b.dataset.unblock), 'Reporter unblocked.'));
  qsa('[data-resolve]', ctx.el).forEach(b => b.onclick = () => {
    const remove = b.dataset.resolve === 'remove';
    if (!confirm(remove ? 'Delete this report for everyone? The reporter can be blocked separately.' : 'Show this report again and clear its flags?')) return;
    act(b, () => api.resolveFlaggedReport(b.dataset.report, b.dataset.resolve), remove ? 'Report removed.' : 'Report restored.');
  });
  const form = ctx.el.querySelector('[data-block-form]');
  form.onsubmit = e => { e.preventDefault(); const id = new FormData(form).get('id').trim(), reason = prompt('Reason:', ''); if (reason !== null) act(form.querySelector('button'), () => api.blockReporter(id, reason), 'Reporter blocked.'); };
}
