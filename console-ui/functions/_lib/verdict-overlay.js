// The kanban's CURRENT verdict (BH-9558).
//
// The console worker writes a card's `verdict` from the builder's beat, and the
// lead lane's beat carries none, so a PR the builder approved and the lead then
// blocked read "review / approved". harness-jobs keeps every round in
// verdict_history (builder and lead, lib/verdict-rounds.js), and
// POST /api/verdict/current answers the newest round per PR url. This is the
// same read-time join pipeline.js already makes for closed issues, holds and
// stages: read only, fail open, and say so (`verdict_known: false`) when the
// read fails.
//
// Only OPEN build cards are overlaid (queued, building, merge_queue, review).
// A shipped or dead card keeps the verdict it had. Columns and counts never
// change here.

const JOBS = 'https://harness-jobs.operator.workers.dev';
const OPEN_COLUMNS = ['queued', 'building', 'merge_queue', 'review'];

const isBuildCard = (c) => Boolean(c && typeof c === 'object'
  && (c.command_id === undefined || c.command_id === null)
  && c.id !== undefined && c.id !== null);

// The distinct pr_url of every open build card.
export function openPrUrls(payload) {
  const cols = payload && payload.columns && typeof payload.columns === 'object' ? payload.columns : {};
  const urls = new Set();
  for (const k of OPEN_COLUMNS) {
    for (const c of Array.isArray(cols[k]) ? cols[k] : []) {
      if (isBuildCard(c) && typeof c.pr_url === 'string' && c.pr_url) urls.add(c.pr_url);
    }
  }
  return [...urls];
}

// One POST to harness-jobs. null = not known (no secret, a failed fetch, a
// non-200, a body that is not the answer shape). No urls = an empty answer,
// with no fetch.
export async function fetchCurrentVerdicts(env, urls) {
  if (!env || !env.HARNESS_SECRET) return null;
  if (!Array.isArray(urls) || urls.length === 0) return { verdicts: {}, truncated: false };
  try {
    const res = await fetch(`${JOBS}/api/verdict/current`, {
      method: 'POST',
      headers: { authorization: `Bearer ${env.HARNESS_SECRET}`, 'content-type': 'application/json' },
      body: JSON.stringify({ prs: urls })
    });
    if (res.status !== 200) return null;
    const body = await res.json();
    if (!body || typeof body.verdicts !== 'object' || body.verdicts === null) return null;
    return body;
  } catch {
    return null;
  }
}

// Apply the answer. `current` null = the read failed: nothing changes and the
// payload says verdict_known:false.
export function overlayVerdicts(payload, current) {
  if (!payload || typeof payload !== 'object') return payload;
  if (!current || typeof current.verdicts !== 'object' || current.verdicts === null) {
    return { ...payload, verdict_known: false };
  }
  const src = payload.columns && typeof payload.columns === 'object' ? payload.columns : null;
  const out = { ...payload, verdict_known: true, verdict_overlaid: 0 };
  if (current.truncated) out.verdict_truncated = true;
  if (!src) return out;
  let n = 0;
  const columns = { ...src };
  for (const k of OPEN_COLUMNS) {
    if (!Array.isArray(src[k])) continue;
    columns[k] = src[k].map((c) => {
      const v = isBuildCard(c) && typeof c.pr_url === 'string' ? current.verdicts[c.pr_url] : undefined;
      if (!v || typeof v !== 'object' || !v.verdict) return c;
      n += 1;
      return {
        ...c,
        builder_verdict: c.verdict ?? null,
        verdict: v.verdict,
        verdict_by: v.by ?? null,
        verdict_state: v.state ?? null,
        verdict_sha: v.reviewed_sha ?? null,
        verdict_at: v.at ?? null
      };
    });
  }
  out.columns = columns;
  out.verdict_overlaid = n;
  return out;
}

// ── The fix-round state of a lead or human BLOCK (BH-10181) ───────────────
//
// A card whose current verdict is a lead or human BLOCK (verdict_state
// 'lead_blocked', worker/jobs/src/lib/verdict-rounds.js) waits on the
// blocked-resolver's fix round. The console shows which rung it is on:
// 'queued' (a queued fix_round_jobs row for the PR url), 'in_flight' (a
// claimed or done row), 'spent' (no open row, and the resolver record is
// ABANDONED or its review fix rounds reached the cap). Read only, from three
// existing harness-jobs routes, and fail closed: any read that does not
// answer leaves today's badge.

const OPEN_JOB_STATUSES = ['queued', 'claimed', 'done'];
const SETTING_KEY_RE = /^[a-z0-9_.-]{1,64}$/;
// The fallbacks below are the code defaults of existing settings rows, read in
// the same order as bin/lib/review-level.sh rl_knob (`<base>.<project>`, then
// `<base>`) and bin/lib/br/record.sh br_review_fix_cap.
// Row review.mode[.<project>]; fallback 'levels' (rl_mode's default).
const MODE_DEFAULT = 'levels';
const MODE_RE = /^(strict|shadow|levels|cowboy|off)$/;
// Row review.fix_rounds_max[.<project>]; fallback 2 (br_review_fix_cap's default).
const FIX_CAP_DEFAULT = '2';
const FIX_CAP_RE = /^[0-9]{1,2}$/;

const authGet = async (env, path) => {
  try {
    const res = await fetch(`${JOBS}${path}`, { headers: { authorization: `Bearer ${env.HARNESS_SECRET}` } });
    return { status: res.status, body: res.status === 200 || res.status === 404 ? await res.json() : null };
  } catch {
    return null;
  }
};

// bin/lib/br/record.sh br_rkey: every char outside [A-Za-z0-9._-] becomes '-'.
const brRkey = (s) => String(s).replace(/[^A-Za-z0-9._-]/g, '-');

// The resolver's cap key for a card (br_cap_key): `<project>-<ticket>` with a
// ticket key, else `<owner>/<repo>#<n>` from the PR url. null = no key. A wrong
// key only reads a 404, which shows today's badge.
export function capKeyOf(card) {
  if (!card || typeof card !== 'object') return null;
  const tkey = card.ticket || card.ticket_key;
  if (card.project && tkey && tkey !== '-') return brRkey(`${card.project}-${tkey}`);
  const m = typeof card.pr_url === 'string' && card.pr_url.match(/github\.com\/([^/]+)\/([^/]+)\/pull\/(\d+)/);
  return m ? brRkey(`${m[1]}/${m[2]}#${m[3]}`) : null;
}

const leadBlockedCards = (payload) => {
  const cols = payload && payload.columns && typeof payload.columns === 'object' ? payload.columns : {};
  const out = [];
  for (const k of OPEN_COLUMNS) {
    for (const c of Array.isArray(cols[k]) ? cols[k] : []) {
      if (isBuildCard(c) && c.verdict_state === 'lead_blocked' && typeof c.pr_url === 'string' && c.pr_url) out.push(c);
    }
  }
  return out;
};

export const hasLeadBlocked = (payload) => leadBlockedCards(payload).length > 0;

// rl_knob over answered settings reads: a missing row goes to the next key; a
// row that fails the regex gives the default and stops; a key the worker
// cannot hold is skipped. A failed read is null (not known).
const resolveKnob = (get, base, p, def, re) => {
  for (const k of [p ? `${base}.${p}` : null, base]) {
    if (!k || !SETTING_KEY_RE.test(k)) continue;
    const r = get(k);
    if (r === undefined) return null;
    if (r === null) continue;
    const v = String(r).trim();
    return re.test(v) ? v : def;
  }
  return def;
};

// ONE parallel wave: the three open queue lists, one br_record point read per
// lead-blocked card, and the review.* settings keys of their projects (one
// fetch per key). null = no secret. Each part is null when its read failed.
export async function fetchFixRoundState(env, payload) {
  if (!env || !env.HARNESS_SECRET) return null;
  const cards = leadBlockedCards(payload);
  const capKeys = new Map();
  const projects = new Set();
  for (const c of cards) {
    const ck = capKeyOf(c);
    if (ck && c.project) capKeys.set(`${c.project}/${ck}`, null);
    if (c.project) projects.add(String(c.project));
  }
  const settingKeys = new Set();
  for (const base of ['review.mode', 'review.fix_rounds_max']) {
    settingKeys.add(base);
    for (const p of projects) settingKeys.add(`${base}.${p}`);
  }
  const keys = [...settingKeys].filter((k) => SETTING_KEY_RE.test(k));
  const recKeys = [...capKeys.keys()];
  const [queueAns, recAns, setAns] = await Promise.all([
    Promise.all(OPEN_JOB_STATUSES.map((st) => authGet(env, `/api/fix-rounds?status=${st}`))),
    Promise.all(recKeys.map((k) => authGet(env, `/api/ledger?kind=br_record&key=${encodeURIComponent(k)}`))),
    Promise.all(keys.map((k) => authGet(env, `/api/settings/${encodeURIComponent(k)}`)))
  ]);

  let queues = {};
  let truncated = false;
  OPEN_JOB_STATUSES.forEach((st, i) => {
    const a = queueAns[i];
    if (!queues || !a || a.status !== 200 || !a.body || !Array.isArray(a.body.fix_round_jobs)) { queues = null; return; }
    queues[st] = a.body.fix_round_jobs;
    if (a.body.truncated) truncated = true;
  });

  // A record value: the ledger row, false for a 404 (no record), null when the read failed.
  const records = {};
  recKeys.forEach((k, i) => {
    const a = recAns[i];
    if (a && a.status === 404) records[k] = false;
    else if (a && a.status === 200 && a.body && a.body.ledger && typeof a.body.ledger === 'object') records[k] = a.body.ledger;
    else records[k] = null;
  });

  // A setting value: the string, null for no row, undefined when the read failed.
  const settings = new Map();
  keys.forEach((k, i) => {
    const a = setAns[i];
    if (a && a.status === 200 && a.body && 'setting' in a.body) {
      const s = a.body.setting;
      settings.set(k, s && typeof s === 'object' && s.value !== undefined && s.value !== null ? String(s.value) : null);
    }
  });
  const get = (k) => settings.get(k);
  const caps = {};
  for (const p of projects) {
    const mode = resolveKnob(get, 'review.mode', p, MODE_DEFAULT, MODE_RE);
    if (mode === null) { caps[p] = null; continue; }
    if (mode === 'cowboy' || mode === 'off') { caps[p] = 0; continue; }
    const cap = resolveKnob(get, 'review.fix_rounds_max', p, FIX_CAP_DEFAULT, FIX_CAP_RE);
    caps[p] = cap === null ? null : Number(cap);
  }
  return { queues, truncated, records, caps };
}

const detailOf = (row) => {
  let d = row && row.detail;
  if (typeof d === 'string') { try { d = JSON.parse(d); } catch { d = null; } }
  return d && typeof d === 'object' ? d : null;
};

// The review fix rounds a record spent: `fixrounds_review` when the record
// carries it (BH-11152 review family), else `fixrounds`.
const spentRounds = (row) => {
  const d = detailOf(row);
  if (!d) return null;
  const v = d.fixrounds_review !== undefined ? d.fixrounds_review : d.fixrounds;
  const n = Number(v ?? 0);
  return Number.isFinite(n) ? n : null;
};

const fixRoundOf = (card, state) => {
  const rows = [];
  for (const st of OPEN_JOB_STATUSES) {
    for (const j of state.queues[st] || []) {
      if (j && Array.isArray(j.args) && j.args[3] === card.pr_url) rows.push(st);
    }
  }
  if (rows.includes('queued')) return 'queued';
  if (rows.length) return 'in_flight';
  // "No open row" is proven only by a whole answer.
  if (state.truncated) return null;
  const ck = capKeyOf(card);
  const rec = ck && card.project ? state.records[`${card.project}/${ck}`] : null;
  if (!rec) return null;
  // The record is per ticket and its ABANDONED outcome is never cleared.
  //   - `abandoned_url` is this card's PR: the resolver retired it. spent.
  //   - `abandoned_url` is another PR of the ticket: the record's counters
  //     belong to that PR. The resolver gives this PR a fresh ladder when it
  //     first handles it (bpr_scope, BH-8339: outcome "", fixrounds 0), so the
  //     old count says nothing about this card. No badge.
  //   - no `abandoned_url` (a record from before BH-8339): the resolver
  //     treats the ticket as finished and runs no fix round again. spent.
  if (String(rec.status || '') === 'ABANDONED') {
    const d = detailOf(rec);
    const aurl = d && typeof d.abandoned_url === 'string' ? d.abandoned_url : '';
    if (!aurl) return 'spent';
    return aurl === card.pr_url ? 'spent' : null;
  }
  const cap = state.caps[card.project];
  const used = spentRounds(rec);
  if (typeof cap !== 'number' || used === null) return null;
  return used >= cap ? 'spent' : null;
};

// Apply the answer to open build cards with a lead or human BLOCK only.
// Columns, counts and every other card never change. A failed queue read (or
// no secret) sets fix_round_known:false and no field.
export function overlayFixRounds(payload, state) {
  if (!payload || typeof payload !== 'object') return payload;
  if (!state || !state.queues) return { ...payload, fix_round_known: false };
  const src = payload.columns && typeof payload.columns === 'object' ? payload.columns : null;
  const out = { ...payload, fix_round_known: true };
  if (!src) return out;
  const columns = { ...src };
  for (const k of OPEN_COLUMNS) {
    if (!Array.isArray(src[k])) continue;
    columns[k] = src[k].map((c) => {
      if (!isBuildCard(c) || c.verdict_state !== 'lead_blocked' || typeof c.pr_url !== 'string' || !c.pr_url) return c;
      const fr = fixRoundOf(c, state);
      return fr ? { ...c, fix_round: fr } : c;
    });
  }
  out.columns = columns;
  return out;
}
