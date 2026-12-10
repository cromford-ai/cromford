// client-approvals routes — BH-9900 (slice C1 of BH-9887): the client's
// approval of one PR head, taken from the product board by the WORKER. Both
// routes sit behind the main bearer (HARNESS_SECRET), like every gated family;
// index.js answers 401 before a handler runs.
//
// POST /api/client-approvals {repo, pr, head_sha}
//   Every other body field (decision, approverName, …) is IGNORED: the box
//   asserts nothing; the worker asks the board itself.
//   1. 400 when repo is not owner/name, pr not a positive integer, head_sha not
//      40 hex.
//   2. 409 {result:"not-client-mode"} when lead_authority_mode.<owner>.<name>
//      is not client. No board call.
//   3. 409 {result:"off"} when the switch row client_approval_board.<owner>.<name>
//      is not `on`. No board call.
//   4. 200 {result:"approved", verdict, already:true} when a client-approval
//      MERGE row (not retracted) is already on (repo, pr, head). No board call:
//      the dedup is before the call.
//   5. 503 {result:"not-configured"} when the worker secret
//      CLIENT_APPROVAL_BOARDS has no usable entry for the repo. No board call.
//   6. ONE board GET (lib/client-approval-board.js) and its decision rule:
//      approved -> INSERT … SELECT … WHERE NOT EXISTS (one row per head),
//        source client-approval, verdict MERGE, reviewer = approverName,
//        report_url = approvalUrl, note `approved by <name>: <url>`,
//        auth board-confirmed -> 201 {result:"approved", verdict};
//      pending (board 404) -> 200 {result:"pending"};
//      hold -> 200 {result:"hold", approver, reason}, NO row;
//      mismatch -> 409 {result:"mismatch"}; board-error -> 502
//      {result:"board-error", board_status}.
//   No recordLeadVerdict / recordLeadRound: the row is not a standing source
//   (lib/verdict-sources.js STANDING_SOURCES does not name it) and not a gate
//   fact. It only clears the client-mode hold in bin/lib/lead-authority.sh
//   la_decide (bin/lib/client-approval-verdict.sh ca_la_cleared), so a lead or
//   human BLOCK on the head still stands. POST /api/verdicts refuses the
//   source (VERDICT_SOURCES does not name it).
//   Writer of the request: bin/client-approval-take.sh.
//
// GET /api/client-approvals?repo=&pr=&head=
//   200 {approval: the newest non-retracted client-approval MERGE row on that
//   head, or null}. One indexed statement. Reader: ca_la_cleared.
//
// Reads: settings (the mode row; then the switch and 3 knob rows in ONE
// statement), verdicts by idx_verdicts_pr_head (repo, pr, head_sha, id) with
// LIMIT 1, verdict_retractions by its primary key. POST: at most 3 reads and 1
// INSERT … RETURNING. No new table.

import { json, d1Guarded } from "../lib/http.js";
import { ensureTable, strictInt } from "../lib/core.js";
import { repoInClientMode } from "../lib/client-mode-guard.js";
import { REPO_RE, prOf, shaOf } from "./verdicts.js";
import { boardConfig, fetchApproval, classifyApproval, CONFIRM_TIMEOUT_MS_DEFAULT } from "../lib/client-approval-board.js";

export const SOURCE = "client-approval";

// Fallback of the settings row client_approval_board.approver_name_max (BH-9887 seed 80).
const APPROVER_NAME_MAX_DEFAULT = 80;
// Fallback of the settings row client_approval_board.hold_reason_max_chars (BH-9900 seed 500).
const HOLD_REASON_MAX_DEFAULT = 500;
// Bounds a knob value must sit in; outside them the code fallback is used.
const TIMEOUT_MS_BOUNDS = [1, 30000];
const CHARS_BOUNDS = [1, 5000];

export const KNOB_KEYS = {
  timeout: "client_approval_board.confirm_timeout_ms",
  nameMax: "client_approval_board.approver_name_max",
  reasonMax: "client_approval_board.hold_reason_max_chars",
};
export const switchKeyOf = (repo) => `client_approval_board.${String(repo).toLowerCase().replace("/", ".")}`;

const NOT_RETRACTED = "id NOT IN (SELECT verdict_id FROM verdict_retractions)";
export const SQL = {
  // The dedup before the board call, and the GET. idx_verdicts_pr_head.
  latest: `SELECT * FROM verdicts
            WHERE repo = ?1 AND pr = ?2 AND head_sha = ?3 AND source = 'client-approval' AND verdict = 'MERGE'
              AND ${NOT_RETRACTED}
            ORDER BY id DESC LIMIT 1`,
  // One row per head, even when two takes race past the dedup.
  insert: `INSERT INTO verdicts (repo, pr, head_sha, verdict, source, reviewer, report_url, note, created_at, auth)
           SELECT ?1, ?2, ?3, 'MERGE', 'client-approval', ?4, ?5, ?6, ?7, 'board-confirmed'
            WHERE NOT EXISTS (SELECT 1 FROM verdicts
                               WHERE repo = ?1 AND pr = ?2 AND head_sha = ?3 AND source = 'client-approval' AND verdict = 'MERGE'
                                 AND ${NOT_RETRACTED}
                               LIMIT 1)
           RETURNING *`,
  settings: "SELECT key, value FROM settings WHERE key IN (?1, ?2, ?3, ?4)",
};

const knob = (byKey, key, def, [lo, hi]) => {
  const n = strictInt(byKey.get(key));
  return n !== null && n >= lo && n <= hi ? n : def;
};

export const routes = [
  [
    "POST", "/api/client-approvals",
    async ({ env, t, body }) => {
      const b = body && typeof body === "object" && !Array.isArray(body) ? body : {};
      const repo = typeof b.repo === "string" ? b.repo.trim() : "";
      if (!REPO_RE.test(repo)) return json(400, { error: "repo must be owner/name" });
      const pr = prOf(b.pr);
      if (pr === null) return json(400, { error: "pr must be a positive integer" });
      const head = shaOf(b.head_sha);
      if (!head) return json(400, { error: "head_sha must be a full 40-hex commit sha" });
      return d1Guarded("verdicts", async () => {
        if (!await repoInClientMode(env, repo)) return json(409, { result: "not-client-mode" });
        const switchKey = switchKeyOf(repo);
        const { results } = await env.DB.prepare(SQL.settings)
          .bind(switchKey, KNOB_KEYS.timeout, KNOB_KEYS.nameMax, KNOB_KEYS.reasonMax).all();
        const byKey = new Map((results || []).map((r) => [r.key, r.value]));
        if (String(byKey.get(switchKey) ?? "").trim().toLowerCase() !== "on") return json(409, { result: "off" });
        await ensureTable(env, "verdicts");
        await ensureTable(env, "verdict_retractions");
        const have = await env.DB.prepare(SQL.latest).bind(repo, pr, head).first();
        if (have) return json(200, { result: "approved", verdict: have, already: true });
        const cfg = boardConfig(env, repo);
        if (!cfg) return json(503, { result: "not-configured" });
        const answer = await fetchApproval({
          base: cfg.base, token: cfg.token, pr, head,
          timeoutMs: knob(byKey, KNOB_KEYS.timeout, CONFIRM_TIMEOUT_MS_DEFAULT, TIMEOUT_MS_BOUNDS),
        });
        const c = classifyApproval(answer, { repo, pr, head }, {
          nameMax: knob(byKey, KNOB_KEYS.nameMax, APPROVER_NAME_MAX_DEFAULT, CHARS_BOUNDS),
          reasonMax: knob(byKey, KNOB_KEYS.reasonMax, HOLD_REASON_MAX_DEFAULT, CHARS_BOUNDS),
        });
        const at = `${repo}#${pr}@${head.slice(0, 12)}`;
        if (c.result === "pending") return json(200, { result: "pending" });
        if (c.result === "hold") return json(200, { result: "hold", approver: c.approverName, reason: c.reason });
        if (c.result === "mismatch") {
          console.warn("[client-approvals] BH-9900 board answer names another PR, head or repo", at);
          return json(409, { result: "mismatch" });
        }
        if (c.result !== "approved") {
          console.warn("[client-approvals] BH-9900 board error", at, String(c.board_status));
          return json(502, { result: "board-error", board_status: c.board_status ?? null });
        }
        const note = c.approvalUrl ? `approved by ${c.approverName}: ${c.approvalUrl}` : `approved by ${c.approverName}`;
        const row = await env.DB.prepare(SQL.insert)
          .bind(repo, pr, head, c.approverName, c.approvalUrl, note, t).first();
        if (row) return json(201, { result: "approved", verdict: row });
        // A concurrent take wrote the row between the dedup and the INSERT.
        const won = await env.DB.prepare(SQL.latest).bind(repo, pr, head).first();
        if (won) return json(200, { result: "approved", verdict: won, already: true });
        return json(503, { error: "verdicts insert returned no row" });
      });
    },
  ],
  [
    "GET", "/api/client-approvals",
    async ({ env, url }) => {
      const p = url.searchParams;
      const repo = (p.get("repo") || "").trim();
      if (!REPO_RE.test(repo)) return json(400, { error: "repo must be owner/name" });
      const pr = prOf(p.get("pr") || "");
      if (pr === null) return json(400, { error: "pr must be a positive integer" });
      const head = shaOf(p.get("head") || "");
      if (!head) return json(400, { error: "head must be a full 40-hex commit sha" });
      return d1Guarded("verdicts", async () => {
        await ensureTable(env, "verdicts");
        await ensureTable(env, "verdict_retractions");
        const approval = await env.DB.prepare(SQL.latest).bind(repo, pr, head).first();
        return json(200, { approval: approval || null });
      });
    },
  ],
];
