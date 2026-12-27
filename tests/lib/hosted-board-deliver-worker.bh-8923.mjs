// tests/lib/hosted-board-deliver-worker.bh-8923.mjs — an HTTP server on
// 127.0.0.1 for tests/hosted-board-deliver.bh-8923-test.sh, so
// bin/hosted-board-deliver.sh and `bin/jobs-client.sh hosted-board-webhook`
// are driven over real curl against the REAL jobs worker
// (worker/jobs/src/index.js) on node:sqlite with the jobs schema applied. The
// shape is tests/lib/hosted-board-worker.bh-8918.mjs, plus a FAKE RECEIVER:
// globalThis.fetch is replaced before the worker loads, so the worker's
// outbound send (sendOne in worker/jobs/src/lib/hosted-board-webhooks.js) never
// leaves this process. 0 network.
//
//   node hosted-board-deliver-worker.bh-8923.mjs <log> <epoch>
//
// Test hooks (never worker routes):
//   POST /__sql {sql, params}      runs one fixture statement; answers {rows}
//   POST /__receiver {status}      the HTTP status the fake receiver answers;
//                                  0 = it never answers (the send waits until
//                                  its own timeout aborts it)
//   POST /__worker {status}        0 = the worker answers; else every worker
//                                  request answers this status (an outage)
//
// Every request appends `<METHOD> <path> <status> secret=<0|1>` to <log>; every
// receiver send appends `SEND <url> <delivery id> <status>` to <log>.receiver.
// The clock is pinned to <epoch>. Exits 3 when node:sqlite is missing, and on
// its own after 300 s.
import { createServer } from 'node:http';
import { appendFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const [, , log, epoch0] = process.argv;
const clockMs = Number(epoch0) * 1000;
const RealDate = Date;
class FixtureDate extends RealDate {
  constructor(...a) { if (a.length === 0) super(clockMs); else super(...a); }
  static now() { return clockMs; }
}
globalThis.Date = FixtureDate;

let receiverStatus = 200;
let workerDown = 0;
globalThis.fetch = async (url, init = {}) => {
  const h = init.headers || {};
  const id = h['X-Hosted-Board-Delivery'] || h['x-hosted-board-delivery'] || '-';
  appendFileSync(`${log}.receiver`, `SEND ${url} ${id} ${receiverStatus}\n`);
  if (receiverStatus === 0) {
    return new Promise((_, rej) => { init.signal.addEventListener('abort', () => rej(init.signal.reason)); });
  }
  return new Response('{}', { status: receiverStatus });
};

const SECRET = 'fixture-harness-secret';
const ROOT = fileURLToPath(new URL('../../', import.meta.url));
let DatabaseSync;
try { ({ DatabaseSync } = await import('node:sqlite')); } catch { process.exit(3); }
const worker = (await import(`${ROOT}worker/jobs/src/index.js`)).default;
const { d1tx } = await import(`${ROOT}worker/jobs/test/lib/d1-tx.bh-8918.js`);
const { jobsSchemaSql } = await import(`${ROOT}worker/jobs/test/lib/jobs-schema.js`);
const db = new DatabaseSync(':memory:');
db.exec(jobsSchemaSql());
const env = { DB: d1tx(db), HARNESS_SECRET: SECRET };

const handle = async (method, path, headers, body) => {
  if (path === '/__sql') {
    const b = JSON.parse(body);
    const st = db.prepare(b.sql);
    const rows = /^\s*select/i.test(b.sql) ? st.all(...(b.params || [])) : (st.run(...(b.params || [])), []);
    return [200, JSON.stringify({ rows })];
  }
  if (path === '/__receiver') { receiverStatus = Number(JSON.parse(body).status); return [200, '{}']; }
  if (path === '/__worker') { workerDown = Number(JSON.parse(body).status); return [200, '{}']; }
  if (workerDown) return [workerDown, JSON.stringify({ error: 'fixture outage' })];
  const h = { 'content-type': 'application/json' };
  for (const k of ['authorization', 'idempotency-key']) if (headers[k]) h[k] = headers[k];
  const req = new Request(`http://jobs.fixture.invalid${path}`, {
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
    const secret = (req.headers.authorization || '') === `Bearer ${SECRET}` ? 1 : 0;
    appendFileSync(log, `${req.method} ${req.url} ${code} secret=${secret}\n`);
    res.writeHead(code, { 'content-type': 'application/json' });
    res.end(out);
  });
});
server.listen(0, '127.0.0.1', () => { console.log(server.address().port); });
setTimeout(() => process.exit(0), 300000).unref();
