// The PR close hook (BH-8732, lifecycle 2/6): a PR record write that sets
// state `closed` (closed, not merged) moves the PR's ticket to `abandoned`;
// one that sets it back to `open` undoes that move when it was this hook's.
//
// Callers: the PUT /api/pr-records handler (routes/pr-records.js) and the
// GitHub webhook writer (lib/pr-record-intake.js recordPrRecord). Each passes
// the upserted row (RETURNING *) and the write's `at`. The list sync
// (routes/pr-record-lists.js) marks rows state NULL, never closed, so it never
// calls this.
//
// prStateLifecycle(env, t, row, at, source, prev) -> {action, ...}. `prev` is
// the stored state BEFORE the write (null when the write created the record).
// It NEVER throws:
// a D1 error is one console.warn and {action: "skipped", why: "error"}, and
// the PR record write it follows stands as written.
//   action "abandoned" | "reopened"   the move was written (one ticket_events row)
//   action "skipped", why <word>      nothing was written
//
// THE CLOSE RULE. It acts only when this write applied `state` (fields_at.state
// equals the write's at; a stale replay is not applied), only when the write
// CHANGED it (prev differs: an issue_comment webhook, a labeled event or a
// read-through refresh of a PR that closed days ago re-applies `closed` with a
// newer at, and that is `unchanged`, not a new close) and only on a ticket
// branch (ticket/<KEY> or ticket/<KEY>-r<n>; the bin/lib/ticket-branch.sh
// grammar plus decimal child keys). It skips, in this order:
//   disabled        settings row lifecycle.pr_close.enabled is not "1"
//   not_ticket_branch  batch/..., hotfix/..., a -local suffix, NULL head_ref
//   no_row          no build_queue row has that key
//   ambiguous_key   the key has a row in more than one project
//   sibling_open / sibling_merged  another PR of the same ticket in the same
//                   repo is open (a re-plan) or merged (resolved-merged)
//   train_member    a train PR merged in the last lifecycle.pr_close.
//                   train_window_min minutes names this PR on its
//                   `Harness-Train:` line (bin/batch-resolve.sh closes the
//                   members it landed)
//   already_abandoned  the phase is abandoned (a second close delivery)
//   phase_<p>       the ticket phase is not NULL, pr_open or ejected (a rebuild
//                   pre-move is `building`, bin/lib/br/record.sh)
// Else it moves the ticket to abandoned through lifecycleMove (actor
// pr-records). A 409 whose current is already abandoned is already_abandoned.
//
// THE REOPEN UNDO. state open on a ticket branch whose row is abandoned and
// whose newest ticket_events row is {actor pr-records, to_phase abandoned, pr
// this PR} moves abandoned -> pr_open. Anything else is not_ours. This undoes
// the close/reopen CI kick of bin/lib/mc/rebase.sh.
//
// THE READS. Close: the settings snapshot, then ONE batch of three reads (row
// by idx_build_queue_ticket_key, siblings and trains by
// idx_pr_records_repo_head; test X1 of
// test/pr-close-lifecycle.bh-8732.test.js), then the 3 statements of the move.
// Reopen (every applied state=open write): the snapshot and the row read; the
// newest event is read only when the row is abandoned.

import { settingsRows } from "./settings-cache.js";
import { lifecycleMove, HISTORY_SQL } from "../routes/ticket-lifecycle.js";

const KEY_RE = /^ticket\/([A-Za-z][A-Za-z0-9]*-[0-9]+(?:\.[0-9]+)*)(?:-r[0-9]+)?$/;
const TRAIN_RE = /^Harness-Train: \S+((?: #[0-9]+)+)$/;
const ACT_FROM = new Set(["", "pr_open", "ejected"]);
// The code fallbacks of the settings rows schema.d/202611020312-bh-8732-
// lifecycle-pr-close.sql seeds: lifecycle.pr_close.train_window_min and
// lifecycle.pr_close.train_limit. lifecycle.pr_close.enabled has no number
// fallback: a missing row acts (the seed is 1), any value but "1" skips.
const TRAIN_WINDOW_MIN_DEFAULT = 1440;
const TRAIN_LIMIT_DEFAULT = 50;

// ?1 ticket_key. Index idx_build_queue_ticket_key. 3 rows is enough to see 2.
export const ROWS_SQL = "SELECT project, phase, status FROM build_queue WHERE ticket_key = ?1 LIMIT 3";
// Both bind the repo: idx_pr_records_repo_head (repo, head_ref; lib/core.d/
// bh-8973-ticket-status.js) serves the repo seek plus the head_ref range
// [ticket/<key>, ticket/<key>-s); the OR then keeps the key itself and its
// -r<n> rebuilds only.
// `+state` keeps the planner off a (repo, state, ...) index, which reads every
// open or merged PR of the repo.
// ?1 repo ?2 ticket/<key> ?3 ticket/<key>-r ?4 ticket/<key>-s ?5 this PR.
export const SIBLING_SQL = `SELECT number, state FROM pr_records
  WHERE repo = ?1 AND head_ref >= ?2 AND head_ref < ?4 AND (head_ref = ?2 OR head_ref >= ?3) AND number <> ?5
    AND +state IN ('open', 'merged') LIMIT 1`;
// ?1 repo ?2 merged since ?3 limit.
export const TRAIN_SQL = `SELECT number, body FROM pr_records
  WHERE repo = ?1 AND head_ref >= 'batch/' AND head_ref < 'batch0' AND +state = 'merged' AND merged_at >= ?2
  ORDER BY merged_at DESC LIMIT ?3`;

const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");

function wholeRow(byKey, key, min, fallback) {
  const row = byKey.get(key);
  const v = row ? String(row.value).trim() : "";
  if (!/^\d+$/.test(v)) return fallback;
  const n = Number(v);
  return Number.isSafeInteger(n) && n >= min ? n : fallback;
}

// The ticket key of a head_ref (upper case), or null.
export function ticketKeyOf(headRef) {
  const m = KEY_RE.exec(typeof headRef === "string" ? headRef : "");
  return m ? m[1].toUpperCase() : null;
}

// true when a train body's Harness-Train line names #n exactly.
export function trainNames(body, n) {
  for (const line of String(body || "").split(/\r?\n/)) {
    const m = TRAIN_RE.exec(line.trim());
    if (m && m[1].trim().split(/\s+/).includes(`#${n}`)) return true;
  }
  return false;
}

async function onClose(env, t, row, key, source, byKey) {
  const kl = `ticket/${key.toLowerCase()}`;
  const windowMin = wholeRow(byKey, "lifecycle.pr_close.train_window_min", 0, TRAIN_WINDOW_MIN_DEFAULT);
  const limit = wholeRow(byKey, "lifecycle.pr_close.train_limit", 1, TRAIN_LIMIT_DEFAULT);
  const since = iso(Date.parse(t) - windowMin * 60000);
  const [rows, sib, trains] = await env.DB.batch([
    env.DB.prepare(ROWS_SQL).bind(key),
    env.DB.prepare(SIBLING_SQL).bind(row.repo, kl, `${kl}-r`, `${kl}-s`, row.number),
    env.DB.prepare(TRAIN_SQL).bind(row.repo, since, limit),
  ]);
  const qrows = (rows && rows.results) || [];
  if (qrows.length === 0) return { action: "skipped", why: "no_row" };
  if (qrows.length > 1) return { action: "skipped", why: "ambiguous_key" };
  const s = sib && sib.results && sib.results[0];
  if (s) return { action: "skipped", why: `sibling_${s.state}`, sibling: Number(s.number) };
  const train = ((trains && trains.results) || []).find((r) => trainNames(r.body, row.number));
  if (train) return { action: "skipped", why: "train_member", train: Number(train.number) };
  const { project, phase } = qrows[0];
  if (phase === "abandoned") return { action: "skipped", why: "already_abandoned" };
  if (!ACT_FROM.has(phase ?? "")) return { action: "skipped", why: `phase_${phase}` };
  const r = await lifecycleMove(env, t, {
    project, ticket_key: key, to: "abandoned", actor: "pr-records",
    reason: `PR #${row.number} closed unmerged (${source})`, pr: row.number,
  });
  if (r.status === 200) return { action: "abandoned", project, ticket_key: key, event_id: r.body.event_id };
  if (r.status === 409 && r.body.current === "abandoned") return { action: "skipped", why: "already_abandoned" };
  return { action: "skipped", why: r.body.error || `status_${r.status}` };
}

async function onReopen(env, t, row, key) {
  const qrows = (await env.DB.prepare(ROWS_SQL).bind(key).all()).results || [];
  if (qrows.length === 0) return { action: "skipped", why: "no_row" };
  if (qrows.length > 1) return { action: "skipped", why: "ambiguous_key" };
  const { project, phase } = qrows[0];
  if (phase !== "abandoned") return { action: "skipped", why: "not_ours" };
  const last = await env.DB.prepare(HISTORY_SQL).bind(project, key, 1).first();
  if (!last || last.actor !== "pr-records" || last.to_phase !== "abandoned"
    || Number(last.pr) !== Number(row.number)) return { action: "skipped", why: "not_ours" };
  const r = await lifecycleMove(env, t, {
    project, ticket_key: key, to: "pr_open", actor: "pr-records", reason: `PR #${row.number} reopened`, pr: row.number,
  });
  if (r.status === 200) return { action: "reopened", project, ticket_key: key, event_id: r.body.event_id };
  return { action: "skipped", why: r.body.error || `status_${r.status}` };
}

export async function prStateLifecycle(env, t, row, at, source, prev = null) {
  try {
    if (!row || (row.state !== "closed" && row.state !== "open")) return { action: "skipped", why: "state" };
    let fat = row.fields_at;
    if (typeof fat === "string") fat = JSON.parse(fat);
    if (!fat || fat.state !== at) return { action: "skipped", why: "not_applied" };
    if (prev === row.state) return { action: "skipped", why: "unchanged" };
    const { byKey } = await settingsRows(env);
    const en = byKey.get("lifecycle.pr_close.enabled");
    if (en && String(en.value).trim() !== "1") return { action: "skipped", why: "disabled" };
    const key = ticketKeyOf(row.head_ref);
    if (!key) return { action: "skipped", why: "not_ticket_branch" };
    return row.state === "closed" ? await onClose(env, t, row, key, source, byKey) : await onReopen(env, t, row, key);
  } catch (e) {
    console.warn("[pr-close-lifecycle] hook failed", row && row.repo, row && row.number, String((e && e.message) || e).slice(0, 300));
    return { action: "skipped", why: "error" };
  }
}
