import test from 'node:test';
import assert from 'node:assert/strict';
import { onRequest } from '../functions/api/hosted-board/[[path]].js';

// BH-8920 T6: the same-origin proxy /api/hosted-board/* -> harness-jobs.
// The real onRequest runs; fetch is a stub that answers only the console
// probe host and the jobs host, and throws on any other host (0 network).
// Each test builds its own stub and its own cookie values (no shared state).

const ORIGIN = 'https://console.example.pages.dev';
const JOBS = 'https://harness-jobs.operator.workers.dev';
const CONSOLE = 'https://harness-console.operator.workers.dev';
const OP_TOKEN = 'hbop-fixture-token';

// probe: the console probe status. upstream: (url, init) -> Response.
function stubFetch({ probe = 200, upstream } = {}) {
  const probes = [];
  const seen = [];
  const real = globalThis.fetch;
  globalThis.fetch = async (input, init = {}) => {
    const url = typeof input === 'string' ? input : input.url;
    if (url.startsWith(CONSOLE + '/')) {
      probes.push({ url, headers: new Headers(init.headers || {}) });
      return new Response('', { status: probe });
    }
    if (url.startsWith(JOBS + '/')) {
      const h = new Headers(init.headers || {});
      seen.push({ url, method: init.method || 'GET', headers: h, body: init.body });
      if (upstream) return upstream(url, init);
      return new Response('{"ok":true}', { status: 200, headers: { 'content-type': 'application/json' } });
    }
    throw new Error(`unexpected host in test: ${url}`);
  };
  return { probes, seen, restore: () => { globalThis.fetch = real; } };
}

let seq = 0;
const uniq = (p) => `${p}-${process.pid}-${++seq}`;

function call({ method = 'GET', segs, search = '', body, cookie, origin, headers: extra = {}, env } = {}) {
  const headers = { 'content-type': 'application/json', ...extra };
  if (cookie) headers.cookie = cookie;
  if (origin) headers.origin = origin;
  return onRequest({
    request: new Request(`${ORIGIN}/api/hosted-board/${segs.join('/')}${search}`, { method, headers, body }),
    env: env || { HOSTED_BOARD_OPERATOR_TOKEN: OP_TOKEN },
    params: { path: segs }
  });
}

test('P1 a dash cookie the console probe accepts: upstream gets the operator bearer and no cookie', async () => {
  const f = stubFetch({ probe: 200 });
  try {
    const project = uniq('p1');
    const dash = uniq('dash');
    const res = await call({ segs: [project, 'members'], search: '?limit=5', cookie: `dash=${dash}; hbm=${uniq('hbm')}; other=1` });
    assert.equal(res.status, 200);
    assert.equal(f.probes.length, 1);
    assert.equal(f.probes[0].headers.get('cookie'), `dash=${dash}`, 'only the dash cookie goes to the probe');
    assert.equal(f.seen.length, 1);
    assert.equal(f.seen[0].url, `${JOBS}/api/hosted-board/${project}/members?limit=5`);
    assert.equal(f.seen[0].headers.get('authorization'), `Bearer ${OP_TOKEN}`);
    assert.equal(f.seen[0].headers.get('cookie'), null);
  } finally { f.restore(); }
});

test('P2 an hbm cookie only: upstream gets cookie hbm=... and no Authorization', async () => {
  const f = stubFetch();
  try {
    const project = uniq('p2');
    const hbm = uniq('hbm');
    const res = await call({ segs: [project, 'me'], cookie: `theme=dark; hbm=${hbm}` });
    assert.equal(res.status, 200);
    assert.equal(f.probes.length, 0, 'no dash cookie: no probe');
    assert.equal(f.seen.length, 1);
    assert.equal(f.seen[0].headers.get('cookie'), `hbm=${hbm}`);
    assert.equal(f.seen[0].headers.get('authorization'), null);
  } finally { f.restore(); }
});

test('P2b a dash cookie the probe refuses falls to the hbm cookie, never the operator bearer', async () => {
  const f = stubFetch({ probe: 401 });
  try {
    const hbm = uniq('hbm');
    const res = await call({ segs: [uniq('p2b'), 'me'], cookie: `dash=${uniq('dash')}; hbm=${hbm}` });
    assert.equal(res.status, 200);
    assert.equal(f.seen[0].headers.get('authorization'), null);
    assert.equal(f.seen[0].headers.get('cookie'), `hbm=${hbm}`);
  } finally { f.restore(); }
});

test('P2c an Authorization header from the browser is never forwarded', async () => {
  const f = stubFetch();
  try {
    await call({ segs: [uniq('p2c'), 'health'], headers: { authorization: 'Bearer browser-sent' } });
    assert.equal(f.seen.length, 1);
    assert.equal(f.seen[0].headers.get('authorization'), null);
    assert.equal(f.seen[0].headers.get('cookie'), null);
  } finally { f.restore(); }
});

test('P3 a dashqa write: 403, nothing forwarded', async () => {
  const f = stubFetch();
  try {
    const res = await call({ method: 'POST', segs: [uniq('p3'), 'members', 'invite'], cookie: `dashqa=${uniq('qa')}`, origin: ORIGIN, body: '{}' });
    assert.equal(res.status, 403);
    assert.match((await res.json()).error, /read-only/);
    assert.equal(f.seen.length, 0);
    assert.equal(f.probes.length, 0);
  } finally { f.restore(); }
});

test('P4 a viewer hbm move from this origin: the upstream 403 passes through with need: move', async () => {
  const project = uniq('p4');
  const f = stubFetch({
    upstream: () => new Response(JSON.stringify({ error: 'forbidden', role: 'viewer', need: 'move' }), {
      status: 403, headers: { 'content-type': 'application/json' }
    })
  });
  try {
    const body = JSON.stringify({ to: 'done' });
    const res = await call({ method: 'POST', segs: [project, 'tickets', '7', 'move'], cookie: `hbm=${uniq('hbm')}`, origin: ORIGIN, body });
    assert.equal(res.status, 403);
    const refusal = await res.json();
    assert.deepEqual([refusal.error, refusal.role, refusal.need], ['forbidden', 'viewer', 'move']);
    assert.equal(f.seen.length, 1);
    assert.equal(f.seen[0].method, 'POST');
    assert.equal(f.seen[0].url, `${JOBS}/api/hosted-board/${project}/tickets/7/move`);
    assert.equal(await new Response(f.seen[0].body).text(), body, 'the body is forwarded as sent');
  } finally { f.restore(); }
});

test('P5 no HOSTED_BOARD_OPERATOR_TOKEN with a valid dash: 503 naming it, nothing forwarded', async () => {
  const f = stubFetch({ probe: 200 });
  try {
    const res = await call({ segs: [uniq('p5'), 'members'], cookie: `dash=${uniq('dash')}`, env: {} });
    assert.equal(res.status, 503);
    assert.match((await res.json()).error, /HOSTED_BOARD_OPERATOR_TOKEN/);
    assert.equal(f.seen.length, 0);
  } finally { f.restore(); }
});

test('P6 an hbm write with a foreign Origin: 403, upstream not called', async () => {
  const f = stubFetch();
  try {
    const res = await call({ method: 'POST', segs: [uniq('p6'), 'members', 'invite'], cookie: `hbm=${uniq('hbm')}`, origin: 'https://evil.example', body: '{}' });
    assert.equal(res.status, 403);
    assert.match((await res.json()).error, /origin/i);
    assert.equal(f.seen.length, 0);
  } finally { f.restore(); }
});

test('P6b an hbm write with no Origin and Sec-Fetch-Site cross-site: 403; same-origin: forwarded', async () => {
  const f = stubFetch();
  try {
    const segs = [uniq('p6b'), 'session', 'sign-out'];
    const bad = await call({ method: 'POST', segs, cookie: `hbm=${uniq('hbm')}`, headers: { 'sec-fetch-site': 'cross-site' }, body: '{}' });
    assert.equal(bad.status, 403);
    assert.equal(f.seen.length, 0);
    const ok = await call({ method: 'POST', segs, cookie: `hbm=${uniq('hbm')}`, headers: { 'sec-fetch-site': 'same-origin' }, body: '{}' });
    assert.equal(ok.status, 200);
    assert.equal(f.seen.length, 1);
  } finally { f.restore(); }
});

test('P7 accept: no credential is forwarded, and the upstream Set-Cookie reaches the browser', async () => {
  const project = uniq('p7');
  const cookie = `hbm=abc123; Path=/api/hosted-board/${project}; HttpOnly; Secure; SameSite=Lax; Max-Age=2592000`;
  const f = stubFetch({
    upstream: () => {
      const h = new Headers({ 'content-type': 'application/json' });
      h.append('set-cookie', cookie);
      return new Response(JSON.stringify({ project, role: 'viewer', memberId: 'm1' }), { status: 200, headers: h });
    }
  });
  try {
    const res = await call({ method: 'POST', segs: [project, 'invites', 'accept'], origin: ORIGIN, body: JSON.stringify({ token: 'v1.x.1.y' }) });
    assert.equal(res.status, 200);
    assert.equal(f.seen.length, 1);
    assert.equal(f.seen[0].headers.get('authorization'), null);
    assert.equal(f.seen[0].headers.get('cookie'), null);
    assert.deepEqual(res.headers.getSetCookie(), [cookie]);
    assert.equal((await res.json()).role, 'viewer');
  } finally { f.restore(); }
});

test('P8 a path segment of .. or an encoded slash is 404, and nothing is forwarded', async () => {
  const f = stubFetch();
  try {
    for (const segs of [['..', 'prompts'], [uniq('p8'), '..', '..', 'dash'], [uniq('p8'), 'a%2Fb'], []]) {
      const res = await call({ segs });
      assert.equal(res.status, 404, `segs ${JSON.stringify(segs)}`);
    }
    assert.equal(f.seen.length, 0);
  } finally { f.restore(); }
});

test('P9 a method other than GET, HEAD or POST is 405', async () => {
  const f = stubFetch();
  try {
    const res = await call({ method: 'DELETE', segs: [uniq('p9'), 'members', 'm1'], cookie: `hbm=${uniq('hbm')}`, origin: ORIGIN });
    assert.equal(res.status, 405);
    assert.equal(f.seen.length, 0);
  } finally { f.restore(); }
});

test('P10 the jobs worker unreachable is 502', async () => {
  const f = stubFetch({ upstream: () => { throw new Error('down'); } });
  try {
    const res = await call({ segs: [uniq('p10'), 'me'], cookie: `hbm=${uniq('hbm')}` });
    assert.equal(res.status, 502);
  } finally { f.restore(); }
});
