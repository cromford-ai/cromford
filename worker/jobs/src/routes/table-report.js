// table-report routes — BH-11259 (BH-9925 slice C2): each fleet project's
// weekly table report, as rows.
//
// bin/table-report.sh runs once a week inside the hot-files lane against the
// project's own read-only database query and PUTs four sections here:
//   empty-table        tables with 0 rows older than TABLE_REPORT_EMPTY_AGE_DAYS
//   wide-table         tables with more than TABLE_REPORT_WIDE_COLUMNS columns
//   idle-cron          crons that wrote 0 rows on every run for TABLE_REPORT_IDLE_DAYS
//   dry-run-retention  retention jobs still in dry run TABLE_REPORT_DRYRUN_DAYS after release
// The console (/p/<project>, TABLE REPORT) reads them back with the GET, and
// the daily digest reads GET /api/table-report/summary.
//
// One store, table_report_rows. Each section has one `status` row (name = the
// section) and its hit rows. An ok section replaces its hit rows and its
// status row in ONE batch, so a failed batch leaves the old report whole. A
// section that did not read (not-configured, no-dsn, no-driver, no-checkout,
// timeout, error) changes only its status row: the last good rows stay and
// last_ok_at says when they were taken. A failed read is never 0 rows.

import { json } from "../lib/http.js";
import { strictInt, str, ensureTable, laneName } from "../lib/core.js";
import { settingsRows } from "../lib/settings-cache.js";
import { intSetting } from "./retention.js";

export const SECTIONS = ["empty-table", "wide-table", "idle-cron", "dry-run-retention"];
const SECTION_SET = new Set(SECTIONS);
const STATES = new Set(["ok", "not-configured", "no-dsn", "no-driver", "no-checkout", "timeout", "error"]);
// The two caps are settings rows on the hot-files-fleet lane (registry knobs in
// catalog/lanes.d/hot-files-fleet.knobs.d/), read as integers in 1..CAP_CEIL.
// The literals are the code fallbacks of those rows:
//   ROWS_MAX  lane.hot-files-fleet.table_report_put_rows_max (500): hit rows one section of one PUT may store
//   LIST_MAX  lane.hot-files-fleet.table_report_list_max (500): hit rows GET returns at most
// CAP_CEIL bounds one PUT batch (4 x 500 rows / 14 per INSERT = 144 statements);
// a row above it falls back, never clamps.
const KNOB = (e) => `lane.hot-files-fleet.${e.toLowerCase()}`;
const ROWS_MAX = { key: KNOB("TABLE_REPORT_PUT_ROWS_MAX"), def: 500 };
const LIST_MAX = { key: KNOB("TABLE_REPORT_LIST_MAX"), def: 500 };
const CAP_CEIL = 500;
const cap = (byKey, k) => intSetting(byKey, k.key, k.def, 1, CAP_CEIL);
// The summary reads at most 4 status rows per project; LIST_MAX projects is
// far above the fleet (~15), so the bound is the list cap times the sections.
// Field caps are input validation of one request cell, not a limit on work.
const NAME_MAX = 1024;
const TEXT_MAX = 500;
// D1 binds at most 100 parameters per statement; a hit row is 7 of them.
const COLS = 7;
const ROWS_PER_INSERT = 14;
const BOX_RE = /^[A-Za-z0-9._-]{1,64}$/;

const bad = (error) => json(400, { error });
// A count is a non-negative whole number or it is absent; never 0 for absent.
const count = (v) => { const n = strictInt(v); return n !== null && n >= 0 ? n : null; };
const optCount = (v) => (v === undefined || v === null ? { ok: true, n: null } : (count(v) === null ? { ok: false } : { ok: true, n: count(v) }));

function statusOut(r) {
  return {
    section: r.name, state: r.state, found: r.value ?? null, detail: r.detail ?? null,
    box: r.box ?? null, run_at: r.run_at, last_ok_at: r.last_ok_at ?? null,
  };
}
const readStatus = async (env, project) => {
  const r = await env.DB.prepare(
    "SELECT name, state, value, detail, box, run_at, last_ok_at FROM table_report_rows "
    + "WHERE project = ?1 AND section = 'status' ORDER BY name"
  ).bind(project).all();
  const by = new Map((r.results || []).map((x) => [x.name, x]));
  // The fixed section order, not the name order.
  return SECTIONS.filter((s) => by.has(s)).map((s) => statusOut(by.get(s)));
};

export const routes = [
  // Every project that stored a report since `since` (an ISO time), with its
  // four section states and counts. One indexed range read on
  // idx_table_report_rows_recent. The daily digest's weekly block reads it.
  [
    "GET", "/api/table-report/summary",
    async ({ env, url, t }) => {
      const raw = url.searchParams.get("since") || "";
      const ms = Date.parse(raw);
      if (!raw || !Number.isFinite(ms)) return bad("since must be an ISO time");
      // The stored run_at is nowIso() (no milliseconds); compare in that form.
      const since = new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");
      const { byKey } = await settingsRows(env);
      const limit = cap(byKey, LIST_MAX) * SECTIONS.length;
      await ensureTable(env, "table_report_rows");
      const r = await env.DB.prepare(
        "SELECT project, name, state, value, detail, box, run_at, last_ok_at FROM table_report_rows "
        + "WHERE section = 'status' AND run_at >= ?1 ORDER BY run_at LIMIT ?2"
      ).bind(since, limit).all();
      const byProject = new Map();
      for (const x of r.results || []) {
        if (!SECTION_SET.has(x.name)) continue;
        const p = byProject.get(x.project) || { project: x.project, box: x.box ?? null, run_at: x.run_at, sections: {} };
        if (x.run_at > p.run_at) { p.run_at = x.run_at; p.box = x.box ?? null; }
        p.sections[x.name] = { state: x.state, found: x.value ?? null, detail: x.detail ?? null };
        byProject.set(x.project, p);
      }
      const projects = [...byProject.values()].sort((a, b) => (a.project < b.project ? -1 : a.project > b.project ? 1 : 0));
      return json(200, { since, projects, truncated: (r.results || []).length >= limit, as_of: t });
    },
  ],

  // A project's report: the section states, then the hit rows by section and
  // name. An unknown project is "never measured" (sections []), not a 404.
  // Three independent reads, in parallel, each on the primary key prefix.
  [
    "GET", "/api/table-report",
    async ({ env, url, t }) => {
      const project = laneName(url.searchParams.get("project"));
      if (!project) return bad("project must match [A-Za-z0-9._-]{1,64}");
      const lim = strictInt(url.searchParams.get("limit"));
      const { byKey } = await settingsRows(env);
      const limitMax = cap(byKey, LIST_MAX);
      const limit = lim === null || lim < 1 ? limitMax : Math.min(lim, limitMax);
      await ensureTable(env, "table_report_rows");
      const [sections, rows, c] = await Promise.all([
        readStatus(env, project),
        env.DB.prepare(
          "SELECT section, name, value, age_days, detail, run_at FROM table_report_rows "
          + "WHERE project = ?1 AND section <> 'status' ORDER BY section, name LIMIT ?2"
        ).bind(project, limit).all(),
        env.DB.prepare(
          "SELECT COUNT(*) AS n FROM table_report_rows WHERE project = ?1 AND section <> 'status'"
        ).bind(project).first(),
      ]);
      const total = Number((c && c.n) || 0);
      return json(200, {
        project,
        sections,
        rows: (rows.results || []).map((r) => ({
          section: r.section, name: r.name, value: r.value ?? null, age_days: r.age_days ?? null,
          detail: r.detail ?? null, run_at: r.run_at,
        })),
        total,
        limit,
        truncated: total > limit,
        as_of: t,
      });
    },
  ],

  // One box's weekly report of one project. Every section and every row is
  // validated before anything is written, so a bad body changes nothing.
  [
    "PUT", "/api/table-report",
    async ({ env, t, body }) => {
      const project = laneName(body.project);
      if (!project) return bad("project must match [A-Za-z0-9._-]{1,64}");
      let box = null;
      if (body.box !== undefined && body.box !== null && body.box !== "") {
        if (typeof body.box !== "string" || !BOX_RE.test(body.box)) return bad("box is not a box name");
        box = body.box;
      }
      if (!Array.isArray(body.sections) || body.sections.length < 1) return bad("sections must be a non-empty array");
      const rowsMax = cap((await settingsRows(env)).byKey, ROWS_MAX);
      const seenSection = new Set();
      const clean = [];
      for (const s of body.sections) {
        const section = s && typeof s.section === "string" ? s.section : "";
        if (!SECTION_SET.has(section)) return bad(`section must be one of ${SECTIONS.join(", ")}`);
        if (seenSection.has(section)) return bad(`section ${section} appears twice`);
        seenSection.add(section);
        const state = typeof s.state === "string" ? s.state : "";
        if (!STATES.has(state)) return bad(`state must be one of ${[...STATES].join(", ")}`);
        const rows = s.rows === undefined || s.rows === null ? [] : s.rows;
        if (!Array.isArray(rows)) return bad(`${section}: rows must be an array`);
        if (state !== "ok") {
          if (rows.length) return bad(`${section}: a section that did not read carries no rows`);
          clean.push({ section, state, detail: str(s.detail, TEXT_MAX), found: null, rows: [] });
          continue;
        }
        if (rows.length > rowsMax) return bad(`${section}: rows must be at most ${rowsMax}`);
        const found = count(s.found);
        if (found === null) return bad(`${section}: found must be a non-negative integer`);
        if (found < rows.length) return bad(`${section}: found must be at least the row count`);
        const seen = new Set();
        const out = [];
        for (const r of rows) {
          const name = r && typeof r.name === "string" ? r.name : "";
          if (!name || name.length > NAME_MAX || name === "status") return bad(`${section}: each row needs a name of at most ${NAME_MAX} characters`);
          if (seen.has(name)) return bad(`${section}: ${name.slice(0, 200)} appears twice`);
          seen.add(name);
          const value = optCount(r.value);
          const age = optCount(r.age_days);
          if (!value.ok) return bad(`${section}: value must be a non-negative integer or null`);
          if (!age.ok) return bad(`${section}: age_days must be a non-negative integer or null`);
          out.push([project, section, name, value.n, age.n, str(r.detail, TEXT_MAX), t]);
        }
        clean.push({ section, state, detail: str(s.detail, TEXT_MAX), found, rows: out });
      }

      await ensureTable(env, "table_report_rows");
      const stmts = [];
      let stored = 0;
      for (const s of clean) {
        if (s.state === "ok") {
          stmts.push(env.DB.prepare(
            "DELETE FROM table_report_rows WHERE project = ?1 AND section = ?2"
          ).bind(project, s.section));
          for (let i = 0; i < s.rows.length; i += ROWS_PER_INSERT) {
            const chunk = s.rows.slice(i, i + ROWS_PER_INSERT);
            const ph = chunk.map((_, j) => `(${Array.from({ length: COLS }, (_, k) => `?${j * COLS + k + 1}`).join(", ")})`);
            // sql-ident-ok: ph is ?N placeholder tuples built from the chunk index
            stmts.push(env.DB.prepare(
              `INSERT INTO table_report_rows (project, section, name, value, age_days, detail, run_at) VALUES ${ph.join(", ")}`
            ).bind(...chunk.flat()));
          }
          stored += s.rows.length;
        }
        // The status row: last_ok_at moves only on an ok read, so a failed
        // week keeps the date of the rows still shown.
        stmts.push(env.DB.prepare(
          "INSERT INTO table_report_rows (project, section, name, value, detail, state, box, run_at, last_ok_at) "
          + "VALUES (?1, 'status', ?2, ?3, ?4, ?5, ?6, ?7, CASE WHEN ?5 = 'ok' THEN ?7 ELSE NULL END) "
          + "ON CONFLICT(project, section, name) DO UPDATE SET value = excluded.value, detail = excluded.detail, "
          + "state = excluded.state, box = excluded.box, run_at = excluded.run_at, "
          + "last_ok_at = CASE WHEN excluded.state = 'ok' THEN excluded.run_at ELSE table_report_rows.last_ok_at END"
        ).bind(project, s.section, s.found, s.detail, s.state, box, t));
      }
      await env.DB.batch(stmts);
      return json(200, { ok: true, project, stored, sections: await readStatus(env, project) });
    },
  ],
];
