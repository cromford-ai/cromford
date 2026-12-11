// BH-10531 item 7: the watchdog writes its damping key `alerted:<key>` only
// after Telegram answered 2xx. Before this, maybeAlert wrote the key and then
// called tg(), so a Telegram outage swallowed the page for a full REALERT_MIN
// window and remembered it as sent. clearAlert deleted the key before the
// recovery notice, so a failed recovery was lost too. The hub-lanes medic wake
// damps on its own key, `alerted:hub-lanes-medic`, so a Telegram outage does
// not queue one medic per tick.
//
// Driven through the worker's real exported fetch/scheduled with an in-memory
// KV and a Telegram fetch stub. 0 network calls: the stub answers every URL.
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import worker from "../src/index.js";

const SECRET = "sec-bh10531";
const HUB = "box-hub";
const BOX = "box-small";
const NOW = Date.now(); // determinism: ok — scheduled() reads the real clock; every stamp below is an offset off this single anchor
let posts;
let tgMode; // "ok" | "500" | "throw"
let env;

function fakeKV() {
  const m = new Map();
  return {
    m,
    async get(k) { return m.has(k) ? m.get(k) : null; },
    async put(k, v) { m.set(k, v); },
    async delete(k) { m.delete(k); },
    async list({ prefix = "" } = {}) { return { keys: [...m.keys()].filter((k) => k.startsWith(prefix)).map((name) => ({ name })) }; },
  };
}

beforeEach(() => {
  posts = [];
  tgMode = "ok";
  globalThis.fetch = async (url, init) => {
    if (String(url).startsWith("https://api.telegram.org/")) {
      posts.push(JSON.parse(init.body).text);
      if (tgMode === "throw") throw new Error("network down");
      return new Response(tgMode === "500" ? "err" : "ok", { status: tgMode === "500" ? 500 : 200 });
    }
    return new Response("not stubbed", { status: 404 });
  };
  env = { KV: fakeKV(), HARNESS_SECRET: SECRET, TELEGRAM_BOT_TOKEN: "t", TELEGRAM_CHAT_ID: "c" };
});

// A ping from a name outside boxes.json goes through maybeAlert(`unknown:<name>`).
const unknownPing = (name) =>
  worker.fetch(new Request(`https://wd.invalid/api/ping/${name}?s=${SECRET}`, { method: "POST", body: "{}" }), env);
const tick = () => worker.scheduled({}, env);
const setPing = (box, ageMin) => env.KV.put(`ping:${box}`, JSON.stringify({ ts: NOW - ageMin * 60000, metrics: null }));

for (const mode of ["500", "throw"]) {
  test(`maybeAlert: Telegram ${mode} writes no alerted key and the next call sends again`, async () => {
    const name = `bw-unknown-${mode}-a1`;
    tgMode = mode;
    await unknownPing(name);
    assert.equal(posts.length, 1, "the first call tries Telegram");
    assert.equal(env.KV.m.has(`alerted:unknown:${name}`), false, "a failed send must not write the damping key");
    await unknownPing(name);
    assert.equal(posts.length, 2, "the next call must send again, not be damped");
    tgMode = "ok";
    await unknownPing(name);
    assert.equal(posts.length, 3);
    assert.ok(env.KV.m.has(`alerted:unknown:${name}`), "a 2xx writes the key");
  });
}

test("maybeAlert: Telegram 200 writes the key and the next call is damped", async () => {
  const name = "bw-unknown-ok-b2";
  await unknownPing(name);
  assert.equal(posts.length, 1);
  assert.ok(env.KV.m.has(`alerted:unknown:${name}`));
  await unknownPing(name);
  assert.equal(posts.length, 1, "inside REALERT_MIN the second call is damped");
});

test("clearAlert: a recovery notice that gets 500 keeps the key, a 2xx deletes it", async () => {
  await setPing(BOX, 30);
  await tick();
  assert.ok(env.KV.m.has(`alerted:ping:${BOX}`), "stale box alerted");
  const before = posts.length;

  await setPing(BOX, 0);
  tgMode = "500";
  await tick();
  assert.equal(posts.length, before + 1, "the recovery notice was tried");
  assert.match(posts.at(-1), /pinging again/);
  assert.ok(env.KV.m.has(`alerted:ping:${BOX}`), "a failed recovery notice must keep the key");

  tgMode = "ok";
  await tick();
  assert.equal(posts.length, before + 2, "the recovery notice is retried next tick");
  assert.equal(env.KV.m.has(`alerted:ping:${BOX}`), false, "a landed recovery deletes the key");
});

test("hub-lanes: two stale ticks with Telegram 500 queue exactly 1 medic and keep no hub-lanes key", async () => {
  tgMode = "500";
  await setPing(HUB, 0);
  await env.KV.put("status:fleet", JSON.stringify({ ts: NOW - 120 * 60000, body: "{}" }));
  await tick();
  await tick();
  const medics = [...env.KV.m.keys()].filter((k) => /^cmd:.*-medic$/.test(k));
  assert.equal(medics.length, 1, `expected exactly 1 medic, got ${JSON.stringify(medics)}`);
  assert.ok(env.KV.m.has("alerted:hub-lanes-medic"), "the medic wake damps on its own key");
  assert.equal(env.KV.m.has("alerted:hub-lanes"), false, "a failed page writes no hub-lanes key");
  assert.equal(posts.filter((t) => /pushed no fleet status/.test(t)).length, 2, "the page is retried each tick");

  // Status flows again: the medic key is cleared so the next outage wakes the medic.
  tgMode = "ok";
  await env.KV.put("status:fleet", JSON.stringify({ ts: NOW, body: "{}" }));
  await tick();
  assert.equal(env.KV.m.has("alerted:hub-lanes-medic"), false);
});
