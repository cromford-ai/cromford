// hot-files digest route — BH-11258 (BH-9925 slice C1): every project's hot
// files run and its top rows in ONE answer, for the "Hot files" section of the
// daily digest (bin/lib/daily-digest-hot-files.sh, read once a day by
// bin/daily-digest.sh on the hub). Read-only; bearer-gated like every route in
// ROUTES. The per-project list with its full page stays GET /api/hot-files.
//
// GET /api/hot-files/digest?top=N
//   top   rows per project. Missing, not a whole number or below 1 is 3: the
//         code fallback of the daily-digest knob DAILY_DIGEST_HOT_FILES_TOP
//         (catalog/lanes.d/daily-digest.knobs.d/), which the lib sends as top.
//         Above the list-max settings row lane.hot-files-fleet.hot_files_list_max
//         (fallback 500, the same row GET /api/hot-files caps with) is the list-max.
// Answer: { ok: true, as_of, top, projects: [{ project, run, total, rows: [{
//   kind, name, changed_prs, pr_merges, share_pct, window_days, days_on_list,
//   first_seen_day, last_seen_day, ticket: {id, key, url} | null }] }] }, in
// project order. A project with a run and no rows is listed with total 0.
// ticket comes from an OPEN hot_file_ticket row of the once-ledger
// (bin/hot-files-split-ticket.sh writes them), and only on a `file` row.
//
// THE READS. Round 1, three in parallel:
//   1. hot_file_runs ORDER BY project (one row per project; PK), LIMIT list-max.
//   2. COUNT_SQL: the rows per project, GROUP BY on the prefix of
//      idx_hot_files_rank (a covering scan, no sort).
//   3. the open hot_file_ticket ledger rows on idx_ledgers_kind_status_updated,
//      LIMIT list-max.
// Round 2, in parallel: TOP_SQL once per project that has rows, the same
// ranked read GET /api/hot-files sends, on idx_hot_files_rank with LIMIT top.
// One window read over the whole table was the first design; under EXPLAIN it
// sorts in two temp B-trees, so it is this plan's fallback that ships.
// Statements: 3 + the projects with rows (about 15 in the fleet), once a day.
// hot_files holds at most 500 rows a project (the PUT cap), ~7,500 in all.
// EXPLAIN of every read: worker/jobs/test/hot-files-digest.bh-11258.test.js G4.

import { json } from "../lib/http.js";
import { strictInt, ensureTable } from "../lib/core.js";
import { settingsRows } from "../lib/settings-cache.js";
import { runOut, daysOnList, cap, LIMIT_MAX, ticketOut } from "./hot-files.js";

// Code fallback of the knob DAILY_DIGEST_HOT_FILES_TOP (default 3).
const TOP_DEFAULT = 3;

export const COUNT_SQL = "SELECT project, COUNT(*) AS n FROM hot_files GROUP BY project";
export const TOP_SQL = "SELECT kind, name, changed_prs, pr_merges, share_pct, window_days, first_seen_day, last_seen_day "
  + "FROM hot_files WHERE project = ?1 ORDER BY changed_prs DESC, kind ASC, name ASC LIMIT ?2";

export const routes = [
  [
    "GET", "/api/hot-files/digest",
    async ({ env, url, t }) => {
      const { byKey } = await settingsRows(env);
      const limitMax = cap(byKey, LIMIT_MAX);
      const asked = strictInt(url.searchParams.get("top"));
      const top = Math.min(asked === null || asked < 1 ? TOP_DEFAULT : asked, limitMax);
      await ensureTable(env, "hot_files");
      await ensureTable(env, "hot_file_runs");
      const [runs, counts, tk] = await Promise.all([
        env.DB.prepare("SELECT * FROM hot_file_runs ORDER BY project LIMIT ?1").bind(limitMax).all(),
        env.DB.prepare(COUNT_SQL).all(),
        env.DB.prepare(
          "SELECT key, status, detail FROM ledgers WHERE kind = 'hot_file_ticket' AND status = 'open' "
          + "ORDER BY updated_at DESC LIMIT ?1"
        ).bind(limitMax).all(),
      ]);
      const tickets = new Map((tk.results || []).map((l) => [l.key, l]));
      const byProject = new Map();
      for (const r of runs.results || []) byProject.set(r.project, { project: r.project, run: runOut(r), total: 0, rows: [] });
      for (const c of counts.results || []) {
        // A project with rows but no runs row cannot come from the PUT (it
        // writes both in one batch); it is listed all the same, run null.
        if (!byProject.has(c.project)) byProject.set(c.project, { project: c.project, run: null, total: 0, rows: [] });
        byProject.get(c.project).total = Number(c.n);
      }
      const withRows = [...byProject.values()].filter((p) => p.total > 0);
      const pages = await Promise.all(withRows.map((p) => env.DB.prepare(TOP_SQL).bind(p.project, top).all()));
      withRows.forEach((p, i) => {
        p.rows = (pages[i].results || []).map((r) => {
          const l = r.kind === "file" ? tickets.get(`${p.project} ${r.name}`) : undefined;
          return {
            kind: r.kind, name: r.name, changed_prs: Number(r.changed_prs), pr_merges: Number(r.pr_merges),
            share_pct: Number(r.share_pct), window_days: Number(r.window_days),
            days_on_list: daysOnList(r.first_seen_day, r.last_seen_day),
            first_seen_day: r.first_seen_day, last_seen_day: r.last_seen_day,
            ticket: l ? ticketOut(l.detail) : null,
          };
        });
      });
      const projects = [...byProject.values()].sort((a, b) => (a.project < b.project ? -1 : a.project > b.project ? 1 : 0));
      return json(200, { ok: true, as_of: t, top, projects });
    },
  ],
];
