// Cloudflare Pages Function: /api/outcomes/* -> the harness-jobs worker's
// metrics + review-gate tables.
//
// The OUTCOMES screen asks one question the rest of Mission Control does not:
// did the work HOLD? Its answer is spread over five tables in harness-jobs —
// outcome_metrics (what came back), ledgers kind=merge (what we landed),
// pr_costs (what each landing cost), burn_days (what the fleet burns), and
// review_gate (which repos the steering rule has parked). The screen needs all
// five at once to say anything true, so this function fans out ONCE and hands
// back one payload rather than making the browser open five same-origin polls
// that can each land in a different second.
//
// GET-ONLY, AND THAT IS THE POINT. The coord proxy next door forwards a PUT for
// the pause flags because the console legitimately toggles them. Nothing on the
// outcomes screen writes: a dashboard that could flip its own gate would be a
// second, unreviewed merge path. Every other method is 405 here, so that
// property is enforced by the runtime and not by the UI's good manners.
//
// AUTHORISATION IS DELEGATED, ON PURPOSE — same rule as functions/api/coord/
// and functions/api/ideas/. The `dash` cookie is minted and validated by the
// console worker and this function does not learn its shape; the incoming
// cookie is presented to the console worker's own authed endpoint and only a
// 200 buys the read. One definition of "signed in", and rotating DASH_SECRET
// revokes this in the same moment. The helper is inlined rather than shared
// with coord for the reason that file already gives: a copied 20 lines is
// cheaper than a merge conflict in the jobs proxy.
//
// Env this needs (Pages project -> Settings -> Environment variables):
//   HARNESS_SECRET  — same value as the boxes' env/global.env
// Without it every call answers 503 with that in the body, rather than 401ing
// as though the operator were signed out.

import { PERIOD_FALLBACKS, parseRange } from '../../_lib/period.js';

const JOBS = 'https://harness-jobs.operator.workers.dev';
const CONSOLE = 'https://harness-console.operator.workers.dev';
const AUTH_PROBE = '/api/dash/fleet';

const seen = new Map();
const TTL_MS = 60000;

async function signedIn(cookie) {
  if (!cookie) return false;
  const now = Date.now();
  const hit = seen.get(cookie);
  if (hit && now - hit.at < TTL_MS) return hit.ok;
  let ok = false;
  try {
    const res = await fetch(CONSOLE + AUTH_PROBE, { headers: { cookie }, redirect: 'manual' });
    ok = res.status === 200;
  } catch {
    // The console being unreachable is NOT a grant. It fails closed: an
    // operator sees "could not verify the session", never someone else's data.
    ok = false;
  }
  seen.set(cookie, { ok, at: now });
  return ok;
}

// The five reads, and the key each one's rows arrive under. Limits are stated
// here rather than passed in: this is a fleet-wide dashboard on a 60s refresh,
// not a pagination surface, and a caller-supplied limit would be one more thing
// that can quietly ask for 100x the payload.
const READS = [
  ['outcomes', '/api/metrics/outcomes?limit=500', 'outcomes'],
  ['merges', '/api/ledger?kind=merge&limit=500', 'ledgers'],
  ['pr_costs', '/api/metrics/pr-costs?limit=500', 'pr_costs'],
  ['burn_days', '/api/metrics/burn?days=90', 'burn_days'],
  ['gates', '/api/review-gate', 'gates']
];

// ── the period (BH-9306, BH-9120.2) ─────────────────────────────────────
// With ?from= (or ?to=) the four time-stamped reads answer one [from, to)
// window, each with totals, oldest and, when asked, the previous period's
// totals (compare=1) and a series (series=hour|day|week). The range is
// checked here first (functions/_lib/period.js parseRange, the mc.period.*
// knobs), so a bad one is a 400 before any table read. The worker checks it
// again; this check only saves the five reads.
//
// review_gate is current state, not history: each repo has one row that the
// detector rewrites, so it takes no range and is read as before.
//
// format=csv&table=<one of RANGED_READS> proxies that one read's CSV
// (every row of the filter, up to mc.period.csv_row_cap).
const RANGED_READS = {
  outcomes: ['/api/metrics/outcomes?limit=500', 'outcomes'],
  merges: ['/api/ledger?kind=merge&limit=500', 'ledgers'],
  pr_costs: ['/api/metrics/pr-costs?limit=500', 'pr_costs'],
  // `days` is the unranged window; the range replaces it.
  burn_days: ['/api/metrics/burn', 'burn_days']
};
const SERIES = ['hour', 'day', 'week'];
const RANGE_ONLY = ['series', 'compare', 'format', 'table'];
const KNOB_INT = { max_range_days: [1, 3660] };

// The mc.period.* knobs, one fetch per ranged request, the way
// functions/api/cockpit/ reads them. A failed fetch uses PERIOD_FALLBACKS.
async function periodKnobs(headers) {
  const out = { ...PERIOD_FALLBACKS };
  try {
    const res = await fetch(`${JOBS}/api/period/knobs`, { headers });
    if (res.status !== 200) return out;
    const k = ((await res.json()) || {}).knobs || {};
    for (const [name, [lo, hi]] of Object.entries(KNOB_INT)) {
      if (Number.isInteger(k[name]) && k[name] >= lo && k[name] <= hi) out[name] = k[name];
    }
  } catch { /* the fallbacks */ }
  return out;
}

// rangeQuery(url, headers) -> null (no range param), {error} or {qs, range,
// csv: null | table}. qs is the query every ranged read gets.
async function rangeQuery(url, headers) {
  const sp = url.searchParams;
  if (!sp.has('from') && !sp.has('to')) {
    const needs = RANGE_ONLY.find((k) => sp.has(k));
    return needs ? { error: `${needs} needs a from/to range` } : null;
  }
  const knobs = await periodKnobs(headers);
  const range = parseRange(url, knobs, Date.now());
  if (range.error) return { error: range.error };
  const q = new URLSearchParams({ from: range.from, to: range.to });
  if (sp.has('series')) {
    if (!SERIES.includes(sp.get('series'))) return { error: `series must be one of ${SERIES.join('|')}` };
    q.set('series', sp.get('series'));
  }
  if (sp.has('compare') && sp.get('compare') !== '') {
    if (sp.get('compare') !== '1') return { error: 'compare must be 1' };
    q.set('compare', '1');
  }
  let csv = null;
  if (sp.has('format')) {
    if (sp.get('format') !== 'csv') return { error: 'format must be csv' };
    csv = sp.get('table');
    if (!Object.prototype.hasOwnProperty.call(RANGED_READS, csv)) {
      return { error: `table must be one of ${Object.keys(RANGED_READS).join('|')}` };
    }
  } else if (sp.has('table')) {
    return { error: 'table needs format=csv' };
  }
  return { qs: q.toString(), range, csv };
}

const withQs = (path, qs) => `${path}${path.includes('?') ? '&' : '?'}${qs}`;

export async function onRequest(context) {
  const { request, env } = context;

  if (!env.HARNESS_SECRET) {
    return new Response(JSON.stringify({
      error: 'HARNESS_SECRET is not set on this Pages project — the outcomes view cannot authenticate to harness-jobs'
    }), { status: 503, headers: { 'content-type': 'application/json' } });
  }

  const cookie = request.headers.get('cookie') || '';
  if (!(await signedIn(cookie))) {
    // The same shape src/api.js already treats as "not signed in".
    return new Response(JSON.stringify({ error: 'unauthorized' }), {
      status: 403, headers: { 'content-type': 'application/json' }
    });
  }

  if (request.method !== 'GET') {
    return new Response(JSON.stringify({ error: `method ${request.method} not allowed — the outcomes view is read-only` }), {
      status: 405, headers: { 'content-type': 'application/json' }
    });
  }

  const headers = { authorization: `Bearer ${env.HARNESS_SECRET}` };
  const rq = await rangeQuery(new URL(request.url), headers);
  if (rq && rq.error) {
    return new Response(JSON.stringify({ error: rq.error }), {
      status: 400, headers: { 'content-type': 'application/json' }
    });
  }
  if (rq && rq.csv) {
    const res = await fetch(JOBS + withQs(RANGED_READS[rq.csv][0], `${rq.qs}&format=csv`), { headers })
      .catch(() => null);
    if (!res || !res.ok) {
      return new Response(JSON.stringify({ error: `${rq.csv} csv: ${res ? `http ${res.status}` : 'unreachable'}` }), {
        status: 502, headers: { 'content-type': 'application/json' }
      });
    }
    return new Response(await res.text(), {
      status: 200,
      headers: {
        'content-type': 'text/csv; charset=utf-8',
        'content-disposition': res.headers.get('content-disposition') || `attachment; filename="${rq.csv}.csv"`,
        'cache-control': 'no-store'
      }
    });
  }
  // The ranged form of the four time-stamped reads; review_gate as before.
  const reads = rq
    ? READS.map(([key, path, field]) => (RANGED_READS[key] ? [key, withQs(RANGED_READS[key][0], rq.qs), field] : [key, path, field]))
    : READS;
  const one = async ([key, path, field]) => {
    try {
      const res = await fetch(JOBS + path, { headers });
      if (!res.ok) return { key, rows: [], extra: null, why: `http ${res.status}` };
      const body = await res.json();
      return {
        key,
        rows: Array.isArray(body[field]) ? body[field] : [],
        // The review-gate read carries its thresholds in the same response on
        // purpose (see the worker's handler): a rate rendered beside a
        // threshold it was never judged against is the one way this screen
        // could lie, so the two never travel separately.
        extra: key === 'gates' && Array.isArray(body.thresholds) ? body.thresholds : null,
        period: rq && RANGED_READS[key]
          ? { totals: body.totals || null, previous: body.previous || null, series: body.series || null, oldest: body.oldest || null }
          : null,
        why: null
      };
    } catch {
      return { key, rows: [], extra: null, why: 'unreachable' };
    }
  };

  const settled = await Promise.all(reads.map(one));

  // PARTIAL FAILURE IS NAMED, NEVER SWALLOWED. A screen that renders an empty
  // revert-rate column because one upstream read 500'd would read as "nothing
  // came back", which is the opposite of what happened. Every failed read lands
  // in `degraded` and the screen says so above the table.
  const out = { as_of: new Date().toISOString(), degraded: [] };
  if (rq) {
    out.range = rq.range;
    for (const k of ['totals', 'previous', 'series', 'oldest']) out[k] = {};
  }
  for (const s of settled) {
    out[s.key] = s.rows;
    if (s.key === 'gates') out.thresholds = s.extra || [];
    if (s.why) out.degraded.push(`${s.key}: ${s.why}`);
    // A failed read has no period part: its key is absent, never a 0.
    if (rq && s.period) for (const k of ['totals', 'previous', 'series', 'oldest']) out[k][s.key] = s.period[k];
  }

  // Everything failing is not a degraded view, it is no view.
  if (out.degraded.length === READS.length) {
    return new Response(JSON.stringify({ error: 'harness-jobs unreachable' }), {
      status: 502, headers: { 'content-type': 'application/json' }
    });
  }

  return new Response(JSON.stringify(out), {
    status: 200,
    headers: { 'content-type': 'application/json', 'cache-control': 'no-store' }
  });
}
