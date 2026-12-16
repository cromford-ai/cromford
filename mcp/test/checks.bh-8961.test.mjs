// BH-8961: run_check and check_result. run_check queues one command on a pool
// box through POST /api/coord/checks; check_result reads GET
// /api/coord/checks/<id>. Every case runs a REAL `node mcp/server.mjs` child
// against a console stub on 127.0.0.1. No other network.
//   M1 tools/list schemas   M2 run_check forwards one POST, the same payload
//   M3 refusals send nothing   M4 check_result forwards one GET
//   M5 each description names its partner tool
import { test } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const MCP_DIR = fileURLToPath(new URL('..', import.meta.url));
const SERVER = join(MCP_DIR, 'server.mjs');
const TOKEN = 'tok-fixture-bh8961';

function startConsole() {
  const requests = [];
  const send = (res, status, json) => { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(json)); };
  const server = http.createServer((req, res) => {
    let raw = '';
    req.on('data', (c) => { raw += c; });
    req.on('end', () => {
      const body = raw ? JSON.parse(raw) : null;
      requests.push({ method: req.method, path: req.url, body });
      if (req.method === 'POST' && req.url === '/api/coord/checks') return send(res, 201, { check_id: 7, status: 'queued', deduped: false });
      const m = /^\/api\/coord\/checks\/(\d+)$/.exec(req.url);
      if (req.method === 'GET' && m) {
        return send(res, 200, {
          check_id: Number(m[1]), status: 'failed', rc: 3, started_at: '2026-11-02T20:00:00Z',
          finished_at: '2026-11-02T20:01:00Z', box: 'box-fixture', log_tail: 'fixture line\n',
          artifact: { project: 'fixture-os', build_id: `CHECK-${m[1]}`, name: 'check_log' },
        });
      }
      send(res, 404, { error: 'not_found' });
    });
  });
  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => resolve({
      url: `http://127.0.0.1:${server.address().port}`,
      requests,
      api: () => requests.filter((r) => !r.path.startsWith('/login/')),
      close: () => new Promise((r) => { server.closeAllConnections?.(); server.close(() => r()); }),
    }));
  });
}

async function serve(t) {
  const stub = await startConsole();
  const child = spawn(process.execPath, [SERVER], {
    env: { PATH: process.env.PATH, HARNESS_CONSOLE_URL: stub.url, HARNESS_CONSOLE_TOKEN: TOKEN },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  const pending = new Map();
  createInterface({ input: child.stdout }).on('line', (line) => {
    const m = JSON.parse(line);
    pending.get(m.id)?.(m);
    pending.delete(m.id);
  });
  let id = 0;
  const rpc = (method, params) => new Promise((resolve) => {
    const mid = ++id;
    pending.set(mid, resolve);
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: mid, method, params }) + '\n');
  });
  t.after(async () => { child.kill(); await stub.close(); });
  await rpc('initialize', { protocolVersion: '2025-11-25' });
  const call = async (name, args) => {
    const before = stub.api().length;
    const r = await rpc('tools/call', { name, arguments: args });
    assert.equal(r.error, undefined, JSON.stringify(r));
    return { result: r.result, sent: stub.api().slice(before) };
  };
  return { stub, rpc, call };
}

test('M1 tools/list has run_check (write) and check_result (read) with the ticket schemas', async (t) => {
  const { rpc } = await serve(t);
  const r = await rpc('tools/list', {});
  const byName = new Map(r.result.tools.map((x) => [x.name, x]));
  const rc = byName.get('run_check');
  assert.ok(rc, 'run_check missing');
  const s = rc.inputSchema;
  assert.equal(s.type, 'object');
  assert.equal(s.additionalProperties, false);
  assert.deepEqual([...s.required].sort(), ['command', 'project', 'ref']);
  assert.deepEqual(Object.keys(s.properties).sort(), ['command', 'cpus', 'project', 'ref', 'timeout_s']);
  assert.equal(s.properties.project.maxLength, 100);
  assert.equal(s.properties.ref.maxLength, 200);
  assert.equal(s.properties.command.maxLength, 2000);
  assert.equal(s.properties.cpus.type, 'integer');
  assert.equal(s.properties.cpus.minimum, 1); assert.equal(s.properties.cpus.maximum, 8);
  assert.equal(s.properties.cpus.default, 4);
  assert.equal(s.properties.timeout_s.type, 'integer');
  assert.equal(s.properties.timeout_s.minimum, 60); assert.equal(s.properties.timeout_s.maximum, 3600);
  assert.equal(s.properties.timeout_s.default, 1500);
  const cr = byName.get('check_result');
  assert.ok(cr, 'check_result missing');
  assert.equal(cr.inputSchema.additionalProperties, false);
  assert.deepEqual(cr.inputSchema.required, ['check_id']);
  assert.deepEqual(Object.keys(cr.inputSchema.properties), ['check_id']);
  assert.equal(cr.inputSchema.properties.check_id.type, 'integer');
  assert.equal(cr.inputSchema.properties.check_id.minimum, 1);
  for (const tool of [rc, cr]) {
    assert.ok(!JSON.stringify(tool.inputSchema).match(/tenant|company/i), `${tool.name} declares no tenant property`);
  }
});

test('M2 run_check sends ONE POST /api/coord/checks with the same payload; an omitted cpus is left to the worker rows', async (t) => {
  const { call } = await serve(t);
  const args = { project: 'fixture-os', ref: 'main', command: 'exit 3', cpus: 2, timeout_s: 120 };
  let { result, sent } = await call('run_check', args);
  assert.notEqual(result.isError, true, JSON.stringify(result));
  assert.equal(sent.length, 1);
  assert.equal(sent[0].method, 'POST');
  assert.equal(sent[0].path, '/api/coord/checks');
  assert.deepEqual(sent[0].body, args);
  assert.equal(result.structuredContent.check_id, 7);
  assert.equal(result.structuredContent.status, 'queued');
  ({ result, sent } = await call('run_check', { project: 'fixture-os', ref: 'main', command: 'exit 3' }));
  assert.equal(sent.length, 1);
  // The worker fills cpus and timeout_s from checks.cpus_default and
  // checks.timeout_default_s; the tool sends only what the caller passed.
  assert.deepEqual(sent[0].body, { project: 'fixture-os', ref: 'main', command: 'exit 3' });
});

test('M3 out-of-range, wrong-type, missing and unknown arguments send nothing', async (t) => {
  const { call, stub } = await serve(t);
  const base = { project: 'fixture-os', ref: 'main', command: 'true' };
  for (const [args, path] of [
    [{ ...base, cpus: 9 }, 'cpus'], [{ ...base, cpus: 0 }, 'cpus'], [{ ...base, cpus: 2.5 }, 'cpus'], [{ ...base, cpus: '4' }, 'cpus'],
    [{ ...base, timeout_s: 30 }, 'timeout_s'], [{ ...base, timeout_s: 59 }, 'timeout_s'], [{ ...base, timeout_s: 3601 }, 'timeout_s'],
    [{ ...base, ref: 'x'.repeat(201) }, 'ref'], [{ ...base, command: 'x'.repeat(2001) }, 'command'],
    [{ project: 'fixture-os', ref: 'main' }, 'command'],
  ]) {
    const { result, sent } = await call('run_check', args);
    assert.equal(result.isError, true, JSON.stringify(args));
    assert.equal(result.content[0].text, `invalid_arguments: ${path}`, JSON.stringify(args));
    assert.equal(sent.length, 0);
  }
  const unk = await call('run_check', { ...base, box: 'box-x' });
  assert.equal(unk.result.isError, true);
  assert.equal(unk.sent.length, 0);
  for (const args of [{ check_id: 0 }, { check_id: '7' }, {}, { check_id: 7, extra: 1 }]) {
    const { result, sent } = await call('check_result', args);
    assert.equal(result.isError, true, JSON.stringify(args));
    assert.equal(sent.length, 0);
  }
  assert.equal(stub.api().length, 0);
});

test('M4 check_result sends ONE GET /api/coord/checks/42 and passes back the console answer', async (t) => {
  const { call } = await serve(t);
  const { result, sent } = await call('check_result', { check_id: 42 });
  assert.notEqual(result.isError, true, JSON.stringify(result));
  assert.equal(sent.length, 1);
  assert.equal(sent[0].method, 'GET');
  assert.equal(sent[0].path, '/api/coord/checks/42');
  const sc = result.structuredContent;
  assert.equal(sc.check_id, 42); assert.equal(sc.status, 'failed'); assert.equal(sc.rc, 3);
  assert.equal(sc.box, 'box-fixture'); assert.equal(sc.log_tail, 'fixture line\n');
  assert.deepEqual(sc.artifact, { project: 'fixture-os', build_id: 'CHECK-42', name: 'check_log' });
});

test('M5 each description says when to use it, what comes back and names its partner tool', async (t) => {
  const { rpc } = await serve(t);
  const r = await rpc('tools/list', {});
  const byName = new Map(r.result.tools.map((x) => [x.name, x]));
  const rc = byName.get('run_check').description;
  const cr = byName.get('check_result').description;
  assert.match(rc, /check_result/);
  assert.match(rc, /instead of .*Mac/i);
  assert.match(rc, /commit sha/i);
  assert.match(rc, /check_id/);
  assert.match(cr, /run_check/);
  assert.match(cr, /fetch_artifact/);
  for (const k of ['status', 'rc', 'started_at', 'finished_at', 'box', 'log_tail', 'artifact']) assert.match(cr, new RegExp(k), k);
});
