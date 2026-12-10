// "When people use the apps" card on Users: distinct installs that checked in during each weekday and hour,
// in each phone's local time where the app sent its UTC offset (Phase 2 check-ins) and Eastern time otherwise,
// from admin_usage_heatmap (migration 0028). The apps check in at launch and each time they come to the
// foreground, at most once an hour.
'use strict';
import { html, fmtNum, table } from './util.js';

// Rows Monday first. The database's dow is 0 = Sunday ... 6 = Saturday.
export const DAYS = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const ROW_OF_DOW = [6, 0, 1, 2, 3, 4, 5];
export const WINDOWS = [[7, 'Last 7 days'], [28, 'Last 4 weeks'], [90, 'Last 90 days']];
export const PLATFORM_FILTERS = [['', 'All apps'], ['ios', 'iOS'], ['android', 'Android'], ['web', 'Web']];
export const hourLabel = h => `${h % 12 || 12} ${h < 12 ? 'AM' : 'PM'}`;
const span = h => `${hourLabel(h)}–${hourLabel((h + 1) % 24)}`;

/** A 7 x 24 grid (Monday first) of install counts, its largest value and the busiest cell. Bad rows are skipped. */
export function heatGrid(rows) {
  const cells = DAYS.map(() => Array(24).fill(0));
  for (const r of Array.isArray(rows) ? rows : []) {
    const d = Number(r?.dow), h = Number(r?.hour), n = Number(r?.installs);
    if (!Number.isInteger(d) || d < 0 || d > 6 || !Number.isInteger(h) || h < 0 || h > 23 || !(n > 0)) continue;
    cells[ROW_OF_DOW[d]][h] = n;
  }
  let max = 0, peak = null;
  cells.forEach((row, i) => row.forEach((n, h) => { if (n > max) { max = n; peak = { day: DAYS[i], hour: h, n }; } }));
  return { cells, max, peak };
}

/** Shade 0 (none) to 5 (the busiest hour): one hue, light to dark (dark to light in the dark theme). */
export const level = (n, max) => (n > 0 && max > 0 ? Math.min(5, Math.max(1, Math.ceil(n / max * 5))) : 0);

/** The card's frame: title, the window and app filters, and an empty body that usageHeatmapBody fills. The filters
 *  live outside the body, so redrawing the chart never replaces the select a keyboard user is on. */
export function usageHeatmapCard({ days = 28, platform = '' } = {}) {
  const select = (name, options, value) => html`<select name="${name}">${options.map(([v, l]) => html`<option value="${v}" ${String(v) === String(value) ? html`selected` : ''}>${l}</option>`)}</select>`;
  return html`<section class="card heat"><div class="card-head"><h2>When people use the apps</h2><span class="muted small" title="Older check-ins without a UTC offset are shown in Eastern time">Local time</span></div>
    <form class="toolbar" data-heat-filter>
      <label class="narrow">Window${select('days', WINDOWS, days)}</label>
      <label class="narrow">App${select('platform', PLATFORM_FILTERS, platform)}</label>
    </form>
    <div data-heat-body aria-live="polite" aria-busy="true"><p class="loading">Loading…</p></div>
    <p class="muted small" style="margin:10px 0 0">Distinct installs (a phone or a browser) that checked in during each hour. The apps check in when they open and whenever they come back on screen, at most once an hour, so an app left open counts in the hour it was last opened. Hours are each device's local time (in half-hour zones such as India, the hour the check-in's UTC hour starts in); check-ins without an offset (older app versions) are in Eastern time. Local and test builds are left out; hours are kept 90 days.</p></section>`;
}

/** The chart for one answer of admin_usage_heatmap. */
export function usageHeatmapBody(rows) {
  const { cells, max, peak } = heatGrid(rows);
  if (!max) return html`<p class="muted" style="margin:8px 0 0">No check-ins in this window yet. Hours are recorded from when migration 0028 was applied.</p>`;
  const cw = 22, ch = 18, gap = 2, left = 36, top = 16, w = left + 24 * (cw + gap), h = top + 7 * (ch + gap);
  const rects = cells.flatMap((row, i) => row.map((n, hr) => html`<rect class="heat-${level(n, max)}" x="${left + hr * (cw + gap)}" y="${top + i * (ch + gap)}" width="${cw}" height="${ch}" rx="3"><title>${DAYS[i]} ${span(hr)}: ${fmtNum(n)} ${n === 1 ? 'install' : 'installs'}</title></rect>`));
  const dayLabels = DAYS.map((d, i) => html`<text class="axis" x="${left - 6}" y="${top + i * (ch + gap) + ch - 5}" text-anchor="end">${d}</text>`);
  const hourLabels = [0, 3, 6, 9, 12, 15, 18, 21].map(hr => html`<text class="axis" x="${left + hr * (cw + gap)}" y="11">${hourLabel(hr)}</text>`);
  const listed = cells.flatMap((row, i) => row.map((n, hr) => [DAYS[i], span(hr), n])).filter(r => r[2] > 0).map(r => [r[0], r[1], fmtNum(r[2])]);
  return html`<p class="muted small" style="margin:4px 0 8px">Busiest: ${peak.day} ${span(peak.hour)}, ${fmtNum(peak.n)} ${peak.n === 1 ? 'install' : 'installs'}</p>
    <svg viewBox="0 0 ${w} ${h}" role="img" aria-label="Installs active by weekday and hour, local time (Eastern where unknown). Busiest ${peak.day} ${span(peak.hour)}, ${peak.n}.">${hourLabels}${dayLabels}${rects}</svg>
    <div class="heat-legend muted small" aria-hidden="true">Fewer ${[1, 2, 3, 4, 5].map(l => html`<span class="heat-swatch heat-${l}"></span>`)} More · darkest = ${fmtNum(max)}</div>
    <details><summary>Show as table</summary>${table(['Day', 'Hour', 'Installs'], listed)}</details>`;
}

export const heatmapUpgradeCard = () => html`<section class="card"><div class="card-head"><h2>When people use the apps</h2></div><p class="muted">This chart needs <code>supabase/migrations/0028_usage_hours.sql</code> (after 0027) in the database.</p></section>`;
