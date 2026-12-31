// GET /api/lane-runs/finished?lane=&since=&settle_s=&window_s=&limit= (BH-11942)
// The rows of ONE lane that finished after `since` (epoch seconds, exclusive),
// oldest first. Reader: the deferral pass of the minute lane
// bin/merge-conductor-wake.sh (bin/lib/mc-deferred-wake.sh), which keeps the
// returned `cursor` in wake_cursors. Bearer-gated like every /api/* route.
//
// THE RANGE is finished_at > lower AND finished_at <= until.
//   until  the worker's now minus settle_s: /report stamps finished_at before
//          its write commits, so the newest seconds are read on the next call.
//   lower  the later of since and now minus window_s. `clamped: true` says the
//          window won, so rows that finished before it are not in any answer.
// No `since` answers no rows and cursor = until: the caller plants its cursor.
//
// THE CUT. limit + 1 rows are read. Over the limit, the rows of the last second
// are dropped and cursor is the second before it, so the next call returns them
// whole (`truncated: true`). When every returned row shares that one second the
// cursor is that second. `overflow: true` then says that second held more rows
// than the limit, and those rows are in no answer.
//
// INDEX. idx_lane_runs_finished_at serves the range and the order (the rowid is
// the index's tie-break). `+lane` keeps the planner off
// idx_lane_runs_lane_project, which reads every row of the lane and sorts
// (test W1). So the read is bounded by the window, never by the table.
import { d1Guarded, json } from "../lib/http.js";
import { laneName } from "../lib/core.js";
import { runStatus } from "../lib/lane-run-status.js";

export const FINISHED_SQL = "SELECT id, project, status, rc, prof_line, finished_at FROM lane_runs "
  + "WHERE +lane = ?1 AND finished_at > ?2 AND finished_at <= ?3 ORDER BY finished_at, id LIMIT ?4";

// Input validation: the ranges of the caller's own knobs (MC_WAKE_DEFERRED_SETTLE_S,
// MC_WAKE_MAX_AGE_S and MC_WAKE_DEFERRED_ROWS in catalog/lanes.d). A value
// outside is a 400, never clamped. The values themselves are settings rows.
const RANGES = { settle_s: [0, 60], window_s: [60, 86400], limit: [1, 500] };
const SINCE_MAX = 99999999999;

const whole = (raw, lo, hi) => {
  if (raw === null || !/^\d{1,11}$/.test(raw)) return null;
  const n = Number(raw);
  return n >= lo && n <= hi ? n : null;
};
const iso = (s) => new Date(s * 1000).toISOString().replace(/\.\d{3}Z$/, "Z");
const epoch = (at) => Math.floor(Date.parse(at) / 1000);

export const routes = [
  [
    "GET", "/api/lane-runs/finished",
    ({ env, url, t }) => d1Guarded("lane_runs", async () => {
      const q = url.searchParams;
      const lane = laneName(q.get("lane"));
      if (!lane) return json(400, { error: "lane is required and must match [A-Za-z0-9._-]{1,64}" });
      const p = {};
      for (const [k, [lo, hi]] of Object.entries(RANGES)) {
        p[k] = whole(q.get(k), lo, hi);
        if (p[k] === null) return json(400, { error: `${k} is required and must be an integer ${lo}..${hi}` });
      }
      const now = epoch(t);
      const until = now - p.settle_s;
      if (!q.has("since")) {
        return json(200, { rows: [], cursor: until, clamped: false, truncated: false, overflow: false, as_of: t });
      }
      const since = whole(q.get("since"), 0, SINCE_MAX);
      if (since === null) return json(400, { error: "since must be epoch seconds" });
      const floor = now - p.window_s;
      const clamped = since < floor;
      const read = (await env.DB.prepare(FINISHED_SQL)
        .bind(lane, iso(clamped ? floor : since), iso(until), p.limit + 1).all()).results || [];

      const truncated = read.length > p.limit;
      let rows = read;
      // Never back: a larger settle_s can put `until` below the caller's cursor.
      let cursor = Math.max(since, until);
      let overflow = false;
      if (truncated) {
        rows = read.slice(0, p.limit);
        const last = rows[rows.length - 1].finished_at;
        const complete = rows.filter((r) => r.finished_at !== last);
        if (complete.length) {
          rows = complete;
          cursor = epoch(last) - 1;
        } else {
          cursor = epoch(last);
          overflow = read[p.limit].finished_at === last;
        }
      }
      return json(200, {
        rows: rows.map((r) => ({
          id: Number(r.id), project: r.project, status: runStatus(r), rc: r.rc === null ? null : Number(r.rc),
          prof_line: r.prof_line, finished_at: r.finished_at,
        })),
        cursor, clamped, truncated, overflow, as_of: t,
      });
    }),
  ],
];
