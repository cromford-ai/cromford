import test from 'node:test';
import assert from 'node:assert/strict';
import { onRequest } from '../functions/api/coord/[[path]].js';

// BH-10531 item 1 (BH-10555): the coord proxy caches the sign-in verdict for
// 60 s. A read may use that cache. A write must not: after sign-out, a cached
// "signed in" must never buy a write. So every method except GET and HEAD
// probes the console again, and the fresh answer refreshes the cache.

const CONSOLE = 'https://harness-console.operator.workers.dev';
const SECRET = 'test-harness-secret';

// One fake world per test: the console answers 200 while signed in and a 302
// to the login page after sign-out. The jobs worker answers 201 to anything.
function world() {
  const state = { signedIn: true, probes: 0, forwarded: 0 };
  const real = globalThis.fetch;
  globalThis.fetch = async (input) => {
    const target = typeof input === 'string' ? input : input.url;
    if (target.startsWith(CONSOLE)) {
      state.probes += 1;
      return state.signedIn
        ? new Response('{}', { status: 200 })
        : new Response('', { status: 302, headers: { location: '/login' } });
    }
    state.forwarded += 1;
    return new Response(JSON.stringify({ ok: true }), { status: 201, headers: { 'content-type': 'application/json' } });
  };
  return { state, restore: () => { globalThis.fetch = real; } };
}

let seq = 0;
const freshCookie = () => `dash=bh10531-${process.pid}-${++seq}`;
const call = (cookie, method, rest = 'box-commands', body) =>
  onRequest({
    request: new Request(`https://console.example.pages.dev/api/coord/${rest}`, {
      method,
      headers: { cookie, 'content-type': 'application/json' },
      body
    }),
    env: { HARNESS_SECRET: SECRET },
    params: { path: rest.split('/') }
  });
const WRITE = JSON.stringify({ box: 'hub', type: 'backup_now', reason: 'x', confirm: true });

test('a GET probes once, then a POST after sign-out probes again and gets 403', async () => {
  const w = world();
  const cookie = freshCookie();
  try {
    const get = await call(cookie, 'GET', 'jobs');
    assert.notEqual(get.status, 403, 'signed-in GET passes');
    assert.equal(w.state.probes, 1, 'the first GET probes the console');
    w.state.signedIn = false;
    const forwardedBefore = w.state.forwarded;
    const post = await call(cookie, 'POST', 'box-commands', WRITE);
    assert.equal(w.state.probes, 2, 'the POST inside 60 s probes fresh');
    assert.equal(post.status, 403, 'a signed-out write is refused');
    assert.equal(w.state.forwarded, forwardedBefore, 'nothing reaches the jobs worker');
  } finally { w.restore(); }
});

test('a GET inside 60 s still answers from the cache', async () => {
  const w = world();
  const cookie = freshCookie();
  try {
    await call(cookie, 'GET', 'jobs');
    await call(cookie, 'GET', 'jobs');
    assert.equal(w.state.probes, 1, 'the second GET uses the cached verdict');
  } finally { w.restore(); }
});

test('HEAD stays cached', async () => {
  const w = world();
  const cookie = freshCookie();
  try {
    await call(cookie, 'GET', 'jobs');
    await call(cookie, 'HEAD', 'jobs');
    assert.equal(w.state.probes, 1, 'HEAD uses the cached verdict');
  } finally { w.restore(); }
});

for (const method of ['OPTIONS', 'POST', 'PUT', 'PATCH', 'DELETE']) {
  test(`${method} probes fresh even with a cached verdict`, async () => {
    const w = world();
    const cookie = freshCookie();
    try {
      await call(cookie, 'GET', 'jobs');
      assert.equal(w.state.probes, 1);
      const body = method === 'OPTIONS' || method === 'DELETE' ? undefined : WRITE;
      await call(cookie, method, 'box-commands', body);
      assert.equal(w.state.probes, 2, `${method} probes the console again`);
    } finally { w.restore(); }
  });
}

test('the fresh write answer refreshes the cache entry', async () => {
  const w = world();
  const cookie = freshCookie();
  try {
    await call(cookie, 'GET', 'jobs');
    w.state.signedIn = false;
    await call(cookie, 'POST', 'box-commands', WRITE);
    assert.equal(w.state.probes, 2);
    const get = await call(cookie, 'GET', 'jobs');
    assert.equal(w.state.probes, 2, 'the GET reads the refreshed entry');
    assert.equal(get.status, 403, 'the refreshed entry says signed out');
  } finally { w.restore(); }
});
