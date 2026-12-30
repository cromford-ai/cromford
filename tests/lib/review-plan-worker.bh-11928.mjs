// tests/lib/review-plan-worker.bh-11928.mjs — an HTTP server on 127.0.0.1 for the
// BH-11928 shell suites: the REAL jobs worker (worker/jobs/src/index.js) on
// node:sqlite with the schema composed from worker/jobs/schema.d/, so the client
// in bin/lib/review-specialists.sh reads the seeded rules and writes real rows.
// Modelled on tests/lib/envelope-worker.bh-7965.mjs.
//
//   node review-plan-worker.bh-11928.mjs <log>
//
// HARNESS_SECRET is 'test-secret-fixture'. Test hooks (never worker routes):
//   POST /__sql   the body is SQL, run with exec
//   POST /__get   the body is one SELECT; answers its rows as JSON
// Prints the port on stdout once it listens. Each worker request appends
// `<METHOD> <path> <status>` to <log>. Exits 3 when node:sqlite is missing, and
// when the process that started it is gone.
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
const env = { DB: d1(db), HARNESS_SECRET: 'test-secret-fixture' };

const handle = async (method, path, headers, body) => {
  if (path === '/__sql') { db.exec(body); return [200, '{"ok":true}']; }
  if (path === '/__get') return [200, JSON.stringify(db.prepare(body).all())];
  const h = { 'content-type': 'application/json' };
  if (headers.authorization) h.authorization = headers.authorization;
  const res = await worker.fetch(new Request(`http://jobs.fixture.invalid${path}`, {
    method, headers: h, body: method === 'GET' ? undefined : body,
  }), env);
  appendFileSync(log, `${method} ${path} ${res.status}\n`);
  return [res.status, await res.text()];
};

const server = createServer((req, res) => {
  const chunks = [];
  req.on('data', (c) => chunks.push(c));
  req.on('end', async () => {
    let code = 599; let out = '';
    try { [code, out] = await handle(req.method, req.url, req.headers, Buffer.concat(chunks).toString('utf8')); } catch (e) { out = JSON.stringify({ error: String(e && e.message) }); }
    res.writeHead(code, { 'content-type': 'application/json' });
    res.end(out);
  });
});
server.listen(0, '127.0.0.1', () => { process.stdout.write(`${server.address().port}\n`); });
const parent = process.ppid;
setInterval(() => { if (process.ppid !== parent) process.exit(0); }, 2000).unref();
