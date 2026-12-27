// harness-jobs — outgoing webhooks of the hosted board (BH-8923).
//
// The SQL of every hot read and write is a named constant here, so the routes
// and test/hosted-board-webhooks-explain.bh-8923.test.js run the same strings.
// Tables and indexes: schema.d/*-bh-8923-hosted-board-webhooks.sql.
// Doc: docs/HOSTED-BOARD-WEBHOOKS.md.

import { hmacSha256Hex } from "./core.js";

// The due scan of a drain: pending rows whose next_at has come, oldest first,
// each with its live subscription (a revoked hook's rows are not sent).
// ?1 now, ?2 hosted_board.webhook_drain_max. idx_hosted_board_deliveries_due.
export const DUE_SQL =
  "SELECT d.id, d.project, d.webhook_id, d.kind, d.payload, d.attempts, d.next_at, w.url, w.secret " +
  "FROM hosted_board_deliveries d JOIN hosted_board_webhooks w ON w.id = d.webhook_id AND w.revoked_at IS NULL " +
  "WHERE d.status = 'pending' AND d.next_at <= ?1 ORDER BY d.next_at LIMIT ?2";

// The dead rows whose alert the lane has not confirmed yet, oldest first. A
// lost answer therefore loses no alert: the next drain lists the row again.
// ?1 hosted_board.webhook_drain_max. idx_hosted_board_deliveries_dead.
export const DEAD_SQL =
  "SELECT d.id, d.project, d.webhook_id, d.attempts, w.url " +
  "FROM hosted_board_deliveries d LEFT JOIN hosted_board_webhooks w ON w.id = d.webhook_id " +
  "WHERE d.status = 'dead' AND d.alerted_at IS NULL ORDER BY d.done_at LIMIT ?1";

// The lane's confirm: the alert of these dead rows is written. ?1 now, ?2 a
// JSON array of delivery ids. The PK.
export const DEAD_ALERTED_SQL =
  "UPDATE hosted_board_deliveries SET alerted_at = ?1 " +
  "WHERE id IN (SELECT value FROM json_each(?2)) AND status = 'dead' AND alerted_at IS NULL";

// The delivery list of one subscription, newest first. ?1 webhook id,
// ?2 limit (capped at hosted_board.deliveries_list_max).
// idx_hosted_board_deliveries_webhook, read backwards.
export const DELIVERIES_LIST_SQL =
  "SELECT id, kind, status, attempts, next_at, last_status, created_at FROM hosted_board_deliveries " +
  "WHERE webhook_id = ?1 ORDER BY created_at DESC LIMIT ?2";

// Revoke cancels the pending rows of the hook. ?1 webhook id, ?2 now.
// idx_hosted_board_deliveries_webhook.
export const CANCEL_PENDING_SQL =
  "UPDATE hosted_board_deliveries SET status = 'cancelled', updated_at = ?2 " +
  "WHERE webhook_id = ?1 AND status = 'pending'";

// The subscription list of a project, no secret: every live row, oldest first,
// then the newest revoked rows. Two reads, so revoked rows (kept forever) never
// push a live one out. The live read has no LIMIT: the add's per-project cap
// bounds it, and a cap lowered later must not hide a hook that still sends.
// ?1 project. idx_hosted_board_webhooks_project.
export const WEBHOOKS_LIVE_LIST_SQL =
  "SELECT id, url, events, created_at, revoked_at FROM hosted_board_webhooks " +
  "WHERE project = ?1 AND revoked_at IS NULL ORDER BY created_at";
// ?1 project, ?2 hosted_board.webhooks_per_project_max.
// idx_hosted_board_webhooks_project, read backwards.
export const WEBHOOKS_REVOKED_LIST_SQL =
  "SELECT id, url, events, created_at, revoked_at FROM hosted_board_webhooks " +
  "WHERE project = ?1 AND revoked_at IS NOT NULL ORDER BY revoked_at DESC LIMIT ?2";

// Live subscriptions of a project, for the per-project cap. ?1 project.
// idx_hosted_board_webhooks_project.
export const WEBHOOKS_LIVE_COUNT_SQL =
  "SELECT COUNT(*) AS n FROM hosted_board_webhooks WHERE project = ?1 AND revoked_at IS NULL";

// The fan-out: one pending delivery per live subscription of the project
// whose event filter matches the event row just written. It runs in the same
// batch as the write and MUST directly follow the event INSERT, because it
// reads that row by last_insert_rowid(). INSERT OR IGNORE on the id
// '<webhook id>:<event id>' makes a replay one row. ?1 project, ?2 now.
// The event by its PK, the hooks by idx_hosted_board_webhooks_project, the
// ticket by its PK.
export const FANOUT_SQL =
  "INSERT OR IGNORE INTO hosted_board_deliveries " +
  "(id, project, webhook_id, event_id, kind, payload, status, attempts, next_at, created_at, updated_at) " +
  "SELECT w.id || ':' || e.id, e.project, w.id, e.id, e.kind, " +
  "json_object('id', w.id || ':' || e.id, 'event', e.kind, 'project', e.project, 'ticketId', e.ticket_id, " +
  "'ticketKey', k.key, 'at', e.at, 'data', json(COALESCE(e.payload, '{}'))), " +
  "'pending', 0, ?2, ?2, ?2 " +
  "FROM hosted_board_events e " +
  "JOIN hosted_board_webhooks w ON w.project = e.project AND w.revoked_at IS NULL " +
  "LEFT JOIN hosted_board_tickets k ON k.id = e.ticket_id AND k.project = e.project " +
  "WHERE e.id = last_insert_rowid() AND e.project = ?1 " +
  "AND (w.events = '[\"*\"]' OR EXISTS (SELECT 1 FROM json_each(w.events) j WHERE j.value = e.kind))";

// ── knobs ───────────────────────────────────────────────────────────────────
// Each fallback is the seed of its settings row (schema.d/*-bh-8923-*.sql).
export const WEBHOOK_KNOB_DEFAULTS = {
  "hosted_board.webhook_max_retries": 5,        // row hosted_board.webhook_max_retries
  "hosted_board.webhook_backoff_base_s": 60,    // row hosted_board.webhook_backoff_base_s
  "hosted_board.webhook_backoff_factor": 4,     // row hosted_board.webhook_backoff_factor
  "hosted_board.webhook_timeout_ms": 10000,     // row hosted_board.webhook_timeout_ms
  "hosted_board.webhook_error_max_chars": 200,  // row hosted_board.webhook_error_max_chars
  "hosted_board.webhook_drain_max": 50,         // row hosted_board.webhook_drain_max
  "hosted_board.webhook_claim_s": 120,          // row hosted_board.webhook_claim_s
  "hosted_board.webhook_send_parallel": 6,      // row hosted_board.webhook_send_parallel
  "hosted_board.webhooks_per_project_max": 20,  // row hosted_board.webhooks_per_project_max
  "hosted_board.webhook_url_max_chars": 2000,   // row hosted_board.webhook_url_max_chars
  "hosted_board.deliveries_list_max": 100,      // row hosted_board.deliveries_list_max
  "hosted_board.pr_link_keys_max": 10,          // row hosted_board.pr_link_keys_max
};
const WEBHOOK_KNOB_KEYS = Object.keys(WEBHOOK_KNOB_DEFAULTS);
const WEBHOOK_KNOBS_SQL = `SELECT key, value FROM settings WHERE key IN (${WEBHOOK_KNOB_KEYS.map((_, i) => `?${i + 1}`).join(",")})`;

// ONE settings read of the twelve rows. A value that is not an integer >= 1 is
// the fallback above.
export async function webhookKnobs(env) {
  const rows = (await env.DB.prepare(WEBHOOK_KNOBS_SQL).bind(...WEBHOOK_KNOB_KEYS).all()).results || [];
  const out = { ...WEBHOOK_KNOB_DEFAULTS };
  for (const r of rows) {
    const v = String(r.value ?? "").trim();
    if (/^\d+$/.test(v) && Number(v) >= 1) out[r.key] = Number(v);
  }
  return {
    maxRetries: out["hosted_board.webhook_max_retries"],
    backoffBaseS: out["hosted_board.webhook_backoff_base_s"],
    backoffFactor: out["hosted_board.webhook_backoff_factor"],
    timeoutMs: out["hosted_board.webhook_timeout_ms"],
    errorMaxChars: out["hosted_board.webhook_error_max_chars"],
    drainMax: out["hosted_board.webhook_drain_max"],
    claimS: out["hosted_board.webhook_claim_s"],
    sendParallel: out["hosted_board.webhook_send_parallel"],
    hooksPerProjectMax: out["hosted_board.webhooks_per_project_max"],
    urlMaxChars: out["hosted_board.webhook_url_max_chars"],
    deliveriesListMax: out["hosted_board.deliveries_list_max"],
    prLinkKeysMax: out["hosted_board.pr_link_keys_max"],
  };
}

// ── pure helpers ────────────────────────────────────────────────────────────
// Seconds before retry n (n >= 1): base x factor^(n-1). 60, 240, 960, 3840,
// 15360 with the seeded rows.
export function backoffS(n, k) {
  return k.backoffBaseS * k.backoffFactor ** (n - 1);
}

const addS = (t, s) => new Date(Date.parse(t) + s * 1000).toISOString().replace(/\.\d{3}Z$/, "Z");

// The X-Hosted-Board-Signature value: "sha256=" + hex HMAC-SHA256 with the
// subscription secret over "<timestamp>.<delivery id>.<raw body>".
// docs/HOSTED-BOARD-WEBHOOKS.md gives the receiver's verify recipe.
export async function signDelivery(secret, ts, id, raw) {
  return `sha256=${await hmacSha256Hex(secret, `${ts}.${id}.${raw}`)}`;
}

// The fan-out statement of one hosted-board write. The caller puts it in the
// write's batch DIRECTLY after the event INSERT (FANOUT_SQL reads that row by
// last_insert_rowid()).
export function fanOutStmt(env, project, t) {
  return env.DB.prepare(FANOUT_SQL).bind(project, t);
}

// ── send ────────────────────────────────────────────────────────────────────
// One signed POST of a delivery row ({id, kind, payload, url, secret}) at
// time t. The only outbound call of this module: `fetchImpl` is the seam
// (tests pass a fake receiver; default the global fetch). redirect 'manual',
// so a 3xx is a failure, not a follow. Never throws.
// -> { ok, status (null on a network error or timeout), error (<= errorMaxChars) }
export async function sendOne(row, t, { fetchImpl, timeoutMs, errorMaxChars }) {
  const ts = String(Math.floor(Date.parse(t) / 1000));
  const raw = String(row.payload);
  try {
    const init = {
      method: "POST",
      redirect: "manual",
      signal: AbortSignal.timeout(timeoutMs),
      headers: {
        "content-type": "application/json",
        "user-agent": "harness-hosted-board-webhooks",
        "x-hosted-board-delivery": row.id,
        "x-hosted-board-event": row.kind,
        "x-hosted-board-timestamp": ts,
        "x-hosted-board-signature": await signDelivery(row.secret, ts, row.id, raw),
      },
      body: raw,
    };
    const res = fetchImpl ? await fetchImpl(row.url, init) : await fetch(row.url, init);
    try { await res.body?.cancel(); } catch { /* the body is not read */ }
    const ok = res.status >= 200 && res.status <= 299;
    return { ok, status: res.status, error: ok ? null : `HTTP ${res.status}` };
  } catch (e) {
    const msg = `${(e && e.name) || "Error"}: ${(e && e.message) || String(e)}`;
    return { ok: false, status: null, error: msg.slice(0, errorMaxChars) };
  }
}

const hostOf = (url) => {
  try { return new URL(url).host; } catch { return ""; }
};

// ── drain ───────────────────────────────────────────────────────────────────
// One drain at time t, as POST /api/hosted-board-webhooks/drain runs it every
// minute. Statements: knobs 1 + due 1 + dead list 1; when a row is due, also
// one claim batch and one result batch per wave.
//  1. due: at most webhook_drain_max pending rows whose next_at has come, each
//     with its live subscription (DUE_SQL).
//  2. claim: per row, move next_at to t + webhook_claim_s only if it still
//     holds the value read. A row whose UPDATE changed 0 rows belongs to
//     another drain and is not sent. A send that never returns is sent again
//     after the lease (at least once; receivers dedupe on the delivery id).
//  3. send the claimed rows in waves of webhook_send_parallel (sendOne), so a
//     send's timeout starts when the send can start: a Worker holds only a few
//     outbound connections at once, and a queued send would use up its timeout
//     behind slow receivers. A wave starts only if it can end inside the lease;
//     the rows left over are due again when the lease ends.
//  4. result, after each wave, so a slow receiver delays no earlier result: a 2xx is `delivered`; else attempts+1, and `dead` when that was
//     attempt webhook_max_retries + 1, else next_at = t + backoffS(attempts+1).
//     Each UPDATE holds the lease value, so a late answer of a drain whose
//     lease ran out writes nothing. Counts are of UPDATEs that changed 1 row.
//  5. dead: every dead row whose alert is not confirmed (DEAD_SQL), of this
//     drain or of an earlier one whose answer was lost. The lane confirms with
//     POST /api/hosted-board-webhooks/dead-alerted (confirmDeadAlerts).
// -> { due, claimed, delivered, retried, dead: [{id, project, webhookId, host, attempts}] }
export async function drainDue(env, t, { fetchImpl } = {}) {
  const k = await webhookKnobs(env);
  const due = (await env.DB.prepare(DUE_SQL).bind(t, k.drainMax).all()).results || [];
  const out = { due: due.length, claimed: 0, delivered: 0, retried: 0, dead: [] };
  if (due.length) await sendDue(env, t, k, due, out, fetchImpl);
  const dead = (await env.DB.prepare(DEAD_SQL).bind(k.drainMax).all()).results || [];
  out.dead = dead.map((d) => ({ id: d.id, project: d.project, webhookId: d.webhook_id, host: hostOf(d.url), attempts: Number(d.attempts) }));
  return out;
}

// The lane wrote the alert of these dead deliveries. -> rows confirmed.
export async function confirmDeadAlerts(env, t, ids) {
  const r = await env.DB.prepare(DEAD_ALERTED_SQL).bind(t, JSON.stringify(ids)).run();
  return Number(r?.meta?.changes) || 0;
}

// Steps 2 to 4 of drainDue; adds to the counts of `out`.
async function sendDue(env, t, k, due, out, fetchImpl) {
  const startMs = Date.now();
  const lease = addS(t, k.claimS);
  const claims = await env.DB.batch(due.map((d) => env.DB.prepare(
    "UPDATE hosted_board_deliveries SET next_at = ?1, updated_at = ?2 WHERE id = ?3 AND status = 'pending' AND next_at = ?4",
  ).bind(lease, t, d.id, d.next_at)));
  const mine = due.filter((_, i) => Number(claims[i]?.meta?.changes) === 1);
  out.claimed = mine.length;
  for (let i = 0; i < mine.length; i += k.sendParallel) {
    if (i > 0 && Date.now() - startMs + k.timeoutMs > k.claimS * 1000) break;
    await sendWave(env, t, k, lease, mine.slice(i, i + k.sendParallel), out, fetchImpl);
  }
}

async function sendWave(env, t, k, lease, mine, out, fetchImpl) {
  const sent = await Promise.all(mine.map((d) => sendOne(d, t, { fetchImpl, timeoutMs: k.timeoutMs, errorMaxChars: k.errorMaxChars })));
  const plan = mine.map((d, i) => {
    const r = sent[i];
    const attempts = Number(d.attempts) + 1;
    if (r.ok) {
      return { kind: "delivered", stmt: env.DB.prepare(
        "UPDATE hosted_board_deliveries SET status = 'delivered', attempts = ?1, last_status = ?2, last_error = NULL, " +
        "done_at = ?3, updated_at = ?3 WHERE id = ?4 AND status = 'pending' AND next_at = ?5",
      ).bind(attempts, r.status, t, d.id, lease) };
    }
    if (attempts > k.maxRetries) {
      return { kind: "dead", stmt: env.DB.prepare(
        "UPDATE hosted_board_deliveries SET status = 'dead', attempts = ?1, last_status = ?2, last_error = ?3, " +
        "done_at = ?4, updated_at = ?4 WHERE id = ?5 AND status = 'pending' AND next_at = ?6",
      ).bind(attempts, r.status, r.error, t, d.id, lease) };
    }
    return { kind: "retried", stmt: env.DB.prepare(
      "UPDATE hosted_board_deliveries SET attempts = ?1, last_status = ?2, last_error = ?3, next_at = ?4, updated_at = ?5 " +
      "WHERE id = ?6 AND status = 'pending' AND next_at = ?7",
    ).bind(attempts, r.status, r.error, addS(t, backoffS(attempts, k)), t, d.id, lease) };
  });
  const results = await env.DB.batch(plan.map((p) => p.stmt));
  plan.forEach((p, i) => {
    if (Number(results[i]?.meta?.changes) === 1 && p.kind !== "dead") out[p.kind]++;
  });
}
