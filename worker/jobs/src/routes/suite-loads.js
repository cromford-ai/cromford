// suite-loads routes — the files each suite really loaded (BH-11459 C0).
//
// The nightly full-corpus run reads each suite's xtrace (bin/suite-loads.sh
// extract) and stores the result on that suite's own ledger row:
// suite_results.loads (src/lib/core.d/bh-11459-suite-loads.js). No new table.
//
//   PUT  /api/suite-results/loads       {repo, ctx, items:[{suite, fingerprint, loads}]}
//        class ci only (403 for a builder). It UPDATEs rows `record suite
//        results` already wrote and never inserts one: an item with no row is
//        counted `missing`. A value over max_loads_bytes is `too_big` and not
//        stored. Answers {ok, updated, missing, too_big, max_items, timeout_s};
//        the last two are the knobs the poster uses for its next request.
//   POST /api/suite-results/loads/hits  {repo, ctx, suites[], paths[], max_age_days}
//        any ledger credential. For each asked suite, the newest row with a
//        value inside the window: {suite, fingerprint, head_sha, at, partial,
//        closure[], hits[]}, where hits are the asked paths that are whole
//        lines of the value. Plus recorded_total, the recorded suites of
//        (repo, ctx) in the window. The loads text never goes back.
//
// Both routes sit in OPEN_ROUTES with the suite-results family (CI holds no
// HARNESS_SECRET) and check credentialClass() before they read the body. The
// suite-reuse lookup and its reds read status, ok_at and fails, never loads,
// so a PUT here cannot change a reuse answer.
import { json, readBody, d1Guarded } from "../lib/http.js";
import { ensureTable, ensureColumns, isoPlusSeconds } from "../lib/core.js";
import { credentialClass, validateHead, validateItems, SUITE_RE } from "../lib/suite-results.js";
import { intSetting } from "./retention.js";

// The code fallbacks of the settings rows lib.suite-loads.<name>
// (schema.d/202612101425-bh-11459-suite-loads.sql seeds the same values), and
// the range each row must hold; a row outside it reads as the fallback.
export const LOADS_KNOB_DEFAULTS = {
  record: 1, put_max_items: 200, max_loads_bytes: 262144,
  hits_max_suites: 4000, hits_max_paths: 500, post_timeout_s: 30,
};
const KNOB_RANGES = {
  record: [0, 1], put_max_items: [1, 1500], max_loads_bytes: [1, 1048576],
  hits_max_suites: [1, 20000], hits_max_paths: [1, 10000], post_timeout_s: [1, 600],
};
const KNOB_NAMES = Object.keys(LOADS_KNOB_DEFAULTS);
const knobKey = (name) => `lib.suite-loads.${name}`;
const KNOBS_SQL = `SELECT key, value FROM settings WHERE key IN (${KNOB_NAMES.map((_, i) => `?${i + 1}`).join(", ")})`;

// readLoadsKnobs(db) — every knob, from its row or its fallback. A settings
// read that throws is the fallbacks: recording is data collection only, and
// the write below fails on its own if the database is down.
export async function readLoadsKnobs(db) {
  let rows = [];
  try {
    rows = (await db.prepare(KNOBS_SQL).bind(...KNOB_NAMES.map(knobKey)).all()).results || [];
  } catch {
    rows = [];
  }
  const byKey = new Map(rows.map((r) => [r.key, r]));
  const out = {};
  for (const n of KNOB_NAMES) out[n] = intSetting(byKey, knobKey(n), LOADS_KNOB_DEFAULTS[n], ...KNOB_RANGES[n]);
  return out;
}

// A primary-key seek per item (repo, ctx, class, suite, fingerprint). Binds:
// ?1 loads ?2 repo ?3 ctx ?4 suite ?5 fingerprint.
export const UPDATE_SQL = `UPDATE suite_results SET loads = ?1
  WHERE repo = ?2 AND ctx = ?3 AND class = 'ci' AND suite = ?4 AND fingerprint = ?5`;

// The newest recorded row per asked suite in the window (SQLite returns the
// bare columns of the MAX(updated_at) row). Binds: ?1 repo ?2 ctx ?3 cutoff
// ?4 suites JSON. idx_suite_results_loads serves it.
export const HITS_SQL = `SELECT suite, fingerprint, head_sha, loads, MAX(updated_at) AS at
  FROM suite_results
  WHERE repo = ?1 AND ctx = ?2 AND loads IS NOT NULL AND updated_at >= ?3
    AND suite IN (SELECT value FROM json_each(?4))
  GROUP BY suite ORDER BY suite`;
// Binds: ?1 repo ?2 ctx ?3 cutoff. A covering read of the same index.
export const TOTAL_SQL = `SELECT COUNT(DISTINCT suite) AS n FROM suite_results
  WHERE repo = ?1 AND ctx = ?2 AND loads IS NOT NULL AND updated_at >= ?3`;

const unauthorized = () => json(401, { error: "unauthorized" });
const byteLength = (s) => new TextEncoder().encode(s).length;

// hitRow(row, asked) — the answer row: never the loads text itself.
export function hitRow(row, asked) {
  const lines = String(row.loads).split("\n");
  const have = new Set(lines);
  return {
    suite: row.suite, fingerprint: row.fingerprint, head_sha: row.head_sha ?? null, at: row.at,
    partial: lines.some((l) => l.startsWith("@partial\t")),
    closure: lines.filter((l) => l.startsWith("@closure\t")).map((l) => l.slice("@closure\t".length)),
    hits: asked.filter((p) => have.has(p)),
  };
}

export const routes = [
  [
    "PUT", "/api/suite-results/loads",
    async ({ req, env }) => {
      const cls = credentialClass(req, env);
      if (!cls) return unauthorized();
      if (cls !== "ci") return json(403, { error: "the load record is written by the ci credential only" });
      const body = await readBody(req);
      const head = validateHead(body, ["repo", "ctx"]);
      if (head) return json(400, { error: head });
      if (!Array.isArray(body.items)) return json(400, { error: "items must be an array" });
      const k = await readLoadsKnobs(env.DB);
      if (k.record === 0) return json(200, { ok: true, off: true, max_items: k.put_max_items, timeout_s: k.post_timeout_s });
      if (body.items.length > k.put_max_items) {
        return json(413, { error: `too many items (${body.items.length} > ${k.put_max_items})`, max_items: k.put_max_items });
      }
      const bad = validateItems(body.items);
      if (bad) return json(400, { error: bad });
      for (let i = 0; i < body.items.length; i++) {
        if (typeof body.items[i].loads !== "string") return json(400, { error: `items[${i}].loads must be a string` });
      }
      return d1Guarded("suite_results", async () => {
        await ensureTable(env, "suite_results");
        await ensureColumns(env, "suite_results");
        let tooBig = 0;
        const stmts = [];
        for (const it of body.items) {
          if (byteLength(it.loads) > k.max_loads_bytes) { tooBig++; continue; }
          stmts.push(env.DB.prepare(UPDATE_SQL).bind(it.loads, body.repo, body.ctx, it.suite, it.fingerprint));
        }
        const res = stmts.length ? await env.DB.batch(stmts) : [];
        const updated = res.filter((r) => Number(r?.meta?.changes) > 0).length;
        return json(200, {
          ok: true, updated, missing: stmts.length - updated, too_big: tooBig,
          max_items: k.put_max_items, timeout_s: k.post_timeout_s,
        });
      });
    },
  ],

  [
    "POST", "/api/suite-results/loads/hits",
    async ({ req, env, t }) => {
      const cls = credentialClass(req, env);
      if (!cls) return unauthorized();
      const body = await readBody(req);
      const head = validateHead(body, ["repo", "ctx"]);
      if (head) return json(400, { error: head });
      const { suites, paths, max_age_days: days } = body;
      if (!Array.isArray(suites) || !suites.every((s) => typeof s === "string" && SUITE_RE.test(s))) {
        return json(400, { error: `suites must be an array of paths matching ${SUITE_RE}` });
      }
      if (!Array.isArray(paths) || !paths.every((p) => typeof p === "string" && p !== "" && !/[\n\t]/.test(p))) {
        return json(400, { error: "paths must be an array of one-line strings" });
      }
      if (!Number.isSafeInteger(days) || days < 1) return json(400, { error: "max_age_days must be a positive integer" });
      const k = await readLoadsKnobs(env.DB);
      if (suites.length > k.hits_max_suites) return json(413, { error: `too many suites (${suites.length} > ${k.hits_max_suites})`, max_suites: k.hits_max_suites });
      if (paths.length > k.hits_max_paths) return json(413, { error: `too many paths (${paths.length} > ${k.hits_max_paths})`, max_paths: k.hits_max_paths });
      let cutoff;
      try { cutoff = isoPlusSeconds(t, -days * 86400); } catch { return json(400, { error: "max_age_days is out of range" }); }
      const asked = [...new Set(paths)];
      return d1Guarded("suite_results", async () => {
        await ensureTable(env, "suite_results");
        await ensureColumns(env, "suite_results");
        // Two independent reads, one D1 round trip.
        const [rows, total] = await env.DB.batch([
          env.DB.prepare(HITS_SQL).bind(body.repo, body.ctx, cutoff, JSON.stringify(suites)),
          env.DB.prepare(TOTAL_SQL).bind(body.repo, body.ctx, cutoff),
        ]);
        return json(200, {
          max_age_days: days,
          recorded_total: Number(total.results?.[0]?.n ?? 0),
          rows: (rows.results || []).map((r) => hitRow(r, asked)),
        });
      });
    },
  ],
];
