// human gate review dates for HOLD and undated parked — BH-9581 section 4
// (BH-9559 slice 2). The hub lane bin/human-gate-reask.sh calls it hourly.
//
// GET /api/human-gates/reask-due?limit=N
//   Open hold/parked gates whose review date is past, oldest review first,
//   on idx_human_gates_review (status, review_at). limit 1..500, default the
//   settings row human_gate.reask_max_per_tick. 200 {gates:[rows]}.
//
// POST /api/human-gates/review-date {id} | {repo, key, lane}
//   Sets the FIRST review date only (review_at IS NULL): now +
//   human_gate.hold_review_days days. A second call changes 0.
//   200 {changed, gates:[rows]}. 400 when neither form is valid.
//
// POST /api/human-gates/reasked {id}
//   After the lane posts the re-ask comment: asked_again_at = now and the
//   next review date = now + hold_review_days, only while the current date is
//   due (review_at <= now), so a second call in the same window changes 0.
//   200 {changed, gates:[rows]}.
// Schema: schema.d/202611121730-bh-9559-human-gates.sql.

import { json, d1Guarded } from "../lib/http.js";
import { settingsRows } from "../lib/settings-cache.js";
import { intSetting } from "./retention.js";
import { rowOut } from "./human-gates-sweep.js";

// Fallback of the settings row human_gate.reask_max_per_tick (seeded 20).
const REASK_MAX_DEFAULT = 20;
// The bound of a caller's ?limit= and of the row above.
const LIMIT_MAX = 500;
// Fallback of the settings row human_gate.hold_review_days (seeded 7), 1..365.
const HOLD_REVIEW_DAYS_DEFAULT = 7;
const REPO_RE = /^[A-Za-z0-9._/-]{1,100}$/;
const KEY_RE = /^[A-Z]+-[0-9]+(\.[0-9]+)?$/;
const LANE_RE = /^[a-z][a-z-]{0,39}$/;

const isoSeconds = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");
const posInt = (v) => Number.isSafeInteger(v) && v > 0;

export const SQL = {
  // ?1 now, ?2 limit
  due: `SELECT * FROM human_gates WHERE status='open' AND review_at IS NOT NULL AND review_at <= ?1
          AND lane IN ('hold','parked') ORDER BY review_at LIMIT ?2`,
  // ?1 review_at, ?2 id
  firstDateId: `UPDATE human_gates SET review_at=?1 WHERE status='open' AND review_at IS NULL AND id=?2 RETURNING *`,
  // ?1 review_at, ?2 repo, ?3 key, ?4 lane
  firstDateKey: `UPDATE human_gates SET review_at=?1
                 WHERE status='open' AND review_at IS NULL AND repo=?2 AND key=?3 AND lane=?4 RETURNING *`,
  // ?1 now, ?2 next review_at, ?3 id
  reasked: `UPDATE human_gates SET asked_again_at=?1, review_at=?2
            WHERE id=?3 AND status='open' AND review_at <= ?1 RETURNING *`,
};

async function nextReview(env, t) {
  const { byKey } = await settingsRows(env);
  const days = intSetting(byKey, "human_gate.hold_review_days", HOLD_REVIEW_DAYS_DEFAULT, 1, 365);
  return isoSeconds(Date.parse(t) + days * 86400e3);
}
const changedOut = (res) => {
  const rows = (res && res.results) || [];
  return json(200, { changed: rows.length, gates: rows.map(rowOut) });
};

export const routes = [
  [
    "GET", "/api/human-gates/reask-due",
    ({ env, url, t }) => {
      const lRaw = url.searchParams.get("limit");
      if (lRaw !== null && (!/^[0-9]{1,3}$/.test(lRaw) || Number(lRaw) < 1 || Number(lRaw) > LIMIT_MAX)) {
        return json(400, { error: "limit" });
      }
      return d1Guarded("human_gates", async () => {
        let limit = lRaw === null ? null : Number(lRaw);
        if (limit === null) {
          const { byKey } = await settingsRows(env);
          limit = intSetting(byKey, "human_gate.reask_max_per_tick", REASK_MAX_DEFAULT, 1, LIMIT_MAX);
        }
        const res = await env.DB.prepare(SQL.due).bind(t, limit).all();
        return json(200, { gates: (res.results || []).map(rowOut) });
      });
    },
  ],
  [
    "POST", "/api/human-gates/review-date",
    async ({ env, t, body }) => {
      const b = body && typeof body === "object" ? body : {};
      const byId = posInt(b.id);
      const byKey = !byId && typeof b.repo === "string" && REPO_RE.test(b.repo)
        && typeof b.key === "string" && KEY_RE.test(b.key)
        && typeof b.lane === "string" && LANE_RE.test(b.lane);
      if (!byId && !byKey) return json(400, { error: "id or repo+key+lane" });
      return d1Guarded("human_gates", async () => {
        const at = await nextReview(env, t);
        const stmt = byId
          ? env.DB.prepare(SQL.firstDateId).bind(at, b.id)
          : env.DB.prepare(SQL.firstDateKey).bind(at, b.repo, b.key, b.lane);
        return changedOut(await stmt.all());
      });
    },
  ],
  [
    "POST", "/api/human-gates/reasked",
    async ({ env, t, body }) => {
      const b = body && typeof body === "object" ? body : {};
      if (!posInt(b.id)) return json(400, { error: "id" });
      return d1Guarded("human_gates", async () => {
        const at = await nextReview(env, t);
        return changedOut(await env.DB.prepare(SQL.reasked).bind(t, at, b.id).all());
      });
    },
  ],
];
