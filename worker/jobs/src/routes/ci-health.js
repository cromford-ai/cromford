// ci-health routes — BH-2633 (BH-2517.2): the newest CI minutes and runner-pool
// snapshot per repo, one row per (repo, metric).
//
// Writers: bin/ci-minutes-watch.sh (metric "minutes", one PUT per repo each
// tick) and bin/testhost-tick.sh cmd_ci_runners (metric "runners"), both through
// ci_health_put in bin/lib/jobs/cost.sh. Both pushes are best-effort: the lanes'
// own state files and pages come first.
//
// The table ships in schema.sql (BH-2631), which bin/harness-sync.sh applies
// before `wrangler deploy`; both handlers are d1Guarded so an unapplied table
// answers 503 "ci_health schema not applied", never a bodiless 500.

import { json, d1Guarded } from "../lib/http.js";
import { str } from "../lib/core.js";
import { bucketExpr, csvResponse } from "../lib/period.js";
import { fillSeries } from "../lib/log-query.js";
import { readRangeRequest, previousRange, numbers } from "../lib/ci-util-range.js";

const METRICS = ["minutes", "runners"];
const PAYLOAD_MAX_BYTES = 8192;
const LIST_CAP = 500;

function rowOut(r) {
  const out = { repo: r.repo, metric: r.metric, payload: null, box: r.box, as_of: r.as_of };
  // A stored value that does not parse is flagged, never dropped: only this
  // route's PUT writes the table, so it should not happen, and hiding the row
  // would make a repo look like it never reported.
  try { out.payload = JSON.parse(r.payload); } catch { out.payload_error = "unparseable"; }
  return out;
}

// ── GET /api/ci-health with a range (BH-9307, BH-9120.3) ─────────────────
// Rows whose as_of is in [from, to), optional repo. Every statement is fixed
// text joined with `+`; from, to, repo and the limit are `?` binds, in the
// order the fragments name them. Index: idx_ci_health_as_of
// (schema.d/202612041306-bh-9307-ci-health-as-of-index.sql); a repo filter
// can use the primary key (repo, metric).
const CH_PAGE = "SELECT repo, metric, payload, box, as_of FROM ci_health";
const CH_TOTALS = "SELECT COUNT(*) AS total, COUNT(DISTINCT repo) AS repos FROM ci_health";
const CH_RANGE = " WHERE as_of >= ? AND as_of < ?";
const CH_REPO = " AND repo = ?";
const CH_ORDER = " ORDER BY repo, metric LIMIT ?";
const CH_OLDEST = "SELECT MIN(as_of) AS oldest FROM ci_health";
const CH_CSV_COLUMNS = ["repo", "metric", "box", "as_of", "payload"];
const CH_TOTAL_KEYS = ["total", "repos"];

async function ciHealthRange(env, t, rr, repo) {
  const where = CH_RANGE + (repo ? CH_REPO : "");
  const binds = (r) => (repo ? [r.from, r.to, repo] : [r.from, r.to]);
  const { range, knobs } = rr;
  if (rr.format === "csv") {
    // sql-ident-ok: CH_PAGE, where and CH_ORDER are module-const SQL fragments with ? binds
    const res = await env.DB.prepare(CH_PAGE + where + CH_ORDER).bind(...binds(range), knobs.csv_row_cap + 1).all();
    return csvResponse(CH_CSV_COLUMNS, res.results || [], { cap: knobs.csv_row_cap, filename: "ci-health-" + range.from + ".csv" });
  }
  // sql-ident-ok: CH_PAGE, where and CH_ORDER are module-const SQL fragments with ? binds
  const reads = [env.DB.prepare(CH_PAGE + where + CH_ORDER).bind(...binds(range), LIST_CAP + 1).all()];
  // sql-ident-ok: CH_TOTALS and where are module-const SQL fragments with ? binds
  reads.push(env.DB.prepare(CH_TOTALS + where).bind(...binds(range)).first());
  reads.push(env.DB.prepare(CH_OLDEST).first());
  if (rr.compare) {
    // sql-ident-ok: CH_TOTALS and where are module-const SQL fragments with ? binds
    reads.push(env.DB.prepare(CH_TOTALS + where).bind(...binds(previousRange(range))).first());
  }
  if (rr.series) {
    // sql-ident-ok: bucketExpr is one of 3 fixed fragments over the literal column as_of; where is module-const
    reads.push(env.DB.prepare("SELECT " + bucketExpr(rr.series.series, "as_of") + " AS bucket, COUNT(*) AS n FROM ci_health" + where + " GROUP BY bucket")
      .bind(...binds(range)).all());
  }
  const res = await Promise.all(reads);
  const rows = res[0].results || [];
  let i = 3;
  return json(200, {
    rows: rows.slice(0, LIST_CAP).map(rowOut),
    as_of: t,
    truncated: rows.length > LIST_CAP,
    range,
    totals: numbers(res[1], CH_TOTAL_KEYS),
    oldest: (res[2] && res[2].oldest) || null,
    previous: rr.compare ? numbers(res[i++], CH_TOTAL_KEYS) : null,
    series: rr.series ? fillSeries(rr.series.buckets, res[i++].results) : null,
  });
}

export const routes = [
  [
    "PUT", "/api/ci-health",
    async ({ env, t, body }) => {
      const repo = str(body.repo, 256);
      if (!repo) return json(400, { error: "repo required" });
      const metric = body.metric;
      if (!METRICS.includes(metric)) return json(400, { error: `metric must be one of: ${METRICS.join(", ")}` });
      const payload = body.payload;
      if (payload === null || typeof payload !== "object" || Array.isArray(payload)) {
        return json(400, { error: "payload must be a JSON object" });
      }
      const s = JSON.stringify(payload);
      if (new TextEncoder().encode(s).length > PAYLOAD_MAX_BYTES) {
        return json(400, { error: `payload over ${PAYLOAD_MAX_BYTES} bytes serialised` });
      }
      const box = str(body.box, 128);
      return d1Guarded("ci_health", async () => {
        await env.DB.prepare(
          "INSERT INTO ci_health (repo, metric, payload, box, as_of) VALUES (?1, ?2, ?3, ?4, ?5) " +
          "ON CONFLICT(repo, metric) DO UPDATE SET payload=?3, box=?4, as_of=?5"
        ).bind(repo, metric, s, box, t).run();
        return json(200, { ok: true, row: { repo, metric, payload, box, as_of: t } });
      });
    },
  ],

  [
    "GET", "/api/ci-health",
    async ({ env, url, t }) => {
      const repo = str(url.searchParams.get("repo"), 256);
      const rr = await readRangeRequest(env, url, t);
      if (rr.err) return json(400, { error: rr.err });
      if (rr.range) return d1Guarded("ci_health", () => ciHealthRange(env, t, rr, repo));
      return d1Guarded("ci_health", async () => {
        // One past the cap, so `truncated` says the list really was cut.
        const res = repo
          ? await env.DB.prepare(
            "SELECT repo, metric, payload, box, as_of FROM ci_health WHERE repo=?1 ORDER BY metric LIMIT ?2"
          ).bind(repo, LIST_CAP + 1).all()
          : await env.DB.prepare(
            "SELECT repo, metric, payload, box, as_of FROM ci_health ORDER BY repo, metric LIMIT ?1"
          ).bind(LIST_CAP + 1).all();
        const rows = res.results || [];
        return json(200, { rows: rows.slice(0, LIST_CAP).map(rowOut), as_of: t, truncated: rows.length > LIST_CAP });
      });
    },
  ],
];
