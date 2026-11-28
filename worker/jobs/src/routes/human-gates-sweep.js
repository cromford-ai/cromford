// human gate default sweep — BH-9581 section 2 (BH-9559 slice 2). The hub
// lane bin/human-gate-sweep.sh calls it every 15 minutes.
//
// POST /api/human-gates/sweep {limit?}
//   Kill flag: the settings row human_gate.default.enabled valued exactly '0'
//   -> 200 {defaulted:[], retry:[], more:false, off:true}, no write.
//   limit = min(body.limit when a positive integer, human_gate.sweep_max_rows).
//   (a) an open row with no deadline gets deadline_at = now +
//       human_gate.deadline_hours (so it is never defaulted in this call);
//   (e) a row created before the settings row human_gate.sweep_epoch (the
//       time the BH-9581 knob migration was first applied, INSERT OR IGNORE)
//       gets deadline_at = at least epoch + human_gate.deadline_hours, so a
//       contract-era gate is not defaulted on the first tick (BH-9581 review).
//       No row, or not an ISO time: no grace;
//   (c) the retry list: defaulted rows whose comment is not posted yet
//       (read before (b), so it never holds a row (b) defaults now);
//   (b) open, defaultable rows of the lanes in human_gate.sweep_lanes whose
//       deadline is past -> status defaulted, answer = default_answer,
//       answered_by default. An irreversible row is never selected. The row
//       gets question_fp '<fp>:closed:<id>' (as /close does), so the same
//       question asked again later is a new open row, not this one restamped.
//   (a), (e) and (c) run in one DB.batch; (b) is one UPDATE ... RETURNING read
//   with .all() (the node:sqlite D1 shim answers a batched RETURNING with
//   meta only; same reason as routes/lane-wakes.js).
//   200 {defaulted:[rows], retry:[rows], more} (more = (b) hit the limit).
//
// POST /api/human-gates/comment-posted {id, posted}
//   posted 1 = the default comment is on the ticket; 2 = the board has no
//   comment channel. Sets comment_posted only on a defaulted row still at 0.
//   400 on a bad id or posted. 200 {changed}.
// Index: (b)'s subquery and (c) use idx_human_gates_open_deadline
// (status, deadline_at). Schema: schema.d/202611121730-bh-9559-human-gates.sql.

import { json, d1Guarded } from "../lib/http.js";
import { settingsRows } from "../lib/settings-cache.js";
import { intSetting } from "./retention.js";

// Fallback of the settings row human_gate.sweep_max_rows (seeded 50), 1..500.
const SWEEP_MAX_ROWS_DEFAULT = 50;
// Fallback of the settings row human_gate.deadline_hours (seeded 24), 1..720.
const DEADLINE_HOURS_DEFAULT = 24;
// Fallback of the settings row human_gate.sweep_lanes (seeded the same list).
const SWEEP_LANES_DEFAULT = "plan,conductor,tackler,needs-human";

const isoSeconds = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");
const posInt = (v) => Number.isSafeInteger(v) && v > 0;

export const rowOut = (r) => ({
  id: r.id, repo: r.repo, key: r.key, lane: r.lane, reason: r.reason, gate_class: r.gate_class,
  status: r.status, question: r.question, recommended: r.recommended, default_answer: r.default_answer,
  answer: r.answer, answered_by: r.answered_by, deadline_at: r.deadline_at, review_at: r.review_at,
  created_at: r.created_at, resolved_at: r.resolved_at, asked_again_at: r.asked_again_at,
  comment_posted: r.comment_posted,
});
const byDeadline = (a, b) => (a.deadline_at < b.deadline_at ? -1 : a.deadline_at > b.deadline_at ? 1 : a.id - b.id);

export function sweepLanes(byKey) {
  const row = byKey.get("human_gate.sweep_lanes");
  const v = row ? String(row.value) : "";
  const lanes = v.split(",").map((s) => s.trim()).filter((s) => s !== "");
  return lanes.length ? lanes : SWEEP_LANES_DEFAULT.split(",");
}

// sweepEpoch(byKey) — the settings row human_gate.sweep_epoch when it is an
// ISO UTC second ('YYYY-MM-DDTHH:MM:SSZ'), else null (no grace).
export function sweepEpoch(byKey) {
  const row = byKey.get("human_gate.sweep_epoch");
  const v = row ? String(row.value) : "";
  return /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$/.test(v) && !Number.isNaN(Date.parse(v)) ? v : null;
}

export const SQL = {
  // ?1 now + deadline_hours
  setDeadline: "UPDATE human_gates SET deadline_at = ?1 WHERE status='open' AND deadline_at IS NULL",
  // ?1 epoch, ?2 epoch + deadline_hours. On idx_human_gates_open_deadline.
  epochGrace: "UPDATE human_gates SET deadline_at = ?2 WHERE status='open' AND deadline_at < ?2 AND created_at < ?1",
  // ?1 limit
  retry: `SELECT * FROM human_gates WHERE status='defaulted' AND comment_posted=0
          ORDER BY deadline_at LIMIT ?1`,
  // ?1 now, ?2 lanes (JSON array), ?3 limit. A row a person answered (a
  // conductor note, BH-9581 review) is never defaulted over the answer.
  defaultDue: `UPDATE human_gates SET status='defaulted', answer=default_answer, answered_by='default',
                 resolved_at=?1, comment_posted=0, question_fp = question_fp || ':closed:' || id
               WHERE id IN (SELECT id FROM human_gates
                 WHERE status='open' AND gate_class='defaultable' AND deadline_at <= ?1
                   AND answered_by IS NULL
                   AND lane IN (SELECT value FROM json_each(?2))
                 ORDER BY deadline_at LIMIT ?3)
               RETURNING *`,
  commentPosted: "UPDATE human_gates SET comment_posted=?1 WHERE id=?2 AND status='defaulted' AND comment_posted=0",
};

export const routes = [
  [
    "POST", "/api/human-gates/sweep",
    async ({ env, t, body }) => {
      const b = body && typeof body === "object" ? body : {};
      return d1Guarded("human_gates", async () => {
        const { byKey } = await settingsRows(env);
        const flag = byKey.get("human_gate.default.enabled");
        if (flag && String(flag.value) === "0") return json(200, { defaulted: [], retry: [], more: false, off: true });
        const max = intSetting(byKey, "human_gate.sweep_max_rows", SWEEP_MAX_ROWS_DEFAULT, 1, 500);
        const limit = posInt(b.limit) ? Math.min(b.limit, max) : max;
        const hours = intSetting(byKey, "human_gate.deadline_hours", DEADLINE_HOURS_DEFAULT, 1, 720);
        const deadline = isoSeconds(Date.parse(t) + hours * 3600e3);
        const stmts = [env.DB.prepare(SQL.setDeadline).bind(deadline)];
        const epoch = sweepEpoch(byKey);
        if (epoch) stmts.push(env.DB.prepare(SQL.epochGrace).bind(epoch, isoSeconds(Date.parse(epoch) + hours * 3600e3)));
        stmts.push(env.DB.prepare(SQL.retry).bind(limit));
        const batch = await env.DB.batch(stmts);
        const retryRes = batch[batch.length - 1];
        const res = await env.DB.prepare(SQL.defaultDue).bind(t, JSON.stringify(sweepLanes(byKey)), limit).all();
        const done = (res.results || []).sort(byDeadline);
        const doneIds = new Set(done.map((r) => r.id));
        const retry = ((retryRes && retryRes.results) || []).filter((r) => !doneIds.has(r.id));
        return json(200, { defaulted: done.map(rowOut), retry: retry.map(rowOut), more: done.length >= limit });
      });
    },
  ],
  [
    "POST", "/api/human-gates/comment-posted",
    async ({ env, body }) => {
      const b = body && typeof body === "object" ? body : {};
      if (!posInt(b.id)) return json(400, { error: "id" });
      if (b.posted !== 1 && b.posted !== 2) return json(400, { error: "posted" });
      return d1Guarded("human_gates", async () => {
        const r = await env.DB.prepare(SQL.commentPosted).bind(b.posted, b.id).run();
        return json(200, { changed: Number((r && r.meta && r.meta.changes) || 0) });
      });
    },
  ],
];
