// The usage heatmap card (js/usage-heatmap.js): grid placement, shading and escaping. Run with npm test.
const ok = (c, m) => { console.log((c ? 'PASS ' : 'FAIL ') + m); if (!c) process.exitCode = 1; };
import { heatGrid, level, hourLabel, usageHeatmapCard, usageHeatmapBody, DAYS } from '../js/usage-heatmap.js';

const g = heatGrid([{ dow: 1, hour: 22, installs: 4 }, { dow: 0, hour: 9, installs: 2 }, { dow: 6, hour: 0, installs: '1' }]);
ok(g.cells.length === 7 && g.cells.every(r => r.length === 24), '7 x 24 grid');
ok(DAYS[0] === 'Mon' && g.cells[0][22] === 4, 'dow 1 (Monday) is the first row');
ok(g.cells[6][9] === 2 && g.cells[5][0] === 1, 'dow 0 (Sunday) is the last row; Saturday before it');
ok(g.max === 4 && g.peak.day === 'Mon' && g.peak.hour === 22 && g.peak.n === 4, 'busiest cell and maximum');
const bad = heatGrid([{ dow: 7, hour: 1, installs: 3 }, { dow: 1, hour: 24, installs: 3 }, { dow: 1.5, hour: 1, installs: 3 }, { dow: 1, hour: 1, installs: 'x' }, { dow: 2, hour: 2, installs: -1 }, null]);
ok(bad.max === 0 && bad.peak === null, 'out-of-range, fractional, non-numeric and negative rows are skipped');
ok(heatGrid(null).max === 0 && heatGrid(undefined).cells.flat().every(n => n === 0), 'no rows: empty grid');
ok(level(0, 4) === 0 && level(4, 4) === 5 && level(1, 100) === 1 && level(50, 100) === 3 && level(3, 0) === 0, 'shade levels 0-5');
ok(hourLabel(0) === '12 AM' && hourLabel(12) === '12 PM' && hourLabel(15) === '3 PM', 'hour labels');

const body = usageHeatmapBody([{ dow: 1, hour: 22, installs: 4 }]).s;
ok((body.match(/<rect /g) || []).length === 168, 'one cell per weekday and hour');
ok(body.includes('Busiest: Mon 10 PM–11 PM, 4 installs'), 'busiest hour is named');
const frame = usageHeatmapCard({ days: 7, platform: '' }).s;
ok(frame.includes('Local time') && frame.includes('Eastern time') && body.includes('Eastern where unknown'), 'the card says local time, Eastern where unknown');
ok(body.includes('<details>') && body.includes('<td>Mon</td><td>10 PM–11 PM</td><td>4</td>'), 'a table view lists the non-empty cells');
ok(usageHeatmapBody([]).s.includes('No check-ins in this window yet') && !usageHeatmapBody([]).s.includes('<svg'), 'an empty window says so instead of drawing');
const card = usageHeatmapCard({ days: 90, platform: 'ios' }).s;
ok(/<option value="90" selected>/.test(card) && /<option value="ios" selected>/.test(card), 'the chosen window and app are selected');
ok(card.includes('data-heat-filter') && card.includes('data-heat-body') && !card.includes('<svg'), 'the frame holds the filters and an empty body; the chart goes in the body');
const evil = usageHeatmapCard({ days: '"><img src=x onerror=alert(1)>', platform: '<script>' }).s;
ok(!evil.includes('<img') && !evil.includes('<script>'), 'filter values never become markup');
