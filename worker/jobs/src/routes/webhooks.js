// webhooks routes — the three routes the bearer does not open.
//
// Moved out of the one flat `if (path === … && req.method === …)` chain in
// src/index.js by BH-1195, verbatim. BH-4079 added the Jira and Linear routes
// and moved GitHub's INSERT into recordWake, which keeps every status code and
// response key GitHub answered and adds `vendor` plus per-delivery dedupe on
// X-GitHub-Delivery. BH-5667 runs the merge-queue intake (Mergify batch
// drafts) in the github receiver's batch. src/index.js holds the ordered table
// that decides which of these runs.

import { json } from "../lib/http.js";
import {
  WAKE_REPO_RE, hmacSha256Hex, hexEqual, ensureColumns,
} from "../lib/core.js";
import { githubWakeOf } from "../lib/wake-of-repository.js";
import { wakeOfCache, recordCacheWake } from "../lib/wake-of-cache.js";
import {
  deliveryIdOf, verifyJira, verifyLinear, linearFresh, jiraKeyOf, linearKeyOf,
  keyPrefix, jiraWakeOf, linearWakeOf, readWebhookConfig, trackerPreCheck,
} from "../lib/tracker-webhooks.js";
import { mapMergeQueueDelivery } from "../lib/merge-queue-intake.js";
import { recordGithubGate } from "../lib/pr-gate-intake.js";
import { recordHostedBoardPrLinks } from "../lib/hosted-board-pr-link.js";
import { recordPrRecord, prRecordStmts, prCloseAfterWake } from "../lib/pr-record-intake.js";
import { recordIssueRecord, issueRecordStmts } from "../lib/issue-record-intake.js";
import {
  bodyCapOf, readCappedBody, receiverKnobs, selfSenderOf, selfAppOf, deadLetterStmt,
} from "../lib/webhook-receiver.js";

// recordWake — the one write every receiver makes (BH-4079). With a delivery
// id, the delivery row and the wake row go in ONE env.DB.batch (one D1
// transaction): the wake INSERT only runs `WHERE changes() = 1`, i.e. when the
// delivery row was new, so a vendor redelivery in a later minute is a duplicate
// and "delivery recorded, no wake" can never commit. A throw is the caller's
// 500, and nothing was committed for the retry to trip on. Without a delivery
// id it is the pre-BH-4079 single INSERT: minute dedupe only.
// After a commit, a bounded best-effort prune of delivery ids older than keepS.
// BH-5667: `extra` is the merge-queue intake's statements, run in the SAME
// batch after the wake row (the `changes() = 1` guard still reads the delivery
// row, because it runs right after it). Jira and Linear pass none, and with
// none every path below is the one it was. `queueRows` counts the rows they
// changed.
// BH-9934: `claim` and `records` (GitHub only). The delivery row is written
// with the claim, and the PR record statements (lib/pr-record-intake.js
// prRecordStmts, each guarded on that claim) run LAST in the same batch, so
// the record and its wake commit together and a duplicate delivery writes no
// record. `queueRows` counts the `extra` slice only.
async function recordWake(env, t, { vendor, deliveryId, repo, kind, key, ev, keepS, extra = [], claim = null, records = [] }) {
  const minute = t.slice(0, 16) + ":00Z";
  const wakeSql = (guard) => `INSERT INTO wakes (repo, kind, key, event, minute, at)
         ${guard ? "SELECT ?1,?2,?3,?4,?5,?6 WHERE changes() = 1" : "VALUES (?1,?2,?3,?4,?5,?6)"}
         ON CONFLICT(repo, kind, key, minute) DO NOTHING`;
  let duplicate, pruned, queueRows = 0;
  if (deliveryId) {
    const [d, w, ...rest] = await env.DB.batch([
      deliveryStmt(env, vendor, deliveryId, t, claim),
      env.DB.prepare(wakeSql(true)).bind(repo, kind, key, ev, minute, t),
      ...extra,
      ...records,
    ]);
    duplicate = changesOf(d) === 0 || changesOf(w) === 0;
    queueRows = rest.slice(0, extra.length).reduce((n, r) => n + changesOf(r), 0);
    pruned = await pruneDeliveries(env, t, keepS);
  } else if (extra.length) {
    const [w, ...q] = await env.DB.batch([env.DB.prepare(wakeSql(false)).bind(repo, kind, key, ev, minute, t), ...extra]);
    duplicate = changesOf(w) === 0;
    queueRows = q.reduce((n, r) => n + changesOf(r), 0);
  } else {
    const ins = await env.DB.prepare(wakeSql(false)).bind(repo, kind, key, ev, minute, t).run();
    duplicate = ((ins.meta && ins.meta.changes) || 0) === 0;
  }
  const out = {
    ok: true, vendor, wake: { repo, kind, key, event: ev, minute, at: t },
    duplicate, as_of: t,
  };
  if (queueRows > 0) out.queue = { rows: queueRows };
  if (pruned === false) out.pruned = false;
  return out;
}

// The wake row's event: `<event>.<action>` when the action is a plain word.
const eventOf = (event, payload) => {
  const action = String((payload && typeof payload === "object" && payload.action) || "");
  return /^[a-z_]{1,32}$/.test(action) ? `${event}.${action}` : event;
};

const changesOf = (r) => (r && r.meta && r.meta.changes) || 0;
// BH-9934: with a claim the new row stores it (the record statements' guard);
// without one (Jira, Linear, the queue-only path) the SQL is unchanged.
const deliveryStmt = (env, vendor, deliveryId, t, claim = null) => (claim
  ? env.DB.prepare(`INSERT OR IGNORE INTO webhook_deliveries (vendor, delivery_id, at, claim) VALUES (?1,?2,?3,?4)`)
    .bind(vendor, deliveryId, t, claim)
  : env.DB.prepare(`INSERT OR IGNORE INTO webhook_deliveries (vendor, delivery_id, at) VALUES (?1,?2,?3)`)
    .bind(vendor, deliveryId, t));

// A bounded best-effort prune of delivery ids older than keepS, after a commit.
async function pruneDeliveries(env, t, keepS) {
  const cutoff = new Date(Date.parse(t) - keepS * 1000).toISOString().replace(/\.\d{3}Z$/, "Z");
  try {
    await env.DB.prepare(
      `DELETE FROM webhook_deliveries WHERE rowid IN
         (SELECT rowid FROM webhook_deliveries WHERE at < ?1 ORDER BY at LIMIT 100)`
    ).bind(cutoff).run();
    return true;
  } catch { return false; }
}

// BH-5667: a merge-queue delivery that wakes nothing (a check_run.created on a
// batch draft). The delivery row and the queue rows go in ONE batch, delivery
// first, so a throw commits neither and GitHub's redelivery finds no
// "already seen" row. `queue.rows` is the rows the statements changed: 0 on a
// replay of what is already stored.
async function recordQueueRows(env, t, { deliveryId, stmts, keepS }) {
  let duplicate = false, rows, pruned;
  if (deliveryId) {
    const [d, ...q] = await env.DB.batch([deliveryStmt(env, "github", deliveryId, t), ...stmts]);
    duplicate = changesOf(d) === 0;
    rows = q.reduce((n, r) => n + changesOf(r), 0);
    pruned = await pruneDeliveries(env, t, keepS);
  } else {
    rows = (await env.DB.batch(stmts)).reduce((n, r) => n + changesOf(r), 0);
  }
  const out = { ok: true, vendor: "github", queue: { rows }, duplicate, as_of: t };
  if (pruned === false) out.pruned = false;
  return out;
}

// The tail both tracker receivers share once a delivery is signed and parsed:
// read the settings rows, route, edge-filter, record.
async function trackerWake(env, t, vendor, payload, headers, key, mapper, fresh) {
  if (!key) return json(202, { ok: true, ignored: "no issue key" });
  const cfg = await readWebhookConfig(env, vendor, keyPrefix(key));
  if (fresh) {
    const stale = fresh(cfg);
    if (stale) return json(stale.status, { error: stale.error });
  }
  const w = mapper(payload, cfg);
  if (w.ignored) return json(202, { ok: true, ignored: w.ignored });
  if (cfg.routeMalformed) return json(202, { ok: true, ignored: "route row malformed" });
  if (!cfg.repo) return json(202, { ok: true, ignored: "unrouted" });
  try {
    return json(200, await recordWake(env, t, {
      vendor, deliveryId: deliveryIdOf(vendor, headers), repo: cfg.repo,
      kind: "issue", key: w.key, ev: w.event, keepS: cfg.keepS,
    }));
  } catch (e) {
    return json(500, { error: "wake not recorded", detail: String((e && e.message) || e).slice(0, 200) });
  }
}

// Everything the GitHub route does after the signature check. Any throw is
// the caller's dead letter.
async function githubDelivery(env, t, event, raw, deliveryId) {
  let payload = {};
  try { payload = JSON.parse(raw); } catch { payload = {}; }
  const repo = String((payload && payload.repository && payload.repository.full_name) || "");
  if (!WAKE_REPO_RE.test(repo)) return json(202, { ok: true, ignored: "no repository slug" });
  // BH-4954: the PR gate facts this delivery proves (head/draft/closed,
  // hotfix, CI green, a thread HOLD). Before wakeOf on purpose:
  // converted_to_draft and the hotfix label are deliveries wakeOf drops.
  // Keyed on the delivery id, so none means no row. Never throws, and the
  // response below is unchanged either way.
  await recordGithubGate(env, t, event, payload, deliveryId);
  // BH-8923: a `Fixes <KEY>` line for a hosted-board ticket links the PR
  // (comment, event, one wake for the closeout). Before the self-app and
  // no-wake exits, so a PR the fleet's own App opens links too. Once per
  // (PR, action, key) through its own ledger. Never throws; the answer below
  // is unchanged either way.
  await recordHostedBoardPrLinks(env, t, event, payload);
  const w = githubWakeOf(event, payload); // BH-10218: wakeOf + `repository`
  let wakes = Boolean(w && w.key);
  // BH-11227: a watched delivery that wakes no lane writes one `cache` row
  // (lib/wake-of-cache.js) at the two no-wake exits below: after the records,
  // and after the merge-queue batch committed (a dead letter writes none).
  const cw = w ? null : wakeOfCache(event, payload);
  // BH-9934: an echo of the fleet's own App write (HARNESS_SELF_APPS, the
  // pairs in row webhook.github.self_echo_actions) writes the record and no
  // wake. The settings read runs only for a sender in the list.
  let selfApp = "";
  if (wakes && selfSenderOf(env, payload)) {
    selfApp = selfAppOf(env, event, payload, await receiverKnobs(env));
    if (selfApp) wakes = false;
  }
  // BH-8067 C2: the fleet's PR record (pr_records) from the payload. A wake
  // with a delivery id writes it inside the wake batch (BH-9934, below);
  // every other delivery writes it here, as before (check_run.created is a
  // delivery wakeOf drops). Never throws.
  const inBatch = wakes && Boolean(deliveryId);
  if (!inBatch) await recordPrRecord(env, t, event, payload);
  // BH-10199: the issue record (issues, issue_comment, and a PR's issue fields) the same way.
  if (!inBatch) await recordIssueRecord(env, t, event, payload);
  // BH-5667: a Mergify batch draft's rows ride the same batch as the
  // delivery row. null for every other delivery, with no read.
  const mq = (await mapMergeQueueDelivery(env.DB, event, payload, { repo, at: t })) || [];
  // An event nobody owns is ACCEPTED and dropped. 202, not 400: a hook
  // subscribed a little too widely must not show up in GitHub's delivery
  // log as a wall of red, or the one real failure is invisible in it.
  if (!wakes && !mq.length) {
    if (cw) await recordCacheWake(env, t, repo, cw, eventOf(event, payload));
    return json(202, selfApp ? { ok: true, ignored: "self-app", app: selfApp } : { ok: true, ignored: event || "unknown" });
  }
  // Only the retention row matters here; GitHub routes on the slug.
  const keepS = (await readWebhookConfig(env, "github", "")).keepS;
  if (!wakes) {
    const out = await recordQueueRows(env, t, { deliveryId, stmts: mq, keepS });
    if (cw) await recordCacheWake(env, t, repo, cw, eventOf(event, payload));
    return json(200, out);
  }

  const ev = w.event || eventOf(event, payload);
  // BH-9934: the record write rides the wake batch, guarded on this
  // delivery's claim: 20 identical deliveries make 1 record write.
  let claim = null, records = [];
  if (inBatch) {
    await ensureColumns(env, "webhook_deliveries");
    claim = crypto.randomUUID();
    records = await prRecordStmts(env, t, event, payload, { deliveryId, claim });
    records = [...records, ...await issueRecordStmts(env, t, event, payload, { deliveryId, claim })];
  }
  const out = await recordWake(env, t, {
    vendor: "github", deliveryId, repo, kind: w.kind, key: w.key, ev, keepS, extra: mq, claim, records,
  });
  // BH-8732: the PR close hook, after the batch committed. Never throws.
  if (inBatch) await prCloseAfterWake(env, t, event, payload);
  return json(200, out);
}

// The dead letter of a GitHub delivery (BH-9934). No delivery id: a
// `none:<uuid>` id, so the row still counts. 500 only when this write fails.
async function deadLetter(env, t, event, deliveryId, e) {
  const error = String((e && e.message) || e).slice(0, 300);
  const id = deliveryId || `none:${crypto.randomUUID()}`;
  try {
    await ensureColumns(env, "webhook_deliveries");
    await deadLetterStmt(env, id, t, error, event.slice(0, 64)).run();
  } catch (e2) {
    return json(500, { error: "delivery not recorded", detail: error.slice(0, 200),
      dead_letter_error: String((e2 && e2.message) || e2).slice(0, 200) });
  }
  console.warn("[webhooks] github dead letter", id, event, error);
  return json(200, { ok: true, dead_letter: true, delivery_id: id });
}

const parseObj = (raw) => {
  try { const p = JSON.parse(raw); return p && typeof p === "object" && !Array.isArray(p) ? p : null; } catch { return null; }
};

export const routes = [
  // ── POST /webhooks/github — open to the bearer-less vendor, like jira/linear ─
  // It is handled BEFORE the HARNESS_SECRET check on purpose: GitHub cannot
  // send our bearer, so this route carries its own credential (an HMAC over
  // the raw body, keyed on GITHUB_WEBHOOK_SECRET) and everything below stays
  // bearer-only. Nothing here reads `body` — the raw TEXT is what the
  // signature covers, and re-serialising a parsed object would verify a
  // different string than the one that was signed.
  //
  // INERT UNTIL AN OPERATOR ARMS IT. No secret = 503, never "allow": a
  // receiver that accepts unsigned deliveries the moment its secret goes
  // missing is worse than no receiver, because it looks like one.
  [
    "*", "/webhooks/github",
    async ({ req, env, t }) => {
      if (req.method !== "POST") return json(405, { error: "POST only" });
      if (!env.GITHUB_WEBHOOK_SECRET) {
        return json(503, { error: "webhook receiver not configured (GITHUB_WEBHOOK_SECRET unset)" });
      }
      // BH-9934: the body cap BEFORE the HMAC, so an unsigned caller cannot
      // make the worker read or hash an unbounded body. Settings row
      // webhook.github.max_body_bytes, read from memory only (bodyCapOf).
      const cap = bodyCapOf(env);
      const body = await readCappedBody(req, cap);
      if (body.tooLarge) return json(413, { error: "payload too large", cap });
      const raw = body.raw;
      const sig = req.headers.get("x-hub-signature-256") || "";
      const want = "sha256=" + await hmacSha256Hex(env.GITHUB_WEBHOOK_SECRET, raw);
      if (!hexEqual(sig, want)) return json(401, { error: "bad signature" });

      const event = String(req.headers.get("x-github-event") || "").slice(0, 64);
      // GitHub's own "is this hook alive" delivery. A real, signed, correct
      // request that describes nothing — 200 with no row, or the hook shows as
      // failing in the repo settings forever.
      if (event === "ping") return json(200, { ok: true, pong: true });
      const deliveryId = deliveryIdOf("github", req.headers);
      // BH-9934: a throw after the signature check is a DEAD LETTER: one
      // webhook_deliveries row (vendor github:dead) with the id and the error,
      // and 200, so GitHub does not redeliver in a loop. The batch committed
      // nothing, so a manual redelivery runs again. Only a failed dead-letter
      // write is a 500. bin/doorbell-coverage-check.sh alerts on the count.
      try {
        return await githubDelivery(env, t, event, raw, deliveryId);
      } catch (e) {
        return deadLetter(env, t, event, deliveryId, e);
      }
    },
  ],

  // ── POST /webhooks/jira and /webhooks/linear (BH-4079) ──────────────────
  // The same contract as /webhooks/github: inert (503) until the vendor's
  // secret is set, 401 on a bad signature BEFORE any parse or settings read,
  // 405 for anything but POST. A delivery reaches a harness repo only through
  // a `webhook_route.<vendor>.<project|team, lowercased>` settings row holding
  // an owner/repo slug; no row is 202 `unrouted` with no write. The wake is an
  // ordinary kind=issue row keyed on the ticket key, so bin/wake-loop.sh and
  // the triage gate treat it exactly as they treat a GitHub issue wake.
  //
  // BH-10532: the order is 405, then trackerPreCheck with NO body read (503
  // secret unset, 401 signature header missing or the wrong shape), then the
  // capped read (413 over webhook.<vendor>.max_body_bytes, bodyCapOf from
  // memory only), then the unchanged HMAC (401). An unsigned caller cannot make
  // the worker read or hash an unbounded body.
  [
    "*", "/webhooks/jira",
    async ({ req, env, t }) => {
      if (req.method !== "POST") return json(405, { error: "POST only" });
      const pre = trackerPreCheck(env, "jira", req.headers);
      if (pre) return json(pre.status, { error: pre.error });
      const cap = bodyCapOf(env, "jira");
      const body = await readCappedBody(req, cap);
      if (body.tooLarge) return json(413, { error: "payload too large", cap });
      const raw = body.raw;
      const bad = await verifyJira(env, req.headers, raw);
      if (bad) return json(bad.status, { error: bad.error });
      const payload = parseObj(raw);
      if (!payload) return json(202, { ok: true, ignored: "not a JSON object" });
      return trackerWake(env, t, "jira", payload, req.headers, jiraKeyOf(payload), jiraWakeOf, null);
    },
  ],
  [
    "*", "/webhooks/linear",
    async ({ req, env, t }) => {
      if (req.method !== "POST") return json(405, { error: "POST only" });
      const pre = trackerPreCheck(env, "linear", req.headers);
      if (pre) return json(pre.status, { error: pre.error });
      const cap = bodyCapOf(env, "linear");
      const body = await readCappedBody(req, cap);
      if (body.tooLarge) return json(413, { error: "payload too large", cap });
      const raw = body.raw;
      const bad = await verifyLinear(env, req.headers, raw);
      if (bad) return json(bad.status, { error: bad.error });
      const payload = parseObj(raw);
      if (!payload) return json(202, { ok: true, ignored: "not a JSON object" });
      // The replay window is a settings row, so the freshness check runs inside
      // trackerWake right after the one settings read — and before anything is
      // decided or written.
      return trackerWake(env, t, "linear", payload, req.headers, linearKeyOf(payload), linearWakeOf,
        (cfg) => linearFresh(payload, t, cfg.maxAgeS));
    },
  ],
];
