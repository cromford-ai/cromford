// The period path of GET /api/metrics/dora (the DORA part of #9306):
// ?from=&to=, ?series=hour|day|week and ?format=csv. routes/dora.js sends a
// request here when it carries one of RANGE_PARAMS; a request with none runs
// the route's own body, whose statements and payload stay as they were.
//
// The statements below are NEW literals, not edits of the route's: the route's
// seven are pinned verbatim by worker/jobs/test/fixtures/hot-statements.bh-9076.json.
// Each range read has an exclusive upper bound (`<?2`) and a LIMIT bound to
// mc.period.csv_row_cap + 1: one extra row tells "at the cap" from "over the
// cap", and a read over the cap names itself in `gaps` (D12).
//
// Three reads have no upper bound, because the fact they look for can be
// written after `to`: `artifacts` (its updated_at moves on every upsert), and
// `laterMerges` / `laterDeploys`, the look-ahead that finds the restore of a
// failure and the deploy of a merge near the end of a closed range. They read
// in time order from their start, so the rows nearest the range survive the
// LIMIT, and computeDora counts none of the look-ahead rows.
//
// computeDora's percentiles cannot be summed, so the series is computed here
// in JS over the same rows, never by a GROUP BY per bucket.

import { json } from "./http.js";
import { ensureColumns, computeDora, doraStats } from "./core.js";
import { parseRange, readPeriodKnobs, csvResponse } from "./period.js";
import { readTicketToMerge, ticketToMerge } from "./ticket-to-merge.js";
import { firstGiven, seriesParam, formatParam } from "./log-query.js";

// The params that send a request to the period path.
export const RANGE_PARAMS = Object.freeze(["from", "to", "series", "format"]);
// The params that mean something only with a range.
const NEEDS_RANGE = ["series", "format"];

// The CSV of a DORA period: one row per merged PR, the columns of
// computeDora's per-merge row. Numbers stay raw (seconds, not "2h").
export const DORA_CSV_COLUMNS = Object.freeze([
  "pr", "repo", "number", "project", "merged_at", "deployed_at", "lead_s",
  "lead_basis", "lead_end", "approval_to_merge_s", "job_id", "ticket_id",
]);

// The attribution read looks this far behind `from`, as the no-range path
// looks behind its window: a PR merged in the range can belong to a job opened
// well before it. The same 60 days as routes/dora.js, not a new limit.
const ATTR_LOOKBACK_MS = 60 * 86400000;

const SQL = {
  merges: `SELECT key, status, job_id, created_at, updated_at FROM ledgers
            WHERE kind='merge' AND status='merged' AND created_at>=?1 AND created_at<?2
            ORDER BY created_at DESC LIMIT ?3`,
  artifacts: `SELECT a.artifact_kind AS artifact_kind, a.artifact_ref AS artifact_ref,
                  a.job_id AS job_id, a.created_at AS created_at, a.updated_at AS updated_at,
                  j.project AS project, j.ticket_id AS ticket_id, j.created_at AS job_created_at,
                  j.kind AS job_kind
             FROM job_artifacts a JOIN jobs j ON j.id=a.job_id
            WHERE a.artifact_kind IN ('pr_url','verdict') AND a.updated_at>=?1
            ORDER BY a.updated_at LIMIT ?2`,
  outcomes: `SELECT repo, pr, outcome, day, created_at FROM outcome_metrics
            WHERE created_at>=?1 AND created_at<?2 ORDER BY created_at DESC LIMIT ?3`,
  deploys: `SELECT key, status, detail, created_at, updated_at FROM ledgers
            WHERE kind='deploy' AND created_at>=?1 AND created_at<?2
            ORDER BY created_at DESC LIMIT ?3`,
  laterMerges: `SELECT key, created_at FROM ledgers
            WHERE kind='merge' AND status='merged' AND created_at>=?1
            ORDER BY created_at LIMIT ?2`,
  laterDeploys: `SELECT key, status, detail, created_at FROM ledgers
            WHERE kind='deploy' AND status='verified' AND created_at>=?1
            ORDER BY created_at LIMIT ?2`,
  launches: `SELECT project, ticket_id, MIN(issue_created_at) AS issue_created_at,
                      MIN(first_spawn_at) AS first_spawn_at
                 FROM jobs
                WHERE kind='build' AND issue_created_at IS NOT NULL
                  AND first_spawn_at IS NOT NULL AND first_spawn_at>=?1 AND first_spawn_at<?2
                GROUP BY project, ticket_id LIMIT ?3`,
  // pr_state and merge_queue are CURRENT state, not history: a pr_state row is
  // overwritten on each transition, and merge_queue maps repo -> project. So
  // every range reads the same rows, with the route's own statements.
  prStates: `SELECT key, status, created_at, updated_at FROM ledgers
            WHERE kind='pr_state' ORDER BY updated_at DESC LIMIT 2000`,
  repoMap: `SELECT DISTINCT project, repo FROM merge_queue WHERE repo IS NOT NULL LIMIT 500`,
  // The earliest merge on record, for the period picker's "data from" note.
  oldest: "SELECT MIN(created_at) AS oldest FROM ledgers WHERE kind='merge' AND status='merged'",
};

const isoOf = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");

// The gap of a read that came back over the cap: the figures that use it
// describe the `kept` rows, not all of them.
function cappedGap(metric, read, cap, kept = "newest") {
  return {
    metric: `${metric} — PARTIAL`,
    missing: `the rows beyond the ${cap}-row cap on the ${read} read (mc.period.csv_row_cap)`,
    why: `the ${read} read came back over the cap, so the figures that use it describe the ${kept} rows rather than all of them`,
    would_need: "a shorter range or a ?project=",
  };
}

// doraSeries(detail, {series, buckets}) -> {merges, lead_time_p50_s,
// change_failure_rate, time_to_restore_p50_s}, each [{bucket, value}] over
// every bucket. A bucket with no sample is null, never 0.
//   merges                count of merges whose merge instant is in the bucket
//   lead_time_p50_s       p50 of those merges' lead_s (null lead_s is no sample)
//   change_failure_rate   distinct failure keys recorded in the bucket ÷ merges
//                         in the bucket (null when the bucket has no merge)
//   time_to_restore_p50_s p50 of ttr_s of the failures recorded in the bucket
// A row goes in the last bucket label that is <= its ISO-second string. The
// labels sort as text (hour YYYY-MM-DDTHH:00:00Z, day and Monday week
// YYYY-MM-DD), and a row before the first label is in no bucket.
export function doraSeries(detail, { buckets }) {
  const slot = (ms) => {
    if (!Number.isFinite(ms)) return -1;
    const iso = isoOf(Math.floor(ms / 1000) * 1000);
    let lo = 0, hi = buckets.length - 1, at = -1;
    while (lo <= hi) {
      const mid = (lo + hi) >> 1;
      if (buckets[mid] <= iso) { at = mid; lo = mid + 1; } else hi = mid - 1;
    }
    return at;
  };
  const merges = buckets.map(() => 0);
  const leads = buckets.map(() => []);
  const failKeys = buckets.map(() => new Set());
  const ttrs = buckets.map(() => []);
  for (const c of (detail && detail.changes) || []) {
    const i = slot(c.merged_ms);
    if (i < 0) continue;
    merges[i] += 1;
    if (c.lead_s !== null && c.lead_s !== undefined) leads[i].push(c.lead_s);
  }
  for (const f of (detail && detail.failures) || []) {
    const i = slot(f.at);
    if (i >= 0) failKeys[i].add(f.key);
  }
  for (const r of (detail && detail.restores) || []) {
    const i = slot(r.at);
    if (i >= 0 && r.ttr_s !== null && r.ttr_s !== undefined) ttrs[i].push(r.ttr_s);
  }
  const p50 = (xs) => (xs.length ? doraStats(xs).p50_s : null);
  const out = (fn) => buckets.map((b, i) => ({ bucket: b, value: fn(i) }));
  return {
    merges: out((i) => (merges[i] ? merges[i] : null)),
    lead_time_p50_s: out((i) => p50(leads[i])),
    change_failure_rate: out((i) => (merges[i] ? Number((failKeys[i].size / merges[i]).toFixed(4)) : null)),
    time_to_restore_p50_s: out((i) => p50(ttrs[i])),
  };
}

// doraRange({env, url, t}) -> the Response of the period path. Order of work:
// ensureColumns, ONE knob read, every param validated (a 400 reads no table
// after the knob read), then the range reads (and `oldest`, JSON only) in one
// Promise.all. `days` is ignored; `project` filters as on the no-range path.
// `ticket_to_merge=1` adds one read and one key (BH-11921); a CSV has no such
// column, so a CSV request does not run the read.
export async function doraRange({ env, url, t }) {
  const sp = url.searchParams;
  if (!sp.has("from") && !sp.has("to")) {
    const needs = firstGiven(sp, NEEDS_RANGE);
    if (needs) return json(400, { error: `${needs} needs a from/to range` });
  }
  await ensureColumns(env, "jobs");
  const knobs = await readPeriodKnobs(env);
  const range = parseRange(sp, knobs, Date.parse(t));
  if (range.error) return json(400, { error: range.error });
  const series = seriesParam(sp, range, knobs.max_buckets);
  if (series.err) return json(400, { error: series.err });
  const format = formatParam(sp);
  if (format.err) return json(400, { error: format.err });

  const wantProject = (sp.get("project") || "").trim() || null;
  const fromMs = Date.parse(range.from);
  const toMs = Date.parse(range.to);
  const csv = format.v === "csv";
  const cap = knobs.csv_row_cap;
  const take = cap + 1;
  const read = (sql, from) => env.DB.prepare(sql).bind(from, range.to, take).all();
  const readOn = (sql, from) => env.DB.prepare(sql).bind(from, take).all();

  const [merges, artifacts, outcomes, deploys, laterMerges, laterDeploys, launchRead, states, queues, oldestRow, ttmRead] = await Promise.all([
    read(SQL.merges, range.from),
    readOn(SQL.artifacts, isoOf(fromMs - ATTR_LOOKBACK_MS)),
    read(SQL.outcomes, range.from),
    read(SQL.deploys, range.from),
    // A CSV row has no restore in it, so a CSV does not look for one.
    csv ? { results: [] } : readOn(SQL.laterMerges, range.to),
    readOn(SQL.laterDeploys, range.to),
    // Its own try/catch, as on the no-range path: the only read that touches
    // columns a box's D1 may have been ALTERed into moments ago.
    (async () => {
      try {
        const r = await read(SQL.launches, range.from);
        return { rows: r.results || [], error: null };
      } catch (e) {
        return { rows: null, error: String((e && e.message) || e) };
      }
    })(),
    env.DB.prepare(SQL.prStates).all(),
    env.DB.prepare(SQL.repoMap).all(),
    csv ? null : env.DB.prepare(SQL.oldest).first(),
    // Its own try/catch, as on the no-range path.
    !csv && sp.get("ticket_to_merge") === "1" ? (async () => {
      try {
        return { rows: await readTicketToMerge(env.DB, range.from, { until: range.to, limit: take }), error: null };
      } catch (e) {
        return { rows: null, error: String((e && e.message) || e) };
      }
    })() : null,
  ]);

  const rows = {
    merges: merges.results || [],
    // Newest first, as the no-range path reads them: the first pr_url row of a
    // repo names its project.
    artifacts: (artifacts.results || []).slice().reverse(),
    outcomes: outcomes.results || [],
    deploys: deploys.results || [],
    laterMerges: laterMerges.results || [],
    laterDeploys: laterDeploys.results || [],
  };
  const ttmFor = (project) => {
    if (!ttmRead) return null;
    if (ttmRead.rows === null) return { error: ttmRead.error };
    return ticketToMerge(project ? ttmRead.rows.filter((r) => r.project === project) : ttmRead.rows);
  };
  const compute = (project) => computeDora({
    days: (toMs - fromMs) / 86400000, since: range.from, now: toMs, project,
    merges: rows.merges,
    artifacts: rows.artifacts,
    outcomes: rows.outcomes,
    prStates: states.results || [],
    repoMap: queues.results || [],
    deploys: rows.deploys,
    laterMerges: rows.laterMerges,
    laterDeploys: rows.laterDeploys,
    ticketToMerge: ttmFor(project),
    launches: launchRead.rows,
    launchesError: launchRead.error,
    // The legacy flag names the 3000 cap of the no-range path; the gap below
    // names this path's cap instead.
    launchesCapped: false,
    detail: true,
  });
  const { detail, ...payload } = compute(wantProject);

  if (csv) {
    const changes = [...detail.changes].sort((a, b) => b.merged_ms - a.merged_ms);
    const res = csvResponse(DORA_CSV_COLUMNS, changes, { cap, filename: `dora-${range.from}.csv` });
    // csvResponse marks a cut only when it gets over `cap` rows. A merges
    // read that came back over the cap is a cut too, even when a project
    // filter left fewer rows.
    if (rows.merges.length <= cap || changes.length > cap) return res;
    return new Response(`${await res.text()}# truncated at ${cap}\r\n`, { status: res.status, headers: res.headers });
  }

  // APPENDED: the console reads gaps[0] as the deploy gap.
  const over = [
    ["merges", "merges"], ["artifacts", "attribution", "earliest"], ["outcomes", "change failure"], ["deploys", "deploys"],
    ["laterMerges", "time to restore after the period", "earliest"],
    ["laterDeploys", "lead time (to deploy) after the period", "earliest"],
  ].filter(([k]) => rows[k].length > cap).map(([k, metric, kept]) => cappedGap(metric, k, cap, kept));
  if (launchRead.rows !== null && launchRead.rows.length > cap) over.push(cappedGap("launch lead time", "launch", cap));
  if (ttmRead && ttmRead.rows !== null && ttmRead.rows.length > cap) over.push(cappedGap("ticket to merge", "ticket to merge", cap));
  if (over.length) payload.gaps = [...payload.gaps, ...over];

  const out = {
    ...payload,
    range: { from: range.from, to: range.to },
    oldest: (oldestRow && oldestRow.oldest) || null,
    // Every project of the range, with or without ?project=: the screen's
    // project chips. A filtered answer alone would name only the picked one.
    project_names: (wantProject ? compute(null) : payload).projects
      .map((p) => p.project).filter(Boolean).sort(),
    // The slowest changes over ALL projects. projects[].slowest stops at 10
    // each, so a top list built from it can miss the 11th of one project.
    slowest: detail.changes.filter((c) => c.lead_s !== null)
      .sort((a, b) => b.lead_s - a.lead_s)
      .slice(0, knobs.report_top_rows)
      .map(({ merged_ms, ...keep }) => keep),
  };
  if (series.v) out.series = doraSeries(detail, series.v);
  return json(200, { ...out, as_of: t });
}
