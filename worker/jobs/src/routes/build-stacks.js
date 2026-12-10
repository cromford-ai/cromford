// build stacks routes — BH-9723 (Part B of BH-9582). One row per (repo, key):
// the build of <key> overlapped <blocker_key>'s work and was stacked on the
// blocker's branch, or held (schema.d/202612101533-bh-9723-build-stacks.sql).
// bin/lib/build-stack.sh is the only writer and reader, through the
// jobs-client verbs build-stacks-put / -get / -held-due.
//
// POST /api/build-stacks {repo, key, ticket_id?, blocker_key, blocker_pr?,
//   blocker_branch?, depth, status, hold_deadline_at?, recheck_at?, rechecks?}
//   Upsert on (repo, key); the repo is stored lower case. 200 {row}.
// GET /api/build-stacks?repo=<r>&key=<k>
//   200 {rows: [row] or [], truncated: false}.
// GET /api/build-stacks?repo=<r>&blocker_pr=<n>[&status=<s>]
//   200 {rows, truncated} ordered by id.
// GET /api/build-stacks/held-due?now=<iso>
//   The held rows whose recheck_at <= now < hold_deadline_at, oldest first,
//   every repo (a row past its deadline is the BH-9283 cap's, not a re-check).
//   200 {rows, truncated}.
// Both lists return at most build_stacks.list_max rows; truncated is true
// when more rows exist (the client treats a truncated list as unreadable).
// A bad field is 400 {error: <field>}.

import { json, d1Guarded } from "../lib/http.js";
import { settingsRows } from "../lib/settings-cache.js";
import { intSetting } from "./retention.js";

const REPO_RE = /^[A-Za-z0-9._-]{1,100}\/[A-Za-z0-9._-]{1,100}$/;
const KEY_RE = /^[A-Za-z0-9._-]{1,64}$/;
const BRANCH_RE = /^[A-Za-z0-9._/-]{0,200}$/;
const ISO_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/;
const STATUSES = new Set(["stacked", "retargeted", "replanned", "held"]);
// Field caps are input validation of a request body (the size of one text
// cell), not a limit on work, so they are not settings rows.
const TICKET_MAX = 64;
const DEPTH_MAX = 100;
// Fallback of the settings row build_stacks.list_max (seeded in
// schema.d/202612101533-bh-9723-build-stacks.sql).
const LIST_MAX_DEFAULT = 200;

const bad = (field) => json(400, { error: field });
const okKey = (v) => typeof v === "string" && KEY_RE.test(v) && v !== "." && v !== "..";
const okBranch = (v) => typeof v === "string" && BRANCH_RE.test(v) && !v.includes("..") && !v.startsWith("-");
const okIsoOrNull = (v) => v === null || v === undefined || (typeof v === "string" && ISO_RE.test(v));
const okInt = (v, min, max) => Number.isInteger(v) && v >= min && v <= max;

const COLS = "id, repo, key, ticket_id, blocker_key, blocker_pr, blocker_branch, depth, status, hold_deadline_at, recheck_at, rechecks, created_at, updated_at";

export const SQL = {
  upsert: `INSERT INTO build_stacks (repo, key, ticket_id, blocker_key, blocker_pr, blocker_branch, depth, status,
             hold_deadline_at, recheck_at, rechecks, created_at, updated_at)
           VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?12)
           ON CONFLICT (repo, key) DO UPDATE SET ticket_id=excluded.ticket_id, blocker_key=excluded.blocker_key,
             blocker_pr=excluded.blocker_pr, blocker_branch=excluded.blocker_branch, depth=excluded.depth,
             status=excluded.status, hold_deadline_at=excluded.hold_deadline_at, recheck_at=excluded.recheck_at,
             rechecks=excluded.rechecks, updated_at=excluded.updated_at`,
  byKey: `SELECT ${COLS} FROM build_stacks WHERE repo=?1 AND key=?2`,
  byBlocker: `SELECT ${COLS} FROM build_stacks WHERE repo=?1 AND blocker_pr=?2 ORDER BY id LIMIT ?3`,
  byBlockerStatus: `SELECT ${COLS} FROM build_stacks WHERE repo=?1 AND blocker_pr=?2 AND status=?3 ORDER BY id LIMIT ?4`,
  // A row past its hold_deadline_at (or with none) is not re-checked by
  // bs_recheck, which then leaves recheck_at where it is; such a row would stay
  // due for ever and, oldest first, take every recheck_per_drain slot.
  heldDue: `SELECT ${COLS} FROM build_stacks WHERE status='held' AND recheck_at<=?1 AND hold_deadline_at>?1 ORDER BY recheck_at LIMIT ?2`,
};

const bodyOf = (body) => (body && typeof body === "object" ? body : {});
const listMax = async (env) => intSetting((await settingsRows(env)).byKey, "build_stacks.list_max", LIST_MAX_DEFAULT, 1, 100000);
// One row past the cap tells a full list from a cut one.
const capped = (rows, max) => json(200, { rows: rows.slice(0, max), truncated: rows.length > max });

export const routes = [
  [
    "POST", "/api/build-stacks",
    async ({ env, t, body }) => {
      const b = bodyOf(body);
      if (typeof b.repo !== "string" || !REPO_RE.test(b.repo)) return bad("repo");
      if (!okKey(b.key)) return bad("key");
      const ticket = b.ticket_id === undefined ? null : b.ticket_id;
      if (ticket !== null && (typeof ticket !== "string" || ticket.length > TICKET_MAX)) return bad("ticket_id");
      if (!okKey(b.blocker_key)) return bad("blocker_key");
      const pr = b.blocker_pr === undefined ? null : b.blocker_pr;
      if (pr !== null && !okInt(pr, 1, 2 ** 31)) return bad("blocker_pr");
      const branch = b.blocker_branch === undefined || b.blocker_branch === null ? "" : b.blocker_branch;
      if (!okBranch(branch)) return bad("blocker_branch");
      if (!okInt(b.depth, 0, DEPTH_MAX)) return bad("depth");
      if (!STATUSES.has(b.status)) return bad("status");
      if (!okIsoOrNull(b.hold_deadline_at)) return bad("hold_deadline_at");
      if (!okIsoOrNull(b.recheck_at)) return bad("recheck_at");
      const rechecks = b.rechecks === undefined ? 0 : b.rechecks;
      if (!okInt(rechecks, 0, 100000)) return bad("rechecks");
      const repo = b.repo.toLowerCase();
      return d1Guarded("build_stacks", async () => {
        await env.DB.prepare(SQL.upsert).bind(repo, b.key, ticket, b.blocker_key, pr, branch, b.depth, b.status,
          b.hold_deadline_at ?? null, b.recheck_at ?? null, rechecks, t).run();
        const row = await env.DB.prepare(SQL.byKey).bind(repo, b.key).first();
        if (!row) return json(503, { error: "build_stacks upsert left no row" });
        return json(200, { row });
      });
    },
  ],
  [
    "GET", "/api/build-stacks/held-due",
    async ({ env, url }) => {
      const now = url.searchParams.get("now");
      if (typeof now !== "string" || !ISO_RE.test(now)) return bad("now");
      return d1Guarded("build_stacks", async () => {
        const max = await listMax(env);
        return capped((await env.DB.prepare(SQL.heldDue).bind(now, max + 1).all()).results || [], max);
      });
    },
  ],
  [
    "GET", "/api/build-stacks",
    async ({ env, url }) => {
      const repoIn = url.searchParams.get("repo");
      if (typeof repoIn !== "string" || !REPO_RE.test(repoIn)) return bad("repo");
      const repo = repoIn.toLowerCase();
      const key = url.searchParams.get("key");
      if (key !== null) {
        if (!okKey(key)) return bad("key");
        return d1Guarded("build_stacks", async () => {
          const row = await env.DB.prepare(SQL.byKey).bind(repo, key).first();
          return json(200, { rows: row ? [row] : [], truncated: false });
        });
      }
      const prIn = url.searchParams.get("blocker_pr");
      if (prIn === null) return bad("key");
      if (!/^[1-9][0-9]{0,9}$/.test(prIn)) return bad("blocker_pr");
      const status = url.searchParams.get("status");
      if (status !== null && !STATUSES.has(status)) return bad("status");
      return d1Guarded("build_stacks", async () => {
        const max = await listMax(env);
        const stmt = status === null
          ? env.DB.prepare(SQL.byBlocker).bind(repo, Number(prIn), max + 1)
          : env.DB.prepare(SQL.byBlockerStatus).bind(repo, Number(prIn), status, max + 1);
        return capped((await stmt.all()).results || [], max);
      });
    },
  ],
];
