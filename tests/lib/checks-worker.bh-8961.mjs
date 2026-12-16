// tests/lib/checks-worker.bh-8961.mjs — an HTTP server on 127.0.0.1 for
// tests/run-check.bh-8961-test.sh, so bin/run-check.sh is driven over real curl
// against the REAL jobs worker (worker/jobs/src/index.js) on node:sqlite with
// the composed jobs schema applied: the checks routes, the project lease
// routes and every other route the lane calls. HARNESS_SECRET is
// 'fixture-harness-secret'. Same shape as tests/lib/docker-pool-worker.bh-7300.mjs.
//
//   node checks-worker.bh-8961.mjs <log>
//
// Test hooks (never worker routes):
//   POST /__project {project}      a projects row
//   PUT  /__setting {key, value}   writes a settings row
//   GET  /__row?id=                the checks row, or null
//   GET  /__lease?box=             the project_leases row (lane run-check), or null
//   POST /__steal {box}            moves that lease to holder `thief`, fence + 1,
//                                  live for an hour (the lane's renew then answers lost)
//   POST /__expire {id}            sets that check's lease_until to 2000-01-01
//   POST /__claim {id, claimer, box}  marks that queued check running for
//                                  another claimer, lease live for an hour
//   GET  /__job?ticket=            the jobs rows of that ticket_id, oldest first
//   POST /__rule {scope, selector, kind, max}  a concurrency_rules row;
//                                  max null deletes it
//   PUT  /__answer {prefix, status, body}  every later request whose path starts
//                                  with prefix answers that status and body; {} clears
//
// Prints the port on stdout once it listens. Every request appends one line
// `<METHOD> <path> <status>` to <log>. Exits 3 when node:sqlite is missing, so
// the suite can SKIP visibly, and on its own after 600 s.
import { createServer } from 'node:http';
import { appendFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const [, , log] = process.argv;
const ROOT = fileURLToPath(new URL('../../', import.meta.url));
let DatabaseSync;
try { ({ DatabaseSync } = await import('node:sqlite')); } catch { process.exit(3); }
const worker = (await import(`${ROOT}worker/jobs/src/index.js`)).default;
const { d1 } = await import(`${ROOT}worker/jobs/test/lib/d1-sqlite.bh-1030.js`);
const { jobsSchemaSql } = await import(`${ROOT}worker/jobs/test/lib/jobs-schema.js`);
const db = new DatabaseSync(':memory:');
db.exec(jobsSchemaSql());
const env = { DB: d1(db), HARNESS_SECRET: 'fixture-harness-secret' };

let answer = null;

const handle = async (method, url, headers, body) => {
  const u = new URL(url, 'http://fixture.invalid');
  const path = u.pathname;
  const qp = (k) => u.searchParams.get(k);
  const b = () => JSON.parse(body || '{}');
  if (path === '/__project') {
    db.prepare(`INSERT OR IGNORE INTO projects (project, repo, cron_offset, created_at, updated_at)
                VALUES (?, ?, 0, '2026-11-02T00:00:00Z', '2026-11-02T00:00:00Z')`).run(b().project, `fixture/${b().project}`);
    return [200, '{"ok":true}'];
  }
  if (path === '/__setting') {
    const x = b();
    db.prepare("INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'fixture','fixture','2026-11-02T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value").run(x.key, String(x.value));
    return [200, '{"ok":true}'];
  }
  if (path === '/__row') {
    return [200, JSON.stringify(db.prepare('SELECT * FROM checks WHERE id=?').get(Number(qp('id'))) ?? null)];
  }
  if (path === '/__lease') {
    return [200, JSON.stringify(db.prepare("SELECT * FROM project_leases WHERE lane='run-check' AND project=?").get(qp('box')) ?? null)];
  }
  if (path === '/__steal') {
    const r = db.prepare(`UPDATE project_leases SET holder='thief', fence=fence+1,
      lease_until=strftime('%Y-%m-%dT%H:%M:%SZ','now','+3600 seconds') WHERE lane='run-check' AND project=?`).run(b().box);
    return [200, JSON.stringify({ changes: Number(r.changes) })];
  }
  if (path === '/__expire') {
    const r = db.prepare("UPDATE checks SET lease_until='2000-01-01T00:00:00Z' WHERE id=?").run(Number(b().id));
    return [200, JSON.stringify({ changes: Number(r.changes) })];
  }
  if (path === '/__claim') {
    const x = b();
    const r = db.prepare(`UPDATE checks SET status='running', claimed_by=?, box=?, started_at=strftime('%Y-%m-%dT%H:%M:%SZ','now'),
      lease_until=strftime('%Y-%m-%dT%H:%M:%SZ','now','+3600 seconds') WHERE id=? AND status='queued'`).run(x.claimer, x.box, Number(x.id));
    return [200, JSON.stringify({ changes: Number(r.changes) })];
  }
  if (path === '/__job') {
    return [200, JSON.stringify(db.prepare('SELECT * FROM jobs WHERE ticket_id=? ORDER BY created_at, id').all(qp('ticket')))];
  }
  if (path === '/__rule') {
    const x = b();
    if (x.max === null) db.prepare('DELETE FROM concurrency_rules WHERE scope=? AND selector=? AND kind=?').run(x.scope, x.selector, x.kind);
    else db.prepare(`INSERT INTO concurrency_rules (scope, selector, kind, max_concurrent, note, updated_at) VALUES (?,?,?,?,'fixture','2026-11-02T00:00:00Z')
                     ON CONFLICT(scope, selector, kind) DO UPDATE SET max_concurrent=excluded.max_concurrent`).run(x.scope, x.selector, x.kind, x.max);
    return [200, '{"ok":true}'];
  }
  if (path === '/__answer') {
    const x = b();
    answer = x.status === undefined ? null : x;
    return [200, '{"ok":true}'];
  }
  if (answer && path.startsWith(answer.prefix)) return [answer.status, answer.body || '{}'];
  const h = { 'content-type': 'application/json' };
  if (headers.authorization) h.authorization = headers.authorization;
  const req = new Request(`http://jobs.fixture.invalid${url}`, {
    method, headers: h, body: method === 'GET' || method === 'HEAD' ? undefined : body,
  });
  const res = await worker.fetch(req, env);
  return [res.status, await res.text()];
};

const server = createServer((req, res) => {
  const chunks = [];
  req.on('data', (c) => chunks.push(c));
  req.on('end', async () => {
    const body = Buffer.concat(chunks).toString('utf8');
    let code = 599; let out = '';
    try { [code, out] = await handle(req.method, req.url, req.headers, body); } catch (e) { out = String(e && e.message); }
    appendFileSync(log, `${req.method} ${req.url} ${code}\n`);
    res.writeHead(code, { 'content-type': 'application/json' });
    res.end(out);
  });
});
server.listen(0, '127.0.0.1', () => { console.log(server.address().port); });
setTimeout(() => process.exit(0), 600000).unref();
