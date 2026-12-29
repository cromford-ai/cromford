// builderCalls() — every jobs-worker call a builder's scripts can reach, for
// the BH-11951 coverage test. A function-level walk from the four scripts a
// builder machine starts. A node is (file, function), or a file's top level.
// Edges: a `source` line, a bin/*.sh a root or an rb lib runs (or puts in a
// variable to run), and a word that names a function in the same file or in a
// bin/lib file. File level is no use: it reaches 800+ files.
import { readFileSync, readdirSync, existsSync, statSync } from 'node:fs';
import { join, dirname, normalize } from 'node:path';
import { fileURLToPath } from 'node:url';
import { matchRoute, matcherSignature } from '../../src/lib/router.js';

const REPO = fileURLToPath(new URL('../../../../', import.meta.url));
const ROOTS = ['bin/run-build.sh', 'bin/agent-call.sh', 'fly/builder-runner.sh', 'fly/entrypoint.sh'];
const METHODS = ['GET', 'POST', 'PUT', 'PATCH', 'DELETE'];
const FN = /^(\s*)(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(\)\s*[{(]/;
const comment = (l) => /^\s*#/.test(l);

export function builderCalls(ROUTES) {
  const files = new Map();
  function parse(rel) {
    if (files.has(rel)) return files.get(rel);
    const p = join(REPO, rel);
    if (!existsSync(p) || !statSync(p).isFile()) { files.set(rel, null); return null; }
    const lines = readFileSync(p, 'utf8').split('\n');
    const fns = new Map(), top = [];
    for (let i = 0; i < lines.length; i++) {
      const m = lines[i].match(FN);
      if (!m) { if (!comment(lines[i])) top.push(lines[i]); continue; }
      const body = [lines[i].slice(m[0].length)];
      if (!/[})]\s*(?:#.*)?$/.test(lines[i]) || /[{(]\s*(#.*)?$/.test(lines[i])) {
        const end = new RegExp(`^${m[1]}[})]`);
        while (++i < lines.length && !end.test(lines[i])) if (!comment(lines[i])) body.push(lines[i]);
      }
      fns.set(m[2], (fns.get(m[2]) || []).concat(body));
    }
    const f = { fns, top };
    files.set(rel, f);
    return f;
  }
  const ls = (d) => readdirSync(join(REPO, d), { withFileTypes: true })
    .flatMap((e) => (e.isDirectory() ? ls(`${d}/${e.name}`) : e.name.endsWith('.sh') ? [`${d}/${e.name}`] : []));
  const libFn = new Map();
  for (const f of ls('bin/lib')) for (const n of parse(f).fns.keys()) libFn.set(n, (libFn.get(n) || []).concat(f));

  const seen = new Set(), queue = [];
  const add = (f, n) => { const k = `${f}\0${n}`; if (!seen.has(k) && parse(f)) { seen.add(k); queue.push([f, n]); } };
  ROOTS.forEach((r) => add(r, ''));
  const calls = new Map(), unresolved = new Map();
  const note = (map, k, by) => map.set(k, (map.get(k) || new Set()).add(by));
  const resolve = (method, raw) => {
    for (const c of [raw.replace(/\x01/g, 'x'), raw.replace(/([^/])\x01$/, '$1').replace(/\x01/g, 'x'), raw.replace(/\x01/g, '1')]) {
      const h = matchRoute(ROUTES, method, c);
      if (h) return `${method} ${matcherSignature(h.entry[1])}`;
    }
    return null;
  };
  while (queue.length) {
    const [f, n] = queue.shift();
    const p = parse(f), by = `${f}:${n || '(top)'}`;
    const runs = ROOTS.includes(f) || f.startsWith('bin/lib/rb/');
    for (const line of n === '' ? p.top : p.fns.get(n)) {
      if (comment(line)) continue;
      for (const m of line.matchAll(/(?:^|[;{(&|]|then|else|do)\s*(?:\.|source)\s+"?([^\s";]+\.sh)/g)) {
        const t = m[1].replace(/^.*[})]\//, '').replace(/^\$[A-Za-z_0-9]+\//, '');
        const hit = [t, `bin/${t}`, `bin/lib/${t}`, `${dirname(f)}/${t}`].map(normalize).find(parse);
        if (hit) add(hit, '');
      }
      if (runs) {
        for (const m of line.matchAll(/(?:^|[;{(&|!]|\bthen|\belse|\bdo|\bif|\bbash|\btimeout\s+\S+|\bsetsid|\bnohup|\bexec|\benv|=\S*)\s*"?(?:\$\{?[A-Za-z_][^\s"]*\}?\/)?(?:\/root\/harness\/)?bin\/([A-Za-z0-9._-]+\.sh)\b/g)) add(`bin/${m[1]}`, '');
      }
      for (const w of line.match(/[A-Za-z_][A-Za-z0-9_]*/g) || []) {
        if (p.fns.has(w)) add(f, w);
        else for (const l of libFn.get(w) || []) add(l, w);
      }
      // lr_post and lr_get take the path after /api/lead-reviews.
      const lr = line.match(/\blr_(post|get)\s+"?(\/[^\s"']*)/);
      const text = lr ? `_jobs_req ${lr[1].toUpperCase()} /api/lead-reviews${lr[2]}` : line;
      if (!text.includes('/api/') || !/_req|req |JOBS_URL|_curl|api /.test(text)) continue;
      for (const m of text.matchAll(/\/api\/(?:\$\{[^}]*\}|\$\([^)]*\)|[^\s"'`])*/g)) {
        const raw = m[0].replace(/\$\{[^}]*\}|\$[A-Za-z0-9_]+|\$\([^)]*\)?/g, '\x01').replace(/[?].*$/, '').replace(/[)\\;,]+$/, '');
        const method = (text.slice(0, m.index).match(/\b(GET|POST|PUT|PATCH|DELETE)\b(?!.*\b(GET|POST|PUT|PATCH|DELETE)\b)/) || [])[1];
        // No method on the line: every method the route has must be decided.
        for (const M of method ? [method] : METHODS) {
          const k = resolve(M, raw);
          if (k) note(calls, k, by);
          else if (method) note(unresolved, `${M} ${raw.replace(/\x01/g, '*')}`, by);
        }
      }
    }
  }
  return { calls, unresolved, nodes: seen.size };
}
