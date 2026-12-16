import test from 'node:test';
import assert from 'node:assert/strict';
import { onRequest } from '../functions/api/coord/[[path]].js';

// BH-8961: the MCP run_check tool reaches the jobs worker through the coord
// proxy as the fragment row coord-writes.d/8961-checks.js (POST checks), behind
// the same signed-in session check as every console write. Only project, ref,
// command, cpus and timeout_s travel; the actor is the proxy's own stamp. The
// box lane's routes (claim, heartbeat, requeue, result) stay 405 from a
// browser. check_result is a plain GET checks/<id>. The real onRequest; fetch
// stubbed.
const JOBS = 'https://harness-jobs.operator.workers.dev';
const CONSOLE = 'https://harness-console.operator.workers.dev';
const SECRET = 'fixture-harness-secret';

function stubFetch({ answer = [201, { check_id: 7, status: 'queued', deduped: false }], probe = 200 } = {}) {
  const seen = [];
  const real = globalThis.fetch;
  globalThis.fetch = async (input, init = {}) => {
    const target = typeof input === 'string' ? input : input.url;
    if (target.startsWith(CONSOLE)) return new Response('', { status: probe });
    seen.push({ url: target, method: init.method, body: init.body, headers: new Headers(init.headers || {}) });
    return new Response(JSON.stringify(answer[1]), { status: answer[0], headers: { 'content-type': 'application/json' } });
  };
  return { seen, restore: () => { globalThis.fetch = real; } };
}
let cookieSeq = 0;
const call = (rest, method, body) =>
  onRequest({
    request: new Request(`https://console.example.pages.dev/api/coord/${rest}`, {
      method,
      headers: { cookie: `dash=bh8961-${++cookieSeq}`, 'content-type': 'application/json' },
      body
    }),
    env: { HARNESS_SECRET: SECRET },
    params: { path: rest.split('/') }
  });

test('C-1 POST checks forwards the five fields plus the stamped actor, with the bearer', async () => {
  const f = stubFetch();
  try {
    const sent = {
      project: 'fixture-os', ref: 'main', command: 'exit 3', cpus: 4, timeout_s: 120,
      actor: 'evil-browser', claimer: 'box-x.1', box: 'box-x', status: 'ok'
    };
    const res = await call('checks', 'POST', JSON.stringify(sent));
    assert.equal(res.status, 201);
    assert.equal((await res.json()).check_id, 7);
    assert.equal(f.seen.length, 1);
    assert.equal(f.seen[0].url, `${JOBS}/api/checks`);
    assert.equal(f.seen[0].method, 'POST');
    assert.equal(f.seen[0].headers.get('authorization'), `Bearer ${SECRET}`);
    const fwd = JSON.parse(f.seen[0].body);
    for (const k of ['project', 'ref', 'command', 'cpus', 'timeout_s']) assert.equal(fwd[k], sent[k], k);
    assert.deepEqual(Object.keys(fwd).sort(), ['actor', 'command', 'cpus', 'project', 'ref', 'timeout_s']);
    assert.equal(typeof fwd.actor, 'string');
    assert.ok(fwd.actor.length > 0);
    assert.notEqual(fwd.actor, 'evil-browser');
    // A wrong type is not forwarded: cpus/timeout_s integers, the text fields strings.
    await call('checks', 'POST', JSON.stringify({ project: 7, ref: ['main'], command: 'true', cpus: '4', timeout_s: 1.5 }));
    const fwd2 = JSON.parse(f.seen[1].body);
    for (const k of ['project', 'ref', 'cpus', 'timeout_s']) assert.equal(k in fwd2, false, k);
    assert.equal(fwd2.command, 'true');
  } finally { f.restore(); }
});

test('C-1b a session the console does not accept forwards nothing', async () => {
  const f = stubFetch({ probe: 302 });
  try {
    const res = await call('checks', 'POST', JSON.stringify({ project: 'fixture-os', ref: 'main', command: 'true' }));
    assert.equal(res.status, 403);
    assert.equal(f.seen.length, 0);
  } finally { f.restore(); }
});

test('C-2 the box routes and other verbs on checks are 405 and not forwarded', async () => {
  const f = stubFetch();
  try {
    for (const [rest, method] of [['checks/claim', 'POST'], ['checks/1/result', 'POST'], ['checks/1/requeue', 'POST'],
      ['checks/1/heartbeat', 'POST'], ['checks', 'PUT'], ['checks', 'DELETE'], ['checks/1', 'PATCH']]) {
      const r = await call(rest, method, '{}');
      assert.equal(r.status, 405, `${method} ${rest}`);
    }
    assert.equal(f.seen.length, 0);
  } finally { f.restore(); }
});

test('C-3 GET checks/7 passes through to the worker', async () => {
  const f = stubFetch({ answer: [200, { check_id: 7, status: 'running' }] });
  try {
    const res = await call('checks/7', 'GET');
    assert.equal(res.status, 200);
    assert.equal((await res.json()).status, 'running');
    assert.equal(f.seen.length, 1);
    assert.equal(f.seen[0].url, `${JOBS}/api/checks/7`);
    assert.equal(f.seen[0].method, 'GET');
  } finally { f.restore(); }
});
