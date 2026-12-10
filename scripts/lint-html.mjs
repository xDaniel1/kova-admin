// Fails when Tower code could put untrusted text into HTML. No dependencies: node scripts/lint-html.mjs
//
// Rules (js/**/*.js, sw.js):
//  1. raw(...) takes only string literals, or a condition choosing between string literals:
//     raw('checked'), raw(on ? 'selected' : ''). Anything else must go through the html`` tag, which escapes.
//     A line may opt out with a "lint-allow-raw: <reason>" comment (the html tag itself, the icon table).
//  2. HTML sinks (.innerHTML =, .outerHTML =, innerHTML: in an object, insertAdjacentHTML(), document.write(),
//     .srcdoc =) get only: string literals, html`` templates, calls to helpers that return html`` markup
//     (SAFE_CALLS), or a Raw's .s; joined with + or chosen with ?: / || / ??.
//  3. No eval / new Function / setTimeout or setInterval with a string, and no javascript: URLs.
//  4. index.html has no inline <script> code and no on* event-handler attributes (the CSP forbids both).
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { join, relative, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const SAFE_CALLS = new Set(['table', 'empty', 'badge', 'upgradeCard', 'icon', 'eventList', 'versionsCard', 'platformUsersCard', 'usageHeatmapCard', 'usageHeatmapBody', 'heatmapUpgradeCard',
  'coverageView', 'barChart', 'mapsLink', 'extLink', 'actionIcon', 'tagChips', 'fmtNum', 'fmtBytes', 'html']);

// ---- A small JavaScript tokenizer: enough to find calls and expression boundaries ----------------------
function tokenize(src) {
  const toks = []; let i = 0, line = 1;
  const push = (type, value, start) => toks.push({ type, value, start, end: i, line });
  const regexOK = () => {
    for (let k = toks.length - 1; k >= 0; k--) {
      const t = toks[k];
      if (t.type === 'punct') return !/^[)\]}]$/.test(t.value);
      if (t.type === 'name') return /^(return|typeof|case|do|else|in|of|new|delete|void|throw|yield|await)$/.test(t.value);
      return false;
    }
    return true;
  };
  function readTemplate() { // at the opening backtick; returns { raw, exprs }
    const start = i; i++; const exprs = []; let text = '';
    while (i < src.length && src[i] !== '`') {
      if (src[i] === '\\') { text += src.slice(i, i + 2); i += 2; continue; }
      if (src[i] === '$' && src[i + 1] === '{') {
        i += 2; const exprStart = i; let depth = 1;
        while (i < src.length && depth) {
          const c = src[i];
          if (c === '`') { readTemplate(); continue; }
          if (c === '"' || c === "'") { readString(); continue; }
          if (c === '/' && src[i + 1] === '/') { while (i < src.length && src[i] !== '\n') i++; continue; }
          if (c === '/' && src[i + 1] === '*') { i = src.indexOf('*/', i + 2) + 2; continue; }
          if (c === '{') depth++;
          if (c === '}') depth--;
          if (c === '\n') line++;
          i++;
        }
        exprs.push(src.slice(exprStart, i - 1)); text += '\u0000'; continue;
      }
      if (src[i] === '\n') line++;
      text += src[i++];
    }
    i++; return { start, text, exprs };
  }
  function readString() { const q = src[i++]; while (i < src.length && src[i] !== q) { if (src[i] === '\\') i++; i++; } i++; }
  while (i < src.length) {
    const c = src[i], start = i;
    if (c === '\n') { line++; i++; continue; }
    if (/\s/.test(c)) { i++; continue; }
    if (c === '/' && src[i + 1] === '/') { const e = src.indexOf('\n', i); const end = e < 0 ? src.length : e; toks.push({ type: 'comment', value: src.slice(i, end), start: i, end, line }); i = end; continue; }
    if (c === '/' && src[i + 1] === '*') { const e = src.indexOf('*/', i + 2) + 2; line += (src.slice(i, e).match(/\n/g) || []).length; i = e; continue; }
    if (c === '"' || c === "'") { readString(); push('string', src.slice(start, i), start); continue; }
    if (c === '`') { const t = readTemplate(); toks.push({ type: 'template', value: src.slice(start, i), text: t.text, exprs: t.exprs, start, end: i, line }); continue; }
    if (c === '/' && regexOK()) {
      i++; let cls = false;
      while (i < src.length && (cls || src[i] !== '/')) { if (src[i] === '\\') i++; else if (src[i] === '[') cls = true; else if (src[i] === ']') cls = false; i++; }
      i++; while (/[a-z]/i.test(src[i] || '')) i++;
      push('regex', src.slice(start, i), start); continue;
    }
    if (/[A-Za-z_$]/.test(c)) { while (/[\w$]/.test(src[i] || '')) i++; push('name', src.slice(start, i), start); continue; }
    if (/[0-9]/.test(c)) { while (/[\w.]/.test(src[i] || '')) i++; push('number', src.slice(start, i), start); continue; }
    const three = src.slice(i, i + 3), two = src.slice(i, i + 2);
    if (['===', '!==', '...', '**=', '&&=', '||=', '??=', '>>>'].includes(three)) { i += 3; push('punct', three, start); continue; }
    if (['=>', '==', '!=', '<=', '>=', '&&', '||', '??', '?.', '+=', '-=', '++', '--', '*=', '/='].includes(two)) { i += 2; push('punct', two, start); continue; }
    i++; push('punct', c, start);
  }
  return toks;
}

// Splits a token list at top-level separators; brackets nest.
function splitTop(toks, isSep) {
  const parts = [[]]; let depth = 0;
  for (const t of toks) {
    if (t.type === 'punct' && '([{'.includes(t.value)) depth++;
    if (t.type === 'punct' && ')]}'.includes(t.value)) depth--;
    if (depth === 0 && isSep(t)) { parts.push([]); continue; }
    parts.at(-1).push(t);
  }
  return parts;
}
// Ternary at the top level: [cond, yes, no] or null.
function ternary(toks) {
  let depth = 0, q = -1, nest = 0;
  for (let k = 0; k < toks.length; k++) {
    const t = toks[k];
    if (t.type === 'punct' && '([{'.includes(t.value)) depth++;
    if (t.type === 'punct' && ')]}'.includes(t.value)) depth--;
    if (depth || t.type !== 'punct') continue;
    if (t.value === '?') { if (q < 0) q = k; else nest++; }
    if (t.value === ':' && q >= 0) { if (nest) nest--; else return [toks.slice(0, q), toks.slice(q + 1, k), toks.slice(k + 1)]; }
  }
  return null;
}
const strip = toks => { // drop surrounding parentheses
  while (toks.length >= 2 && toks[0].value === '(' && toks.at(-1).value === ')' && splitTop(toks.slice(1, -1), () => false).length === 1) {
    let depth = 0, wraps = true;
    for (let k = 0; k < toks.length - 1; k++) { if ('([{'.includes(toks[k].value)) depth++; if (')]}'.includes(toks[k].value)) depth--; if (depth === 0) { wraps = false; break; } }
    if (!wraps) break; toks = toks.slice(1, -1);
  }
  return toks;
};
const plainLiteral = t => t.type === 'string' || (t.type === 'template' && !t.exprs.length);

function literalOnly(toks) {
  toks = strip(toks);
  const tern = ternary(toks);
  if (tern) return literalOnly(tern[1]) && literalOnly(tern[2]);
  return toks.length === 1 && plainLiteral(toks[0]);
}

function safeSink(toks) {
  toks = strip(toks);
  if (!toks.length) return false;
  const tern = ternary(toks);
  if (tern) return safeSink(tern[1]) && safeSink(tern[2]);
  for (const sep of ['||', '??', '+']) {
    const parts = splitTop(toks, t => t.type === 'punct' && t.value === sep);
    if (parts.length > 1) return parts.every(safeSink);
  }
  if (toks.length === 1 && plainLiteral(toks[0])) return true;
  let body = toks;
  if (body.length >= 2 && body.at(-2).value === '.' && body.at(-1).value === 's') {
    body = body.slice(0, -2);
    if (body.length === 1 && body[0].type === 'name') return true; // a Raw held in a variable
    if (body.length === 3 && body[0].type === 'name' && body[1].value === '.' && body[2].type === 'name') return true;
  }
  if (body.length === 2 && body[0].type === 'name' && body[0].value === 'html' && body[1].type === 'template') return true;
  if (body.length >= 3 && body[0].type === 'name' && SAFE_CALLS.has(body[0].value) && body[1].value === '(' && body.at(-1).value === ')') {
    return splitTop(body.slice(1), () => false).length === 1; // one call, nothing chained after it
  }
  return false;
}

// Expression after `=` or `:` or inside a call, up to the end of the statement / argument.
function exprAfter(toks, k, stopAtComma) {
  const out = []; let depth = 0;
  for (; k < toks.length; k++) {
    const t = toks[k];
    if (t.type === 'comment') continue;
    if (t.type === 'punct' && '([{'.includes(t.value)) depth++;
    if (t.type === 'punct' && ')]}'.includes(t.value)) { if (depth === 0) break; depth--; }
    if (depth === 0 && t.type === 'punct' && (t.value === ';' || (stopAtComma && t.value === ','))) break;
    out.push(t);
  }
  return out;
}
function callArgs(toks, open) { // toks[open] is '('
  const inner = exprAfter(toks, open + 1, false);
  return splitTop(inner, t => t.type === 'punct' && t.value === ',');
}

const problems = [];
const report = (file, line, msg) => problems.push(`${file}:${line}: ${msg}`);

function lintJS(file, src) {
  const toks = tokenize(src);
  const allowed = new Set(toks.filter(t => t.type === 'comment' && /lint-allow-raw:\s*\S/.test(t.value)).map(t => t.line));
  const code = toks.filter(t => t.type !== 'comment');
  // Template expressions are code too: lint them as their own snippets.
  for (const t of code) if (t.type === 'template') for (const e of t.exprs) lintSnippet(file, t.line, e, allowed);
  checkTokens(file, code, allowed);
}
function lintSnippet(file, line, src, allowed) {
  const toks = tokenize(src).filter(t => t.type !== 'comment').map(t => ({ ...t, line: line + t.line - 1 }));
  for (const t of toks) if (t.type === 'template') for (const e of t.exprs) lintSnippet(file, t.line, e, allowed);
  checkTokens(file, toks, allowed);
}
function checkTokens(file, code, allowed) {
  for (let k = 0; k < code.length; k++) {
    const t = code[k], prev = code[k - 1], next = code[k + 1];
    // 1. raw(...)
    if (t.type === 'name' && t.value === 'raw' && next?.value === '(' && prev?.value !== '.' && !(prev?.type === 'name' && /^(const|let|var|function)$/.test(prev.value))) {
      const args = callArgs(code, k + 1);
      if (!(args.length === 1 && literalOnly(args[0])) && !allowed.has(t.line)) report(file, t.line, 'raw() with a non-literal argument; build the markup with html`` instead');
    }
    // 2. sinks
    const sinkAssign = t.type === 'name' && ['innerHTML', 'outerHTML', 'srcdoc'].includes(t.value) && (next?.value === '=' || next?.value === '+=' || (next?.value === ':' && t.value === 'innerHTML'));
    if (sinkAssign) {
      const value = exprAfter(code, k + 2, next.value === ':');
      if (!safeSink(value)) report(file, t.line, `${t.value} gets a value that is not html\`\`, a literal or a known markup helper`);
    }
    if (t.type === 'name' && t.value === 'insertAdjacentHTML' && next?.value === '(') {
      const args = callArgs(code, k + 1);
      if (args.length !== 2 || !safeSink(args[1])) report(file, t.line, 'insertAdjacentHTML gets a value that is not html``, a literal or a known markup helper');
    }
    if (t.type === 'name' && t.value === 'write' && prev?.value === '.' && code[k - 2]?.value === 'document') report(file, t.line, 'document.write');
    // 3. code from strings, javascript: URLs
    if (t.type === 'name' && t.value === 'eval' && next?.value === '(' && prev?.value !== '.') report(file, t.line, 'eval()');
    if (t.type === 'name' && t.value === 'Function' && prev?.value === 'new') report(file, t.line, 'new Function()');
    if (t.type === 'name' && (t.value === 'setTimeout' || t.value === 'setInterval') && next?.value === '(') {
      const first = callArgs(code, k + 1)[0] || [];
      if (first.length === 1 && (first[0].type === 'string' || first[0].type === 'template')) report(file, t.line, `${t.value} with a string`);
    }
    if ((t.type === 'string' || t.type === 'template') && /javascript:/i.test(t.value)) report(file, t.line, 'javascript: URL');
  }
}

function lintIndex(file, src) {
  const lineOf = idx => src.slice(0, idx).split('\n').length;
  for (const m of src.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)) {
    if (!/\bsrc\s*=/.test(m[1]) && m[2].trim()) report(file, lineOf(m.index), 'inline <script> (move it to a file; the CSP blocks inline scripts)');
  }
  for (const m of src.matchAll(/<[a-z][^>]*\s(on[a-z]+)\s*=/gi)) report(file, lineOf(m.index), `inline event handler ${m[1]}=`);
  for (const m of src.matchAll(/(?:href|src|action)\s*=\s*["']\s*javascript:/gi)) report(file, lineOf(m.index), 'javascript: URL');
}

const files = [];
(function walk(dir) {
  for (const name of readdirSync(dir)) {
    const p = join(dir, name);
    if (statSync(p).isDirectory()) { if (name !== 'vendor') walk(p); } else if (name.endsWith('.js')) files.push(p);
  }
})(join(root, 'js'));
files.push(join(root, 'sw.js'));
for (const f of files) lintJS(relative(root, f), readFileSync(f, 'utf8'));
lintIndex('index.html', readFileSync(join(root, 'index.html'), 'utf8'));

// Self-test, so a broken tokenizer cannot pass everything silently.
const probe = [];
const save = problems.length;
lintJS('<self-test>', "x.innerHTML = '<b>' + name; raw(user.name); raw(a ? 'x' : b); el.innerHTML = `<i>${v}</i>`; y.innerHTML = html`<i>${v}</i>`; raw(on ? 'checked' : '');");
probe.push(...problems.splice(save));
const expected = 4;
if (probe.length !== expected) { console.error(`lint-html self-test: expected ${expected} findings, got ${probe.length}:\n${probe.join('\n')}`); process.exit(2); }

if (problems.length) {
  console.error(problems.join('\n'));
  console.error(`\n${problems.length} problem(s). See the rules at the top of scripts/lint-html.mjs.`);
  process.exit(1);
}
console.log(`lint-html: ${files.length} scripts and index.html clean.`);
