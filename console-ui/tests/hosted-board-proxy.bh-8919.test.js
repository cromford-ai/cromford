// BH-8919 (BH-7913 wave 2): the console's same-origin proxy to the hosted
// Board API (functions/api/hosted-board/[[path]].js) and the hosted-board calls
// of the `api` object (src/lib/hosted-board.js, spread into src/api.js).
//
// The hosted routes refuse HARNESS_SECRET, so the proxy sends the Pages env's
// operator token (HOSTED_BOARD_OPERATOR_TOKEN). Every test fakes globalThis.fetch:
// the console probe (signed in or not) and the jobs upstream. No vendor call.
//
//   X1  GET .../acme/boards is forwarded with the query; the status and body come back
//   X2  a keyed POST: Authorization Bearer <operator token>, the same Idempotency-Key,
//       the body unchanged, no cookie upstream
//   X3  a path with no project, an upper-case project, a dot segment: 404, 0 upstream
//   X4  PUT / DELETE: 405, 0 upstream
//   X5  a POST with no key, or a 7-character key: 400 idempotency_key, 0 upstream
//   X6  a QA (dashqa) write: 403, 0 probes, 0 upstream
//   X6b a QA-only read: 403 'not available to a QA session', 0 upstream
//   X7  a failed session probe (302, throw, no cookie): 403 unauthorized, 0 upstream
//   X8  the operator token is not in the response body or headers
//   X9  no HOSTED_BOARD_OPERATOR_TOKEN: 503 that names the variable, 0 upstream
//   X10 the upstream status passes through unchanged (409 mirrored, 401)
//   X11 api.hb* calls: the paths, the methods and one Idempotency-Key per POST
import test from 'node:test';
import assert from 'node:assert/strict';
import { onRequest } from '../functions/api/hosted-board/[[path]].js';
import { api } from '../src/api.js';
import { newIdemKey, ticketHref, boardHref } from '../src/lib/hosted-board.js';

const CONSOLE = 'https://harness-console.operator.workers.dev';
const JOBS = 'https://harness-jobs.operator.workers.dev';
const TOKEN = 'tok-fixture-operator-bh8919';
const ORIGIN = 'https://console.example.pages.dev';

// One fake world per test. probe: 200 (signed in), 302 (signed out) or 'throw'.
function world({ probe = 200, upstream = () => new Response('{"ok":true}', { status: 200, headers: { 'content-type': 'application/json' } }) } = {}) {
  const log = { probes: 0, up: [] };
  const real = globalThis.fetch;
  globalThis.fetch = async (input, init = {}) => {
    const target = typeof input === 'string' ? input : input.url;
    if (target.startsWith(CONSOLE)) {
      log.probes += 1;
      if (probe === 'throw') throw new Error('down');
      return new Response('{}', { status: probe });
    }
    const headers = new Headers(init.headers || (typeof input === 'string' ? {} : input.headers));
    const body = init.body === undefined ? null : typeof init.body === 'string' ? init.body : await new Response(init.body).text();
    log.up.push({ url: target, method: init.method || 'GET', headers, body });
    return upstream({ url: target, method: init.method, headers, body });
  };
  return { log, restore: () => { globalThis.fetch = real; } };
}

let seq = 0;
function call(path, { method = 'GET', cookie = `dash=bh8919-${process.pid}-${++seq}`, headers = {}, body, env = { HOSTED_BOARD_OPERATOR_TOKEN: TOKEN } } = {}) {
  const h = { ...headers };
  if (cookie) h.cookie = cookie;
  if (body !== undefined) h['content-type'] = 'application/json';
  const rest = path.replace(/^\/api\/hosted-board\/?/, '');
  return onRequest({
    request: new Request(ORIGIN + path, { method, headers: h, body }),
    env,
    params: { path: rest.split('?')[0].split('/').filter(Boolean) }
  });
}

const KEY = 'bh8919-key-0001';

test('X1 a GET is forwarded with its query, and the upstream answer comes back', async () => {
  const UP_BODY = '{"boards":[{"id":"product-board"}]}';
  const w = world({ upstream: () => new Response(UP_BODY, { status: 200, headers: { 'content-type': 'application/json' } }) });
  try {
    const r = await call('/api/hosted-board/acme/boards/product-board/tickets?cursor=abc');
    assert.equal(r.status, 200);
    // TEST-CHANGE (BH-11826): these asserts pin the owned field (the pass-through text, or .error); every value pinned before is still pinned.
    assert.equal(await r.text(), UP_BODY, 'the upstream body passes through byte for byte');
    assert.equal(w.log.probes, 1, 'one session probe per request');
    assert.equal(w.log.up.length, 1);
    assert.equal(w.log.up[0].url, `${JOBS}/api/hosted-board/acme/boards/product-board/tickets?cursor=abc`);
    assert.equal(w.log.up[0].method, 'GET');
  } finally { w.restore(); }
});

test('X2 a keyed POST carries the operator token, the same key and the body; never the cookie', async () => {
  const w = world({ upstream: () => new Response('{"id":"t1"}', { status: 200, headers: { 'content-type': 'application/json' } }) });
  try {
    const body = JSON.stringify({ toStatus: 'review' });
    const r = await call('/api/hosted-board/acme/tickets/ACME-1/move', {
      method: 'POST', body, headers: { 'Idempotency-Key': KEY, authorization: 'Bearer browser-sent' },
    });
    assert.equal(r.status, 200);
    const up = w.log.up[0];
    assert.equal(up.url, `${JOBS}/api/hosted-board/acme/tickets/ACME-1/move`);
    assert.equal(up.method, 'POST');
    assert.equal(up.headers.get('authorization'), `Bearer ${TOKEN}`);
    assert.equal(up.headers.get('idempotency-key'), KEY);
    assert.equal(up.headers.get('content-type'), 'application/json');
    assert.equal(up.headers.get('cookie'), null, 'the browser cookie never goes upstream');
    assert.equal(up.body, body, 'the body passes through unchanged');
  } finally { w.restore(); }
});

test('X3 a path that is not /api/hosted-board/<project>/<rest> is 404 with no upstream call', async () => {
  const w = world();
  try {
    for (const p of ['/api/hosted-board/', '/api/hosted-board/acme', '/api/hosted-board/ACME/boards',
      '/api/hosted-board/-acme/boards', '/api/hosted-board/acme/%2e%2e/coord/x', '/api/hosted-board/acme/./boards']) {
      const r = await call(p);
      assert.equal(r.status, 404, p);
    }
    // A dot-dot segment the URL parser did not fold (params carry it raw).
    const r = await onRequest({
      request: new Request(`${ORIGIN}/api/hosted-board/acme/boards`, { headers: { cookie: 'dash=x' } }),
      env: { HOSTED_BOARD_OPERATOR_TOKEN: TOKEN },
      params: { path: ['acme', '..', 'coord', 'x'] },
    });
    assert.equal(r.status, 404);
    assert.equal(w.log.up.length, 0);
  } finally { w.restore(); }
});

test('X4 a method other than GET or POST is 405 with no upstream call', async () => {
  const w = world();
  try {
    for (const method of ['PUT', 'DELETE', 'PATCH']) {
      const r = await call('/api/hosted-board/acme/boards', { method, headers: { 'Idempotency-Key': KEY }, body: '{}' });
      assert.equal(r.status, 405, method);
    }
    assert.equal(w.log.up.length, 0);
  } finally { w.restore(); }
});

test('X5 a POST with no key, or a key under 8 characters, is 400 idempotency_key', async () => {
  const w = world();
  try {
    for (const headers of [{}, { 'Idempotency-Key': 'abcdefg' }, { 'Idempotency-Key': 'bad key with spaces' }]) {
      const r = await call('/api/hosted-board/acme/tickets/ACME-1/comments', { method: 'POST', body: '{"body":"x"}', headers });
      assert.equal(r.status, 400, JSON.stringify(headers));
      assert.equal((await r.json()).error, 'idempotency_key');
    }
    assert.equal(w.log.up.length, 0);
  } finally { w.restore(); }
});

test('X6 a write from a QA session is 403 before any probe or upstream call', async () => {
  const w = world();
  try {
    const r = await call('/api/hosted-board/acme/tickets/ACME-1/move', {
      method: 'POST', cookie: 'dashqa=q1', body: '{"toStatus":"done"}', headers: { 'Idempotency-Key': KEY },
    });
    assert.equal(r.status, 403);
    assert.equal(w.log.probes, 0);
    assert.equal(w.log.up.length, 0);
  } finally { w.restore(); }
});

test('X6b a read from a QA-only session is 403 with no upstream call (the operator token opens every project)', async () => {
  const w = world();
  try {
    const r = await call('/api/hosted-board/acme/boards', { cookie: 'dashqa=q1' });
    assert.equal(r.status, 403);
    assert.equal((await r.json()).error, 'not available to a QA session');
    assert.equal(w.log.up.length, 0);
  } finally { w.restore(); }
});

test('X7 a failed session probe is 403 unauthorized with no upstream call', async () => {
  for (const [probe, cookie] of [[302, 'dash=gone'], ['throw', 'dash=x'], [200, '']]) {
    const w = world({ probe });
    try {
      const r = await call('/api/hosted-board/acme/boards', { cookie });
      assert.equal(r.status, 403, `probe ${probe}`);
      assert.equal((await r.json()).error, 'unauthorized');
      assert.equal(w.log.up.length, 0);
    } finally { w.restore(); }
  }
});

test('X8 the operator token never reaches the browser', async () => {
  // An upstream that echoes the request headers must still not leak it.
  const w = world({ upstream: ({ headers }) => new Response(JSON.stringify({ ok: true }), {
    status: 200, headers: { 'content-type': 'application/json', 'x-echo-auth': headers.get('authorization') || '' } }) });
  try {
    for (const [path, opts] of [
      ['/api/hosted-board/acme/boards', {}],
      ['/api/hosted-board/acme/tickets/ACME-1/turn', { method: 'POST', body: '{"to":"client"}', headers: { 'Idempotency-Key': KEY } }],
      ['/api/hosted-board/ACME/boards', {}],
    ]) {
      const r = await call(path, opts);
      const text = await r.text();
      assert.ok(!text.includes(TOKEN), `${path}: body`);
      for (const [, v] of r.headers) assert.ok(!v.includes(TOKEN), `${path}: header`);
    }
  } finally { w.restore(); }
});

test('X9 with no operator token the proxy answers 503 and names the variable', async () => {
  const w = world();
  try {
    const r = await call('/api/hosted-board/acme/boards', { env: {} });
    assert.equal(r.status, 503);
    const b = await r.json();
    assert.match(b.error, /HOSTED_BOARD_OPERATOR_TOKEN/);
    assert.equal(w.log.up.length, 0);
  } finally { w.restore(); }
});

test('X10 the upstream status and body pass through unchanged', async () => {
  for (const [status, body] of [[409, { error: 'mirrored', reason: 'ACME-2 is mirrored from jira.' }], [401, { error: 'unauthorized' }], [201, { id: 'n' }]]) {
    const w = world({ upstream: () => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } }) });
    try {
      const r = await call('/api/hosted-board/acme/tickets/ACME-2/move', { method: 'POST', body: '{"toStatus":"done"}', headers: { 'Idempotency-Key': KEY } });
      assert.equal(r.status, status);
      assert.deepEqual(await r.json(), body);
    } finally { w.restore(); }
  }
});

// ── the api calls (src/lib/hosted-board.js through src/api.js) ──────────────

function apiWorld(answer = () => ({ status: 200, body: { ok: true } })) {
  const calls = [];
  const real = globalThis.fetch;
  globalThis.fetch = async (path, init = {}) => {
    const headers = new Headers(init.headers || {});
    calls.push({ path, method: init.method || 'GET', key: headers.get('idempotency-key'), body: init.body === undefined ? undefined : JSON.parse(init.body) });
    const a = answer(path, init);
    return new Response(JSON.stringify(a.body), { status: a.status, headers: { 'content-type': 'application/json' } });
  };
  return { calls, restore: () => { globalThis.fetch = real; } };
}

test('X11 the hb* calls hit the hosted-board paths, and every POST carries one key', async () => {
  const w = apiWorld();
  try {
    const k = newIdemKey();
    assert.match(k, /^[A-Za-z0-9._:-]{8,128}$/, 'the key passes the proxy regex');
    assert.notEqual(newIdemKey(), k, 'each action gets a new key');
    await api.hbBoards('acme');
    await api.hbTickets('acme', 'product-board');
    await api.hbTickets('acme', 'product-board', 'cur/1');
    await api.hbTicket('acme', 'ACME-1');
    await api.hbCreate('acme', 'product-board', { title: 'T' }, k);
    await api.hbComment('acme', 'id-1', 'hello', k);
    await api.hbMove('acme', 'id-1', 'review', k);
    await api.hbTurn('acme', 'id-1', 'client', k);
    await api.hbAssign('acme', 'id-1', { kind: 'agent', id: 'builder' }, k);
    await api.hbAssign('acme', 'id-1', null, k);
    const got = w.calls.map((c) => [c.method, c.path, c.key, c.body]);
    const B = '/api/hosted-board/acme';
    assert.deepEqual(got, [
      ['GET', `${B}/boards`, null, undefined],
      ['GET', `${B}/boards/product-board/tickets`, null, undefined],
      ['GET', `${B}/boards/product-board/tickets?cursor=cur%2F1`, null, undefined],
      ['GET', `${B}/tickets/ACME-1`, null, undefined],
      ['POST', `${B}/boards/product-board/tickets`, k, { title: 'T' }],
      ['POST', `${B}/tickets/id-1/comments`, k, { body: 'hello' }],
      ['POST', `${B}/tickets/id-1/move`, k, { toStatus: 'review' }],
      ['POST', `${B}/tickets/id-1/turn`, k, { to: 'client' }],
      ['POST', `${B}/tickets/id-1/assign`, k, { kind: 'agent', id: 'builder' }],
      ['POST', `${B}/tickets/id-1/assign`, k, { kind: null, id: null }],
    ]);
  } finally { w.restore(); }
});

test('X11b a POST with no key is refused in the browser, and a 409 keeps its reason on err.body', async () => {
  const w = apiWorld(() => ({ status: 409, body: { error: 'mirrored', reason: 'ACME-2 is mirrored from jira.' } }));
  try {
    await assert.rejects(api.hbMove('acme', 'id-2', 'done'), /idempotency key/);
    assert.equal(w.calls.length, 0, 'no key, no request');
    const err = await api.hbMove('acme', 'id-2', 'done', newIdemKey()).then(() => null, (e) => e);
    assert.equal(err.status, 409);
    assert.equal(err.body.reason, 'ACME-2 is mirrored from jira.');
  } finally { w.restore(); }
});

test('X12 ticketHref and boardHref build the one literal form of each path', () => {
  assert.equal(ticketHref('acme', 'ACME-1'), '/t/ACME-1?project=acme');
  assert.equal(ticketHref('acme', 'A B/1'), '/t/A%20B%2F1?project=acme');
  assert.equal(boardHref('acme'), '/board/acme');
});
