// board-webhooks routes — BH-10421: POST /webhooks/board, the receiver for the
// in-app product boards. An OPEN family (index.js OPEN_ROUTES,
// lib/route-families.js OPEN_FAMILIES): a board app cannot send HARNESS_SECRET,
// so the route carries its own credential, an HMAC over the raw body keyed on
// BOARD_WEBHOOK_SECRET (a wrangler secret). routes/webhooks.js is not changed.
//
// The contract. Headers: X-Board-Signature: sha256=<hex HMAC-SHA256 of
// "<X-Board-Delivery>.<raw body>">, X-Board-Delivery: <id> (a resend carries
// the same id). The delivery id is inside the signature, so a captured body
// cannot be replayed under new delivery ids to pass the dedupe. Body: {board,
// ticket_key, change, sent_at, actor_kind}. The route row
// webhook_route.board.<board> holds the owner/repo the wake goes to.
//
// The checks, each before the next:
//   1. not POST: 405
//   2. BOARD_WEBHOOK_SECRET unset: 503 (inert until armed, never "allow")
//   3. body over bodyCapOf(env) (lib/webhook-receiver.js): 413
//   4. bad signature (over "<delivery>.<raw>"): 401, nothing read or written
//   5. not a JSON object: 202 ignored
//   6. change not created|comment|verdict|status|archive|deps|approval.decided:
//      202 ignored (approval.decided, BH-11645: the client decided an approval
//      request on the board, BH-9887 scope 3)
//   7. bad board or ticket_key: 400 (ticket_key is what bin/wake-loop.sh
//      key_add keeps: no '#', no space)
//   8. ONE settings SELECT: the route row, webhook.board.max_age_s,
//      webhook_delivery_keep_s
//   9. sent_at unparseable or off the worker clock by more than max_age_s: 401
//  10. actor_kind not "human": 202 own output (no harness -> board -> harness loop)
//  11. no route row: 202 unrouted
//  12. X-Board-Delivery missing or malformed: 400
//  13. ONE env.DB.batch: the delivery row (vendor 'board'), then the wake row
//      only WHERE changes() = 1, so a redelivery in any minute writes no second
//      wake and "delivery recorded, no wake" never commits. kind issue (kind
//      client-approval for approval.decided, BH-11645: the hub's wake loop
//      hands it to bin/client-approval-notify.sh and no triage starts), key =
//      ticket_key, event board.<change>. A throw is 500 and commits nothing.
//      Then a bounded prune of old delivery ids (LIMIT 100), as webhooks.js does.

import { json } from "../lib/http.js";
import { WAKE_REPO_RE, hmacSha256Hex, hexEqual } from "../lib/core.js";
import { bodyCapOf, readCappedBody } from "../lib/webhook-receiver.js";

const VENDOR = "board";
const CHANGES = new Set(["created", "comment", "verdict", "status", "archive", "deps", "approval.decided"]);
// The wake kind per change; every change not named here is kind issue.
const KIND_OF = { "approval.decided": "client-approval" };
const BOARD_RE = /^[a-z0-9._-]{1,64}$/;
const TICKET_RE = /^[A-Za-z0-9._-]{1,48}$/;
const DELIVERY_RE = /^[A-Za-z0-9._:-]{1,128}$/;
// Fallbacks only. Rows: webhook.board.max_age_s (schema.d/
// 202611292141-bh-10421-lane-starts.sql) and webhook_delivery_keep_s (the
// tracker receivers' row, lib/tracker-webhooks.js WEBHOOK_DEFAULTS.keepS).
const MAX_AGE_S_DEF = 300;
const KEEP_S_DEF = 604800;
const MAX_AGE_KEY = "webhook.board.max_age_s";
const KEEP_KEY = "webhook_delivery_keep_s";

const changesOf = (r) => (r && r.meta && r.meta.changes) || 0;
const posInt = (v, def) => (v !== undefined && v !== null && /^\d{1,9}$/.test(String(v).trim()) && Number(v) > 0 ? Number(v) : def);
const parseObj = (raw) => {
  try { const p = JSON.parse(raw); return p && typeof p === "object" && !Array.isArray(p) ? p : null; } catch { return null; }
};

// -> {repo, maxAgeS, keepS}. ONE SELECT for every row a delivery needs.
async function readBoardConfig(env, board) {
  const routeRow = `webhook_route.${VENDOR}.${board}`;
  const res = await env.DB.prepare("SELECT key, value FROM settings WHERE key IN (?1, ?2, ?3)")
    .bind(routeRow, MAX_AGE_KEY, KEEP_KEY).all();
  const m = new Map(((res && res.results) || []).map((r) => [r.key, r.value]));
  const route = m.has(routeRow) ? String(m.get(routeRow)).trim() : "";
  return {
    repo: WAKE_REPO_RE.test(route) ? route : null,
    maxAgeS: posInt(m.get(MAX_AGE_KEY), MAX_AGE_S_DEF),
    keepS: posInt(m.get(KEEP_KEY), KEEP_S_DEF),
  };
}

// The same bounded best-effort prune as routes/webhooks.js pruneDeliveries.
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

export const routes = [
  [
    "*", "/webhooks/board",
    async ({ req, env, t }) => {
      if (req.method !== "POST") return json(405, { error: "POST only" });
      if (!env.BOARD_WEBHOOK_SECRET) {
        return json(503, { error: "webhook receiver not configured (BOARD_WEBHOOK_SECRET unset)" });
      }
      const cap = bodyCapOf(env);
      const body = await readCappedBody(req, cap);
      if (body.tooLarge) return json(413, { error: "payload too large", cap });
      const raw = body.raw;
      const sig = req.headers.get("x-board-signature") || "";
      const deliveryId = String(req.headers.get("x-board-delivery") || "").trim();
      const want = "sha256=" + await hmacSha256Hex(env.BOARD_WEBHOOK_SECRET, deliveryId + "." + raw);
      if (!hexEqual(sig, want)) return json(401, { error: "bad signature" });

      const p = parseObj(raw);
      if (!p) return json(202, { ok: true, ignored: "not a JSON object" });
      if (!CHANGES.has(p.change)) return json(202, { ok: true, ignored: "change" });
      if (typeof p.board !== "string" || !BOARD_RE.test(p.board)) return json(400, { error: "board" });
      if (typeof p.ticket_key !== "string" || !TICKET_RE.test(p.ticket_key)) return json(400, { error: "ticket_key" });

      let cfg;
      try { cfg = await readBoardConfig(env, p.board); } catch (e) {
        return json(503, { error: "settings unavailable", detail: String((e && e.message) || e).slice(0, 200) });
      }
      const sent = typeof p.sent_at === "string" ? Date.parse(p.sent_at) : NaN;
      if (!Number.isFinite(sent) || Math.abs(Date.parse(t) - sent) > cfg.maxAgeS * 1000) {
        return json(401, { error: "stale or missing sent_at" });
      }
      if (p.actor_kind !== "human") return json(202, { ok: true, ignored: "own output" });
      if (!cfg.repo) return json(202, { ok: true, ignored: "unrouted" });
      if (!DELIVERY_RE.test(deliveryId)) return json(400, { error: "x-board-delivery" });

      const minute = t.slice(0, 16) + ":00Z";
      const ev = `board.${p.change}`;
      const kind = KIND_OF[p.change] || "issue";
      let d, w;
      try {
        [d, w] = await env.DB.batch([
          env.DB.prepare("INSERT OR IGNORE INTO webhook_deliveries (vendor, delivery_id, at) VALUES (?1, ?2, ?3)")
            .bind(VENDOR, deliveryId, t),
          env.DB.prepare(`INSERT INTO wakes (repo, kind, key, event, minute, at)
             SELECT ?1, ?6, ?2, ?3, ?4, ?5 WHERE changes() = 1
             ON CONFLICT(repo, kind, key, minute) DO NOTHING`)
            .bind(cfg.repo, p.ticket_key, ev, minute, t, kind),
        ]);
      } catch (e) {
        return json(500, { error: "wake not recorded", detail: String((e && e.message) || e).slice(0, 200) });
      }
      const pruned = await pruneDeliveries(env, t, cfg.keepS);
      const out = {
        ok: true, vendor: VENDOR, wake: { repo: cfg.repo, kind, key: p.ticket_key, event: ev, minute, at: t },
        duplicate: changesOf(d) === 0 || changesOf(w) === 0, as_of: t,
      };
      if (!pruned) out.pruned = false;
      return json(200, out);
    },
  ],
];
