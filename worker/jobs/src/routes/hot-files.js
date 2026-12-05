// hot-files routes — BH-9925 (slice C0): which files and SQL functions more
// than 1 in 5 merged PRs changed, per project, as rows.
//
// bin/hot-files-fleet.sh runs bin/hot-files.sh --kinds daily against each
// project checkout its box owns and PUTs the result here. The console
// (/p/<project>, HOT FILES) reads it back with the GET, and so do the digest
// line and the 3-day split-ticket filer of BH-9925 C1.
//
// One list per project: an ok PUT replaces that project's rows and its
// hot_file_runs row in ONE batch, so a failed batch leaves the old list whole.
// A run that did not measure (shallow, no checkout, fetch failed, timeout,
// error) touches only the runs row: the last good list stays readable and
// last_ok_at says when it was taken.
//
// STREAK. first_seen_day is the first UTC day of the row's current run of
// days on the list. An ok PUT keeps the old first_seen_day when the same
// (kind, name) had last_seen_day today or yesterday, else it starts today. A
// day with no ok run (a failed run, no run) breaks the streak, so a streak
// reads later, never sooner.

import { json } from "../lib/http.js";
import { strictInt, str, ensureTable, laneName } from "../lib/core.js";
import { settingsRows } from "../lib/settings-cache.js";
import { intSetting } from "./retention.js";

const STATUSES = new Set(["ok", "shallow", "no-checkout", "fetch-failed", "timeout", "error"]);
const KINDS = new Set(["file", "function"]);
// The three caps are settings rows on the hot-files-fleet lane (registry knobs in
// catalog/lanes.d/hot-files-fleet.json), read as integers in 1..CAP_CEIL. The
// literals are the code fallbacks of those rows:
//   ROWS_MAX       lane.hot-files-fleet.hot_files_put_rows_max (500): rows one PUT may store
//   LIMIT_DEFAULT  lane.hot-files-fleet.hot_files_list_default (50): GET rows with no limit
//   LIMIT_MAX      lane.hot-files-fleet.hot_files_list_max (500): GET rows at most
// CAP_CEIL bounds one PUT batch (500 rows / 7 per INSERT = 72 statements); it is
// the max of the three registry knobs, so a row above it falls back, never clamps.
const KNOB = (e) => `lane.hot-files-fleet.${e.toLowerCase()}`;
const ROWS_MAX = { key: KNOB("HOT_FILES_PUT_ROWS_MAX"), def: 500 };
const LIMIT_DEFAULT = { key: KNOB("HOT_FILES_LIST_DEFAULT"), def: 50 };
const LIMIT_MAX = { key: KNOB("HOT_FILES_LIST_MAX"), def: 500 };
const CAP_CEIL = 500;
// cap, LIMIT_MAX, daysOnList, runOut and ticketOut are also read by
// GET /api/hot-files/digest (./hot-files-digest.js, BH-11258).
export const cap = (byKey, k) => intSetting(byKey, k.key, k.def, 1, CAP_CEIL);
export { LIMIT_MAX };
// Field caps are input validation of one request cell, not a limit on work.
const NAME_MAX = 1024;
const TEXT_MAX = 500;
// D1 binds at most 100 parameters per statement; a row is 13 of them.
const COLS = 13;
const ROWS_PER_INSERT = 7;
const BOX_RE = /^[A-Za-z0-9._-]{1,64}$/;
const REPO_RE = /^[A-Za-z0-9._-]{1,100}\/[A-Za-z0-9._-]{1,100}$/;
const SHA_RE = /^[0-9a-f]{7,64}$/;
const DAY_MS = 86400000;

const bad = (error) => json(400, { error });
const ensureAll = async (env) => {
  await ensureTable(env, "hot_files");
  await ensureTable(env, "hot_file_runs");
};
// A count is a non-negative whole number or it is absent; never 0 for absent.
const count = (v) => { const n = strictInt(v); return n !== null && n >= 0 ? n : null; };
const day = (ms) => new Date(ms).toISOString().slice(0, 10);
export const daysOnList = (first, last) => {
  const a = Date.parse(`${first}T00:00:00Z`);
  const b = Date.parse(`${last}T00:00:00Z`);
  return Number.isFinite(a) && Number.isFinite(b) && b >= a ? Math.round((b - a) / DAY_MS) + 1 : null;
};

export function runOut(r) {
  if (!r) return null;
  return {
    project: r.project, repo: r.repo ?? null, box: r.box ?? null, status: r.status, detail: r.detail ?? null,
    window_days: r.window_days ?? null, share_pct: r.share_pct ?? null, since: r.since ?? null, until: r.until ?? null,
    ref_sha: r.ref_sha ?? null, pr_merges: r.pr_merges ?? null, other_commits: r.other_commits ?? null,
    files_total: r.files_total ?? null, functions_total: r.functions_total ?? null, excluded: r.excluded_paths ?? null,
    rows_stored: r.rows_stored ?? null, run_at: r.run_at, last_ok_at: r.last_ok_at ?? null,
  };
}

// BH-11258 (C1): the split ticket a file row links to. bin/hot-files-split-ticket.sh
// writes one row of the shared once-ledger per file it ticketed: kind
// hot_file_ticket, key "<project> <path>", status open|closed, detail JSON
// {id, key, url, ...}. A detail that is not JSON, or has no id and no key, is
// no ticket (null, never a throw); a url that is not https:// is dropped, never linked.
export function ticketOut(detail) {
  let d;
  try { d = JSON.parse(detail); } catch { return null; }
  if (!d || typeof d !== "object") return null;
  const s = (v) => (typeof v === "string" && v !== "" ? v : (typeof v === "number" ? String(v) : null));
  const id = s(d.id);
  const key = s(d.key);
  if (id === null && key === null) return null;
  const url = typeof d.url === "string" && d.url.startsWith("https://") ? d.url : null;
  return { id, key, url };
}

// BH-11258 (T2): the linked tickets of one project, a key range on the ledgers
// PK (kind, key). Keys are "<project> <path>"; a project name has no space and
// "!" is the next byte after " ", so [?1, ?2) holds exactly this project's rows
// ("alpha2 …" sorts after "alpha!"). ?3 = the list-max row (LIMIT_MAX).
export const TICKET_SQL = "SELECT key, status, detail FROM ledgers WHERE kind = 'hot_file_ticket' AND key >= ?1 AND key < ?2 LIMIT ?3";

const readRun = (env, project) => env.DB.prepare("SELECT * FROM hot_file_runs WHERE project = ?1").bind(project).first();

export const routes = [
  // A project's list, changed_prs desc, kind asc, name asc. An unknown project
  // is "never measured" (run null), not a 404. Four independent reads, in
  // parallel: the runs row by its key, the page and the count on idx_hot_files_rank,
  // and the linked tickets on the ledgers PK (TICKET_SQL, BH-11258). A file row
  // gets ticket {id, key, url, status} from its ledger row, else null; a
  // function row is always null.
  [
    "GET", "/api/hot-files",
    async ({ env, url, t }) => {
      const project = laneName(url.searchParams.get("project"));
      if (!project) return bad("project must match [A-Za-z0-9._-]{1,64}");
      const lim = strictInt(url.searchParams.get("limit"));
      const { byKey } = await settingsRows(env);
      const limitMax = cap(byKey, LIMIT_MAX);
      const limit = Math.min(lim === null || lim < 1 ? cap(byKey, LIMIT_DEFAULT) : lim, limitMax);
      await ensureAll(env);
      const [run, rows, c, led] = await Promise.all([
        readRun(env, project),
        env.DB.prepare(
          "SELECT kind, name, changed_prs, pr_merges, share_pct, window_days, since, until, ref_sha, "
          + "first_seen_day, last_seen_day, run_at FROM hot_files "
          + "WHERE project = ?1 ORDER BY changed_prs DESC, kind ASC, name ASC LIMIT ?2"
        ).bind(project, limit).all(),
        env.DB.prepare("SELECT COUNT(*) AS n FROM hot_files WHERE project = ?1").bind(project).first(),
        env.DB.prepare(TICKET_SQL).bind(`${project} `, `${project}!`, limitMax).all(),
      ]);
      const total = Number((c && c.n) || 0);
      const tickets = new Map();
      for (const l of led.results || []) {
        const tk = ticketOut(l.detail);
        if (tk) tickets.set(l.key, { ...tk, status: l.status });
      }
      return json(200, {
        project,
        run: runOut(run),
        hot_files: (rows.results || []).map((r) => ({
          kind: r.kind, name: r.name, changed_prs: Number(r.changed_prs), pr_merges: Number(r.pr_merges),
          share_pct: Number(r.share_pct), window_days: Number(r.window_days), since: r.since, until: r.until,
          ref_sha: r.ref_sha ?? null, first_seen_day: r.first_seen_day, last_seen_day: r.last_seen_day,
          days_on_list: daysOnList(r.first_seen_day, r.last_seen_day), run_at: r.run_at,
          ticket: r.kind === "file" ? tickets.get(`${project} ${r.name}`) ?? null : null,
        })),
        total,
        limit,
        truncated: total > limit,
        as_of: t,
      });
    },
  ],

  // One box's measurement of one project. Every field and every row is
  // validated before anything is written, so a bad body changes nothing.
  [
    "PUT", "/api/hot-files",
    async ({ env, t, body }) => {
      const project = laneName(body.project);
      if (!project) return bad("project must match [A-Za-z0-9._-]{1,64}");
      const status = typeof body.status === "string" ? body.status : "";
      if (!STATUSES.has(status)) return bad(`status must be one of ${[...STATUSES].join(", ")}`);
      let box = null;
      if (body.box !== undefined && body.box !== null && body.box !== "") {
        if (typeof body.box !== "string" || !BOX_RE.test(body.box)) return bad("box is not a box name");
        box = body.box;
      }
      const rows = body.rows === undefined || body.rows === null ? [] : body.rows;
      if (!Array.isArray(rows)) return bad("rows must be an array");

      if (status !== "ok") {
        if (rows.length) return bad("a run that did not measure carries no rows");
        await ensureAll(env);
        await env.DB.prepare(
          "INSERT INTO hot_file_runs (project, box, status, detail, run_at) VALUES (?1, ?2, ?3, ?4, ?5) "
          + "ON CONFLICT(project) DO UPDATE SET box = excluded.box, status = excluded.status, "
          + "detail = excluded.detail, run_at = excluded.run_at"
        ).bind(project, box, status, str(body.detail, TEXT_MAX), t).run();
        return json(200, { ok: true, stored: 0, run: runOut(await readRun(env, project)) });
      }

      const rowsMax = cap((await settingsRows(env)).byKey, ROWS_MAX);
      if (rows.length > rowsMax) return bad(`rows must be at most ${rowsMax}`);
      const windowDays = count(body.window_days);
      if (windowDays === null || windowDays < 1) return bad("window_days must be a positive integer");
      const sharePct = count(body.share_pct);
      if (sharePct === null || sharePct < 1 || sharePct > 100) return bad("share_pct must be an integer in 1..100");
      const since = str(body.since, 64);
      const until = str(body.until, 64);
      if (!since || !until) return bad("since and until are required");
      const nums = {};
      for (const k of ["pr_merges", "other_commits", "files_total", "functions_total", "excluded"]) {
        nums[k] = count(body[k]);
        if (nums[k] === null) return bad(`${k} must be a non-negative integer`);
      }
      if (nums.files_total + nums.functions_total < rows.length) {
        return bad("files_total + functions_total must be at least the row count");
      }
      let repo = null;
      if (body.repo !== undefined && body.repo !== null && body.repo !== "") {
        if (typeof body.repo !== "string" || !REPO_RE.test(body.repo)) return bad("repo must be owner/name");
        repo = body.repo;
      }
      let sha = null;
      if (body.ref_sha !== undefined && body.ref_sha !== null && body.ref_sha !== "") {
        if (typeof body.ref_sha !== "string" || !SHA_RE.test(body.ref_sha)) return bad("ref_sha must be a hex sha");
        sha = body.ref_sha;
      }
      const seen = new Set();
      const clean = [];
      for (const r of rows) {
        const kind = r && typeof r.kind === "string" ? r.kind : "";
        if (!KINDS.has(kind)) return bad("each row needs a kind of file or function");
        const name = r && typeof r.name === "string" ? r.name : "";
        if (!name || name.length > NAME_MAX) return bad(`each row needs a name of at most ${NAME_MAX} characters`);
        const key = `${kind}\u0000${name}`;
        if (seen.has(key)) return bad(`${kind} ${name.slice(0, 200)} appears twice`);
        seen.add(key);
        const changed = count(r.changed_prs);
        if (changed === null || changed < 1) return bad("changed_prs must be a positive integer");
        if (changed > nums.pr_merges) return bad("changed_prs must be at most pr_merges");
        clean.push({ kind, name, changed });
      }

      await ensureAll(env);
      const nowMs = Date.parse(t);
      const today = day(nowMs);
      const yesterday = day(nowMs - DAY_MS);
      const old = await env.DB.prepare(
        "SELECT kind, name, first_seen_day, last_seen_day FROM hot_files WHERE project = ?1"
      ).bind(project).all();
      const firstOf = new Map();
      for (const o of old.results || []) {
        if (o.last_seen_day === today || o.last_seen_day === yesterday) firstOf.set(`${o.kind}\u0000${o.name}`, o.first_seen_day);
      }
      const values = clean.map((r) => [project, r.kind, r.name, r.changed, nums.pr_merges, sharePct, windowDays,
        since, until, sha, firstOf.get(`${r.kind}\u0000${r.name}`) || today, today, t]);

      const stmts = [env.DB.prepare("DELETE FROM hot_files WHERE project = ?1").bind(project)];
      for (let i = 0; i < values.length; i += ROWS_PER_INSERT) {
        const chunk = values.slice(i, i + ROWS_PER_INSERT);
        const ph = chunk.map((_, j) => `(${Array.from({ length: COLS }, (_, k) => `?${j * COLS + k + 1}`).join(", ")})`);
        // sql-ident-ok: ph is ?N placeholder tuples built from the chunk index
        stmts.push(env.DB.prepare(
          "INSERT INTO hot_files (project, kind, name, changed_prs, pr_merges, share_pct, window_days, since, until, "
          + `ref_sha, first_seen_day, last_seen_day, run_at) VALUES ${ph.join(", ")}`
        ).bind(...chunk.flat()));
      }
      stmts.push(env.DB.prepare(
        "INSERT INTO hot_file_runs (project, repo, box, status, detail, window_days, share_pct, since, until, ref_sha, "
        + "pr_merges, other_commits, files_total, functions_total, excluded_paths, rows_stored, run_at, last_ok_at) "
        + "VALUES (?1, ?2, ?3, 'ok', ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?16) "
        + "ON CONFLICT(project) DO UPDATE SET repo = excluded.repo, box = excluded.box, status = excluded.status, "
        + "detail = excluded.detail, window_days = excluded.window_days, share_pct = excluded.share_pct, "
        + "since = excluded.since, until = excluded.until, ref_sha = excluded.ref_sha, pr_merges = excluded.pr_merges, "
        + "other_commits = excluded.other_commits, files_total = excluded.files_total, "
        + "functions_total = excluded.functions_total, excluded_paths = excluded.excluded_paths, "
        + "rows_stored = excluded.rows_stored, run_at = excluded.run_at, last_ok_at = excluded.last_ok_at"
      ).bind(project, repo, box, str(body.detail, TEXT_MAX), windowDays, sharePct, since, until, sha,
        nums.pr_merges, nums.other_commits, nums.files_total, nums.functions_total, nums.excluded, values.length, t));
      await env.DB.batch(stmts);
      return json(200, { ok: true, stored: values.length, run: runOut(await readRun(env, project)) });
    },
  ],
];
