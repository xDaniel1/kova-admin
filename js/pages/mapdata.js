// Map data: coverage and on/off switches for the data the apps read from our database
// (speed limits, transit, indoor venues and plans, incident feeds).
'use strict';
import { html, raw, qsa, fmtNum, fmtDate, rel, href, table, badge, upgradeCard, barChart, mapsLink } from '../util.js';
import * as api from '../api.js';

const tile = (v, l, sub, to) => html`<${raw(to ? 'a' : 'div')} class="tile" ${raw(to ? `href="${to}"` : '')}><strong>${v}</strong><span>${l}</span>${sub ? html`<em class="delta muted" style="color:var(--muted)">${sub}</em>` : ''}</${raw(to ? 'a' : 'div')}>`;
const regionSwitch = (dataset, r) => html`<button type="button" class="sm ${r.enabled ? 'ghost' : 'danger'}" data-region="${dataset}|${r.region}" data-enabled="${r.enabled ? '1' : ''}">${r.enabled ? 'Turn off' : 'Turn on'}</button>`;
const state = on => on ? badge('Serving', 'ok') : badge('Off · hidden from apps', 'danger');

// The nightly job publishes OpenStreetMap indoor plans to kovamaps.com/indoor from the waypoint-site repo.
async function indoorPlans() {
  const [files, commits] = await Promise.all([
    fetch('https://api.github.com/repos/xDaniel1/waypoint-site/contents/indoor').then(r => r.ok ? r.json() : null),
    fetch('https://api.github.com/repos/xDaniel1/waypoint-site/commits?path=indoor&per_page=1').then(r => r.ok ? r.json() : null),
  ]);
  return { cells: Array.isArray(files) ? files.filter(f => /^indoor_.*\.json$/.test(f.name)).length : null, last: commits?.[0]?.commit?.committer?.date || null };
}

export default async function mapData(ctx) {
  let d;
  try { d = await api.mapData(); } catch (e) { if (e.needsUpgrade) { ctx.el.innerHTML = upgradeCard(); return; } throw e; }
  if (!ctx.alive()) return;
  const sl = d.speed_limits || [], tr = d.transit || [], ven = d.venues || [], feeds = d.feeds || {};
  const sum = (a, k) => a.reduce((n, x) => n + (+x[k] || 0), 0);
  const venTotal = sum(ven, 'total'), venOn = sum(ven, 'enabled');
  ctx.el.innerHTML = html`
    <div class="tiles">
      ${tile(fmtNum(sum(sl, 'segments')), 'Speed-limit segments', sl.length ? sl.map(r => r.region).join(', ') : 'none yet')}
      ${tile(fmtNum(sum(tr, 'stops')), 'Transit stops', fmtNum(sum(tr, 'agencies')) + ' agencies · ' + fmtNum(sum(tr, 'lines')) + ' rail lines')}
      ${tile(`${venOn}/${venTotal}`, 'Indoor venues on', fmtNum(sum(ven, 'mapbox')) + ' with Mapbox plans', href('/venues'))}
      ${tile(html`<span data-cells>…</span>`, 'Indoor plan cells', html`<span data-cells-sub>nightly OpenStreetMap job</span>`)}
      ${tile(`${feeds.enabled ?? 0}/${feeds.total ?? 0}`, 'Incident feeds on', feeds.states || 'none', href('/feeds'))}
    </div>

    <section class="card" style="margin-top:18px"><div class="card-head"><h2>Speed limits</h2><span class="muted small">speed_limit_segments</span></div>
      ${table(['Region', 'Segments', 'Counties', 'Limits', 'Source', 'Updated', 'Status', ''], sl.map(r => [
        html`<strong>${r.region}</strong>`, fmtNum(r.segments), fmtNum(r.counties), html`${r.min_mph}–${r.max_mph} mph <span class="muted small">avg ${r.avg_mph}</span>`,
        html`<span class="mono small">${r.sources}</span>`, html`<span title="${fmtDate(r.updated_at)}">${rel(r.updated_at)}</span>`, state(r.enabled), regionSwitch('speed_limits', r)]),
        { emptyText: 'No speed limits imported yet.' })}
      ${(d.speed_limit_sources || []).length ? html`<h3 class="eyebrow" style="margin-top:16px">Sources</h3>${table(['Source', 'Region', 'Segments', 'Wins over OSM', 'Counties', 'Limits', 'Updated', 'Status', ''], d.speed_limit_sources.map(r => [
        html`<span class="mono">${r.source}</span>${/-streets|-centerline/.test(r.source) ? html` <span class="muted small">local streets</span>` : /^(fdot|nysdot)/.test(r.source) ? html` <span class="muted small">state roads</span>` : ''}`, r.region, fmtNum(r.segments), html`<span data-auth="${r.source}">…</span>`, fmtNum(r.counties), html`${r.min_mph}–${r.max_mph} mph`, rel(r.updated_at), state(r.enabled), regionSwitch('speed_limit_sources', { region: r.source, enabled: r.enabled })]))}` : ''}
      ${(d.speed_limits_by_mph || []).length ? html`<details class="collapse" style="margin-top:10px"><summary>Segments by posted limit</summary>${table(['Limit', 'Segments'], d.speed_limits_by_mph.map(x => [x.mph + ' mph', fmtNum(x.n)]))}</details>` : ''}
      <p class="muted small" style="margin:10px 0 0">The apps read these ahead of OpenStreetMap inside each region. Turning a region or a single source off (for example one city's street inventory) hides its rows from every app at once, enforced in the database, and the apps fall back to OpenStreetMap there. New regions and sources appear here automatically when imported. Authoritative segments (state DOT records) win over OpenStreetMap; advisory ones (city street inventories) fill in where OpenStreetMap has nothing. The flag is set by each import and shown read-only here. Imports run from the iOS repo's <code>supabase/imports/</code>.</p>
      <details class="collapse" style="margin-top:10px" data-counties-wrap><summary>Coverage by county (road miles)</summary><div data-counties><p class="loading">Loading…</p></div></details></section>

    <section class="card" style="margin-top:18px"><div class="card-head"><h2>Coverage from drives</h2><span class="muted small">Last 30 days · reported by the apps</span></div><div data-coverage><p class="loading">Loading…</p></div></section>

    <section class="card" style="margin-top:18px"><div class="card-head"><h2>Enforcement cameras</h2><span class="muted small">enforcement_cameras · cameras_in_box</span></div>
      <div data-cameras><p class="loading">Loading…</p></div>
      <p class="muted small" style="margin:10px 0 0">Official speed and red-light cameras from city and state open data, shown on the driving map by iOS. Turning a source off hides its cameras from every app at once (enforced inside <code>cameras_in_box</code>). New sources appear here automatically when imported.</p></section>

    <section class="card" style="margin-top:18px"><div class="card-head"><h2>Transit</h2><span class="muted small">transit_stops · transit_lines</span></div>
      ${table(['Region', 'Stops', 'Rail stops', 'Rail lines', 'Agencies', 'Updated', 'Status', ''], tr.map(r => [
        html`<strong>${r.region}</strong>`, fmtNum(r.stops), fmtNum(r.rail_stops), fmtNum(r.lines), fmtNum(r.agencies), rel(r.updated_at), state(r.enabled), regionSwitch('transit', r)]),
        { emptyText: 'No transit imported yet.' })}
      ${(d.transit_agencies || []).length ? html`<details class="collapse" style="margin-top:10px"><summary>${fmtNum(d.transit_agencies.length)} agencies</summary>${table(['Agency', 'Region', 'Stops', 'Modes', 'Updated'], d.transit_agencies.map(a => [html`${a.agency_name} <span class="muted small mono">${a.agency}</span>`, a.region, fmtNum(a.stops), a.modes, rel(a.updated_at)]))}</details>` : ''}
      <p class="muted small" style="margin:10px 0 0">New York transit ships inside the apps; these are the regions served from the database. Built from each agency's GTFS feed.</p></section>

    <section class="card" style="margin-top:18px"><div class="card-head"><h2>Tile data</h2><span class="muted small">tiles.kovamaps.com (Cloudflare R2) and tree_cover_tiles</span></div><div data-tiles><p class="loading">Loading…</p></div>
      <p class="muted small" style="margin:10px 0 0">The iPhone app reads lane arrows, trees and buildings from these files first and falls back to the database or Overpass. They are built and published by the iOS repo's import scripts (<code>lanes_tile.py</code>, <code>publish_tiles.py</code>); Tower can see them but not rebuild them.</p></section>

    <section class="card" style="margin-top:18px"><div class="card-head"><h2>Indoor maps</h2><a class="small" href="${href('/venues')}">Manage venues</a></div>
      ${table(['Kind', 'Venues', 'On', 'With Mapbox plans', 'Updated'], ven.map(v => [html`<strong>${v.kind}</strong>`, fmtNum(v.total), fmtNum(v.enabled), fmtNum(v.mapbox), rel(v.updated_at)]), { emptyText: 'No venues.' })}
      <p class="muted small" style="margin:10px 0 0">Airports draw Mapbox's floor plans; stations, malls and others draw OpenStreetMap plans that a nightly job publishes to kovamaps.com/indoor (<span data-cells-line>checking…</span>). A venue switched off disappears from the apps' venue list. The Indoor maps switch on App controls turns the whole feature off.</p>
      <h3 class="eyebrow" style="margin-top:16px">To do: airports without Mapbox floor plans</h3><div data-indoor-todo><p class="loading">Loading…</p></div></section>`.s;

  const bindRegionSwitches = root => qsa('[data-region]', root).forEach(b => b.onclick = async () => {
    const [dataset, region] = b.dataset.region.split('|'), on = !b.dataset.enabled;
    const what = { speed_limits: 'speed limits', speed_limit_sources: 'this speed-limit source', transit: 'transit', camera_sources: 'this camera source' }[dataset];
    if (!on && !confirm(`Turn off ${what} for ${region}? Every app stops showing this data for ${region} right away.`)) return;
    b.disabled = true;
    try { await api.setDataRegion(dataset, region, on); ctx.notice(`${region} ${what} turned ${on ? 'on' : 'off'}.`); if (ctx.alive()) await mapData(ctx); }
    catch (e) { ctx.fail(e); b.disabled = false; }
  });
  bindRegionSwitches(ctx.el);
  const details = ctx.el.querySelector('[data-counties-wrap]');
  details.ontoggle = () => { if (!details.open || details.dataset.loaded) return; details.dataset.loaded = '1';
    api.speedLimitCounties().then(res => { const host = details.querySelector('[data-counties]'); if (!host || !ctx.alive()) return; const rows = res.rows || [];
      host.innerHTML = html`<p class="muted small">Computed ${rel(res.computed_at)}; refreshed every six hours.</p>`.s + table(['Region', 'County', 'Road miles', 'Segments', 'Sources', 'Limits', '55 mph and up'], rows.map(r => [r.region, r.county, fmtNum(r.miles), fmtNum(r.segments), html`<span class="mono small">${r.sources}</span>`, html`${r.min_mph}–${r.max_mph} <span class="muted small">avg ${r.avg_mph}</span>`, fmtNum(r.highway_segments)])).s; })
      .catch(e => { const host = details.querySelector('[data-counties]'); if (host) host.innerHTML = html`<p class="muted small">${e.message}</p>`.s; }); };
  api.cameras().then(rows => { const host = ctx.el.querySelector('[data-cameras]'); if (!host || !ctx.alive()) return;
    const total = rows.reduce((n, r) => n + (+r.cameras || 0), 0);
    host.innerHTML = html`<p class="muted small" style="margin:0 0 8px">${fmtNum(total)} cameras from ${fmtNum(rows.length)} sources</p>${table(['Source', 'Cameras', 'Speed', 'Red light', 'Kinds', 'Updated', 'Status', ''], rows.map(r => [
      html`<span class="mono">${r.source}</span>`, fmtNum(r.cameras), fmtNum(r.speed), fmtNum(r.redlight), html`<span class="small">${r.kinds || '—'}</span>`, rel(r.updated_at), state(r.enabled), regionSwitch('camera_sources', { region: r.source, enabled: r.enabled })]), { emptyText: 'No cameras imported yet.' })}`.s;
    bindRegionSwitches(host);
  }).catch(e => { const host = ctx.el.querySelector('[data-cameras]'); if (host) host.innerHTML = e.needsUpgrade ? '<p class="muted small">Needs migration 0026.</p>' : html`<p class="muted small">${e.message}</p>`.s; });
  api.coverage(30).then(c => { const host = ctx.el.querySelector('[data-coverage]'); if (!host || !ctx.alive()) return; host.innerHTML = coverageView(c).s; })
    .catch(e => { const host = ctx.el.querySelector('[data-coverage]'); if (host) host.innerHTML = e.needsUpgrade ? '<p class="muted small">Needs migration 0013.</p>' : html`<p class="muted small">${e.message}</p>`.s; });
  (async () => { const host = ctx.el.querySelector('[data-tiles]'); if (!host) return;
    let td = null, tdErr = null; try { td = await api.tileData(); } catch (e) { tdErr = e; }
    let ts = null, tsErr = null; try { ts = await api.tileStatus(td?.trees?.sample); } catch (e) { tsErr = e; }
    if (!ctx.alive()) return;
    const L = ts?.lanes, fresh = L?.fresh_until ? Date.parse(L.fresh_until) : NaN, stale = Number.isFinite(fresh) && fresh < Date.now();
    const probe = p => !p ? '—' : p.status === 200 ? html`${badge('Served', 'ok')} <span class="muted small">${p.last_modified ? 'updated ' + rel(p.last_modified) : ''}</span>` : p.status === 404 ? badge('No file for the sample tile', 'tone-seen') : badge(`Error ${p.status}`, 'danger');
    const T = td?.trees, IR = td?.indoor_reports;
    const tdNote = !tdErr ? '—' : tdErr.needsUpgrade ? 'needs migration 0026' : 'unavailable: ' + (tdErr.message || tdErr);
    host.innerHTML = html`<div class="tiles">
        ${tile(L?.tile_count != null ? fmtNum(L.tile_count) : '—', 'Lane tiles', L?.generation ? html`${stale ? html`<span style="color:var(--danger)">stale since ${rel(L.fresh_until)}</span>` : 'fresh until ' + fmtDate(L.fresh_until)}` : (tsErr ? 'status unavailable' : 'no manifest'))}
        ${tile(T ? fmtNum(T.tiles) : '—', 'Tree tiles (database)', T ? html`${fmtNum(T.with_single_trees)} with single trees · updated ${rel(T.updated_at)}` : tdNote)}
        ${tile(IR ? fmtNum(IR.new) : '—', 'New indoor reports', IR ? html`${fmtNum(IR.total)} total · ${fmtNum(IR.last_30d)} in 30 days` : tdNote, href('/feedback', { q: '[indoor]', kind: 'map_data', status: 'new' }))}
      </div>
      <dl class="kv" style="margin-top:12px">
        <dt>Lane generation</dt><dd class="mono small">${L?.generation || '—'}${L?.built ? html` <span class="muted">built ${fmtDate(L.built)}</span>` : ''}</dd>
        <dt>Lane coverage</dt><dd>${L?.covered != null ? html`${fmtNum(L.covered)} tiles covered, ${fmtNum(L.populated)} with lane data` : '—'}</dd>
        <dt>Tree files</dt><dd>${probe(ts?.sample?.trees)}</dd>
        <dt>Building files</dt><dd>${probe(ts?.sample?.buildings)}</dd>
      </dl>
      ${tsErr ? html`<p class="muted small">Tile status needs the <code>tower-tiles</code> Edge Function: ${tsErr.message || tsErr}</p>` : ''}
      ${stale ? html`<p class="alert alert-warn" style="margin:10px 0 0">The lane tiles are past their fresh-until date. Rebuild with <code>lanes_tile.py</code> in the iOS repo.</p>` : ''}`.s;
  })();
  api.venues().then(vs => { const host = ctx.el.querySelector('[data-indoor-todo]'); if (!host || !ctx.alive()) return;
    const todo = vs.filter(v => v.kind === 'airport' && !(v.sources || []).includes('mapbox'));
    host.innerHTML = todo.length ? html`<ul class="todo">${todo.map(v => html`<li><a href="${href('/venues/' + encodeURIComponent(v.short_name))}"><strong>${v.short_name}</strong> ${v.name}</a> <span class="muted small">${(v.sources || []).join(', ') || 'no plan source'}${v.enabled ? '' : ' · off'}</span></li>`)}</ul>
      <p class="muted small" style="margin:6px 0 0">These show OpenStreetMap plans (or none) instead of Mapbox's. When Mapbox maps one inside, add <code>mapbox</code> to its sources on the venue page and it leaves this list.</p>`.s : '<p class="muted small">Every airport has a Mapbox floor plan.</p>'; }).catch(() => {});
  api.speedAuthority().then(a => { if (!ctx.alive()) return; qsa('[data-auth]', ctx.el).forEach(el => { const x = a[el.dataset.auth] || {}; const t = (+x.authoritative || 0) + (+x.advisory || 0);
    el.innerHTML = !t ? '—' : +x.authoritative === t ? 'All (authoritative)' : !+x.authoritative ? '<span class="muted">No (advisory)</span>' : fmtNum(x.authoritative) + ' of ' + fmtNum(t); }); }).catch(() => {});
  indoorPlans().then(p => {
    if (!ctx.alive()) return;
    const cells = ctx.el.querySelector('[data-cells]'), sub = ctx.el.querySelector('[data-cells-sub]'), line = ctx.el.querySelector('[data-cells-line]');
    if (cells) cells.textContent = p.cells == null ? '—' : fmtNum(p.cells);
    const when = p.last ? 'refreshed ' + rel(p.last) : 'refresh time unavailable';
    if (sub) sub.textContent = when;
    if (line) line.textContent = (p.cells == null ? 'cell count unavailable' : fmtNum(p.cells) + ' cells') + ', ' + when;
  }).catch(() => {});
}

const pct = (n, of) => of > 0 ? Math.round(n / of * 100) + '%' : '—';
// Where the speed limit shown on a drive came from, as a stacked bar: our database, OpenStreetMap, none.
const sourceBar = r => { const t = +r.miles || 0; if (!t) return '—'; const w = k => (100 * (+r[k] || 0) / t).toFixed(1);
  return html`<div class="srcbar" title="Database ${pct(r.limit_db, t)} · OpenStreetMap ${pct(r.limit_osm, t)} · none ${pct(r.limit_none, t)}"><span class="db" style="width:${w('limit_db')}%"></span><span class="osm" style="width:${w('limit_osm')}%"></span><span class="none" style="width:${w('limit_none')}%"></span></div>`; };

function coverageView(c) {
  const t = c.totals || {};
  if (!+t.miles) return html`<p class="muted">No drives reported yet. The apps start sending this once they adopt <code>report_coverage</code> (see the contract doc); iOS is first. It records, per ~11 km cell, miles driven, where the speed limit came from, rural miles and stretches with sparse map detail. No accounts or exact positions.</p>`;
  return html`<div class="tiles">
      <div class="tile"><strong>${fmtNum(Math.round(t.miles))}</strong><span>Miles reported</span><em class="delta muted" style="color:var(--muted)">${fmtNum(t.installs)} installs · ${fmtNum(t.cells)} cells</em></div>
      <div class="tile"><strong>${pct(+t.limit_db + +t.limit_osm, t.miles)}</strong><span>With a speed limit</span><em class="delta muted" style="color:var(--muted)">${pct(t.limit_db, t.miles)} from our database</em></div>
      <div class="tile"><strong>${pct(t.limit_none, t.miles)}</strong><span>No speed limit</span><em class="delta muted" style="color:var(--muted)">${fmtNum(Math.round(t.limit_none))} miles</em></div>
      <div class="tile"><strong>${pct(t.rural, t.miles)}</strong><span>Rural</span><em class="delta muted" style="color:var(--muted)">${pct(t.sparse, t.miles)} sparse map detail</em></div>
    </div>
    <div class="legend small muted" style="margin:14px 0 6px"><span class="key db"></span> Our database <span class="key osm"></span> OpenStreetMap <span class="key none"></span> None</div>
    ${table(['Region', 'Miles', 'Speed limit source', 'No limit', 'Rural', 'Sparse detail', 'Installs'], (c.regions || []).map(r => [html`<strong>${r.region}</strong>`, fmtNum(Math.round(r.miles)), sourceBar(r), pct(r.limit_none, r.miles), pct(r.rural, r.miles), pct(r.sparse, r.miles), fmtNum(r.installs)]))}
    ${(c.gaps || []).length ? html`<h3 class="eyebrow" style="margin-top:16px">Biggest gaps</h3>${table(['Cell', 'Region', 'Miles', 'No limit', 'Rural', 'Sparse detail', 'Installs'], c.gaps.map(g => [mapsLink(g.lat, g.lon), g.region || '—', fmtNum(Math.round(g.miles)), fmtNum(Math.round(g.limit_none)), pct(g.rural, g.miles), fmtNum(Math.round(g.sparse)), fmtNum(g.installs)]))}` : ''}
    <div style="margin-top:14px">${barChart('Miles reported per day', c.daily)}</div>`;
}
