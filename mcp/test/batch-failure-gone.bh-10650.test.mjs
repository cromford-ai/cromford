// BH-10650: batch_failure answers {gone:true} for a closed Mergify draft that
// GitHub no longer serves, but ONLY when a probe of /repos/<repo> answers 200
// (the token can see the repo). Every other 404 stays fail('github_http_404'),
// so a refused token still takes BH-8748's token-refused path.
//
// Rows D1-D9 of the plan's decision table, each through the REAL registry and
// the REAL githubFetch against a loopback stub fed from the 7714 fixture. A
// fetch recorder blocks every call off the stub (0 network calls), and each
// row asserts how many times the stub saw the GET /repos/<repo> probe.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import http from 'node:http';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const fetched = [];
const realFetch = globalThis.fetch;
let stubOrigin = null;
globalThis.fetch = (input, init) => {
  const url = String(input instanceof Request ? input.url : input);
  fetched.push(url);
  if (!stubOrigin || !url.startsWith(stubOrigin + '/')) return Promise.reject(new Error(`blocked off-stub fetch: ${url}`));
  return realFetch(input, init);
};

const { loadTools, callTool } = await import('../lib/tools.mjs');
const HERE = dirname(fileURLToPath(import.meta.url));
const FIXTURE = JSON.parse(readFileSync(join(HERE, 'fixtures/batch-failure.bh-7714.json'), 'utf8'));
const clone = (v) => JSON.parse(JSON.stringify(v));
const R = '/repos/acme/widgets';
const P1 = '?per_page=100&page=1';
const HEAD = FIXTURE.head_sha;
const registry = await loadTools(new URL('../tools/', import.meta.url));

function startGithub(routes) {
  const requests = [];
  const server = http.createServer((req, res) => {
    req.resume();
    req.on('end', () => {
      requests.push(req.url);
      const r = routes[req.url];
      if (!r) {
        res.writeHead(404, { 'content-type': 'application/json' });
        return res.end('{"message":"Not Found"}');
      }
      res.writeHead(r.status ?? 200, { 'content-type': 'application/json', ...(r.headers ?? {}) });
      res.end(JSON.stringify(r.json ?? null));
    });
  });
  return new Promise((resolve) => server.listen(0, '127.0.0.1', () => {
    const url = `http://127.0.0.1:${server.address().port}`;
    resolve({ url, requests, close: () => new Promise((r) => { server.closeAllConnections?.(); server.close(() => r()); }) });
  }));
}

// routes: the fixture routes plus the repo probe answering `repo` (a status, or
// null for "no route", which the stub answers 404).
async function run(t, edit, repo = 200) {
  const routes = clone(FIXTURE.routes);
  if (repo !== null) routes[R] = { status: repo, json: repo === 200 ? { full_name: 'acme/widgets' } : { message: 'x' } };
  edit(routes);
  const gh = await startGithub(routes);
  stubOrigin = gh.url;
  t.after(() => gh.close());
  const before = fetched.length;
  const ctx = { cfg: { url: 'http://console.invalid', token: null, secret: null }, github: { url: gh.url, token: 'gh-tok-gone' } };
  const r = await callTool(registry, 'batch_failure', { repo: 'acme/widgets', draft: 900 }, ctx);
  const offStub = fetched.slice(before).filter((u) => !u.startsWith(gh.url + '/'));
  assert.deepEqual(offStub, [], 'no fetch off the stub');
  return { r, probes: gh.requests.filter((u) => u === R).length };
}
const gone = (r) => {
  assert.notEqual(r.isError, true, r.content?.[0]?.text);
  assert.deepEqual(r.structuredContent, JSON.parse(r.content[0].text));
  return r.structuredContent;
};
const failText = (r) => {
  assert.equal(r.isError, true, `want an error, got ${r.content?.[0]?.text}`);
  assert.equal(r.structuredContent, undefined, 'fail() carries no structuredContent');
  return r.content[0].text;
};
const dropPull = (routes) => { delete routes[`${R}/pulls/900`]; };
const closePull = (login) => (routes) => {
  const p = routes[`${R}/pulls/900`].json;
  p.state = 'closed';
  if (login) p.user = { login };
};
const dropChecks = (routes) => { delete routes[`${R}/commits/${HEAD}/check-runs${P1}`]; };

test('D1 pull 404, repo readable: gone, reason draft_not_found, 1 probe', async (t) => {
  const { r, probes } = await run(t, dropPull, 200);
  assert.deepEqual(gone(r), { gone: true, repo: 'acme/widgets', draft: 900, reason: 'draft_not_found' });
  assert.equal(probes, 1);
});

test('D2 pull 404, repo 404 (refused token): fail github_http_404, not gone', async (t) => {
  const { r, probes } = await run(t, dropPull, null);
  assert.equal(failText(r), 'github_http_404');
  assert.equal(probes, 1);
});

test('D3 pull 404, repo 401: fail github_http_404', async (t) => {
  const { r, probes } = await run(t, dropPull, 401);
  assert.equal(failText(r), 'github_http_404');
  assert.equal(probes, 1);
});

test('D4 closed mergify draft, check-runs 404, repo readable: gone, reason head_not_found', async (t) => {
  const { r, probes } = await run(t, (x) => { closePull()(x); dropChecks(x); }, 200);
  assert.deepEqual(gone(r), { gone: true, repo: 'acme/widgets', draft: 900, reason: 'head_not_found' });
  assert.equal(probes, 1);
});

test('D5 near miss: OPEN mergify draft, check-runs 404: fail github_http_404, no probe', async (t) => {
  const { r, probes } = await run(t, dropChecks, 200);
  assert.equal(failText(r), 'github_http_404');
  assert.equal(probes, 0);
});

test('D6 near miss: closed draft by another author, check-runs 404: fail github_http_404, no probe', async (t) => {
  const { r, probes } = await run(t, (x) => { closePull('someone')(x); dropChecks(x); }, 200);
  assert.equal(failText(r), 'github_http_404');
  assert.equal(probes, 0);
});

test('D7 pull 500: fail github_http_500, no probe', async (t) => {
  const { r, probes } = await run(t, (x) => { x[`${R}/pulls/900`] = { status: 500, json: { message: 'boom' } }; }, 200);
  assert.equal(failText(r), 'github_http_500');
  assert.equal(probes, 0);
});

test('D8 pull 403 rate limited: fail github_rate_limited, no probe', async (t) => {
  const { r, probes } = await run(t, (x) => {
    x[`${R}/pulls/900`] = { status: 403, json: { message: 'API rate limit exceeded' }, headers: { 'x-ratelimit-remaining': '0' } };
  }, 200);
  assert.equal(failText(r), 'github_rate_limited');
  assert.equal(probes, 0);
});

test('D9 closed mergify draft, checks readable: the normal reply, no gone key, no probe', async (t) => {
  const { r, probes } = await run(t, closePull(), 200);
  const o = gone(r);
  assert.equal(o.gone, undefined);
  assert.equal(o.draft, 900);
  assert.equal(o.batch_state, 'failed');
  assert.equal(probes, 0);
});

test('the tool description names the gone reply', () => {
  const tool = registry.get('batch_failure');
  assert.ok(tool, 'batch_failure is registered');
  assert.match(tool.description, /gone/);
});
