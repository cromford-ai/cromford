// BH-10531 item 6 (child BH-10531.5): failoverTick refuses a standby whose
// snapshot age (stream_age_min) is stale, negative or missing, whose report
// age is negative, or whose ping age is negative. A clock that runs ahead or a
// snapshot id that does not parse must never make a box eligible.
//
// failoverTick is driven directly with an in-memory KV and a stubbed fetch
// that speaks the jobs worker's wire shape. The standby:<box> rows are the
// body bin/state-restore.sh --standby POSTs ({of, snapshot, ok}, see
// tests/state-restore-standby-name.bh-10531-test.sh) plus the ts the
// watchdog's /api/standby route stamps. No network: Telegram and the jobs
// worker are routed to local stubs, and an unrouted fetch throws.
import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { standbyKey, failoverKey } from "../src/standby.js";
import { failoverTick } from "../src/failover.js";

const JOBS = "https://jobs.test";
const HOLDER = "box-hub";
const SMALL = "box-small";
const MIN = 60000;
const NOW = Date.parse("2026-09-24T12:30:00Z");

function fakeKv(seed = {}) {
  const m = new Map(Object.entries(seed));
  return {
    m,
    async get(k) { return m.has(k) ? m.get(k) : null; },
    async put(k, v) { m.set(k, v); },
    async delete(k) { m.delete(k); },
    async list({ prefix = "" } = {}) {
      const names = [...m.keys()].filter((k) => k.startsWith(prefix)).sort();
      return { keys: names.map((name) => ({ name })), list_complete: true };
    },
  };
}

const ping = (ageMin) => JSON.stringify({ ts: NOW - ageMin * MIN });
// The shell writer's body {of, snapshot, ok} plus the watchdog's ts.
const report = (over = {}) => {
  const body = { of: HOLDER, snapshot: "20260924T120000Z", ok: true, ...over.body };
  return JSON.stringify({ ts: NOW - (over.reportAgeMin ?? 2) * MIN, ...body });
};

// Dead holder (ping 17 min, lease 11 min unrenewed), fence declared, one standby.
function seed({ standby = report(), standbyPing = ping(1), holderPing = ping(17) } = {}) {
  const s = {
    "cfg:failover": "on",
    "cfg:failover_hub_fence_s": "480",
    [`ping:${HOLDER}`]: holderPing,
    [`ping:${SMALL}`]: standbyPing,
  };
  if (standby !== undefined) s[standbyKey(SMALL)] = standby;
  return s;
}

function json(status, body) {
  return new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
}
const leaseBody = () => ({
  lease: { holder: HOLDER, epoch: 5, updated_at: new Date(NOW - 11 * MIN).toISOString() },
  as_of: new Date(NOW).toISOString(),
});

let calls;
let realFetch;
beforeEach(() => {
  calls = [];
  realFetch = globalThis.fetch;
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    const call = { url: u, body: init.body ? JSON.parse(init.body) : undefined };
    calls.push(call);
    if (u.startsWith("https://api.telegram.org/")) return json(200, { ok: true });
    if (u === `${JOBS}/api/hub/lease`) return json(200, leaseBody());
    if (u === `${JOBS}/api/hub/promote`) {
      const lb = leaseBody();
      return json(200, { ok: true, lease: { ...lb.lease, holder: call.body.target, epoch: 6 }, promoted: true });
    }
    throw new Error(`unrouted fetch ${u}`);
  };
});
afterEach(() => { globalThis.fetch = realFetch; });

const envOf = (kv) => ({ KV: kv, JOBS_URL: JOBS, HARNESS_SECRET: "s3cret", TELEGRAM_BOT_TOKEN: "tok", TELEGRAM_CHAT_ID: "1" });
const promotes = () => calls.filter((c) => c.url === `${JOBS}/api/hub/promote`);
const pages = () => calls.filter((c) => c.url.startsWith("https://api.telegram.org/")).map((c) => c.body.text);

async function run(opts) {
  const kv = fakeKv(seed(opts));
  await failoverTick(envOf(kv), NOW);
  return kv;
}

function assertNoPromote(kv, label) {
  assert.equal(promotes().length, 0, `${label}: promoted`);
  assert.equal(kv.m.has(failoverKey(5)), false, `${label}: wrote a failover marker`);
  const p = pages();
  assert.equal(p.length, 1, `${label}: want one page, got ${JSON.stringify(p)}`);
  assert.match(p[0], /HUB FAILOVER not possible: no eligible standby/, label);
}

test("fresh report + fresh stream age (30 min) → fails over to the one standby", async () => {
  const kv = await run();
  assert.equal(promotes().length, 1);
  assert.equal(promotes()[0].body.target, SMALL);
  assert.equal(JSON.parse(kv.m.get(failoverKey(5))).result, "promoted");
});

test("stream age exactly STANDBY_REPORT_MAX_MIN (45 min) is still in range → fails over", async () => {
  await run({ standby: report({ body: { snapshot: "20260924T114500Z" } }) });
  assert.equal(promotes().length, 1);
});

test("stale stream age (46 min) → no failover", async () => {
  assertNoPromote(await run({ standby: report({ body: { snapshot: "20260924T114400Z" } }) }), "stale");
});

test("negative stream age (snapshot 30 min in the future) → no failover", async () => {
  assertNoPromote(await run({ standby: report({ body: { snapshot: "20260924T130000Z" } }) }), "negative");
});

test("missing or unparseable stream age (no snapshot, empty, garbage, month 13) → no failover", async () => {
  for (const snapshot of [undefined, "", "not-a-stamp", "20261324T120000Z"]) {
    calls.length = 0;
    // undefined is dropped by JSON.stringify: the row has no snapshot at all.
    assertNoPromote(await run({ standby: report({ body: { snapshot } }) }), `snapshot=${JSON.stringify(snapshot)}`);
  }
});

test("NaN stream age: a non-string snapshot (number, null) → no failover", async () => {
  for (const snapshot of [20260924120000, null, Number.NaN]) {
    calls.length = 0;
    assertNoPromote(await run({ standby: report({ body: { snapshot } }) }), `snapshot=${String(snapshot)}`);
  }
});

test("negative report age (ts 5 min in the future) → no failover", async () => {
  assertNoPromote(await run({ standby: report({ reportAgeMin: -5 }) }), "report age");
});

test("negative standby ping age (ping 5 min in the future) → no failover", async () => {
  assertNoPromote(await run({ standbyPing: ping(-5) }), "standby ping");
});

test("negative holder ping age (holder ping in the future) → no failover, no page", async () => {
  await run({ holderPing: ping(-30) });
  assert.equal(promotes().length, 0);
  assert.equal(pages().length, 0);
});
