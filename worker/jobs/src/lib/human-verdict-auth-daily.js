// human-verdict-auth-daily — BH-10595 (BH-10211 scope 6): the pure half of GET
// /api/metrics/human-verdict-auth. The day check, the one SELECT, the fold. No
// clock: the route passes its `t` in.
//
// The count: the human verdict rows (verdicts.source='human') created on one UTC
// day, by the auth the worker recorded for the post:
//   human-token -> human_token (the post carried x-human-verdict-token)
//   lead-token  -> lead_token  (the lead token only: an unproven human row)
//   anything else (NULL, secret, participant, an unknown word) -> other
// The lead_token rows are also listed by reviewer and repo, so the writer of a
// new unproven row shows in the next digest.
// Note: docs/notes/2026-11-29-BH-10595-human-verdict-writer.md.

import { dayWindow } from "./daily-digest/shape.js";

// {win} or {error}. A bad day is an error before any read.
export function parseDay(q, nowIso) {
  const win = dayWindow(q.get("day"), nowIso);
  if (!win) return { error: "day must be YYYY-MM-DD, a real date, not after today UTC" };
  return { win };
}

// One statement: a range on idx_verdicts_created (created_at), grouped by auth,
// reviewer and repo.
export function humanVerdictAuthSql() {
  return `SELECT COALESCE(auth, 'none') AS auth, COALESCE(reviewer, '-') AS reviewer, repo, COUNT(*) AS n
  FROM verdicts
 WHERE created_at >= ?1 AND created_at < ?2 AND source = 'human'
 GROUP BY 1, 2, 3`;
}

const AUTH_KEY = { "human-token": "human_token", "lead-token": "lead_token" };

export function foldHumanVerdictAuth(rows) {
  const auth = { human_token: 0, lead_token: 0, other: 0 };
  const byReviewer = [];
  let human_rows = 0;
  for (const r of rows || []) {
    const n = Number(r.n) || 0;
    human_rows += n;
    // An unknown auth word is never counted as proven (D11).
    const k = AUTH_KEY[r.auth] || "other";
    auth[k] += n;
    if (k === "lead_token") byReviewer.push({ reviewer: String(r.reviewer), repo: String(r.repo), n });
  }
  byReviewer.sort((a, b) => b.n - a.n || (a.reviewer < b.reviewer ? -1 : a.reviewer > b.reviewer ? 1 : 0)
    || (a.repo < b.repo ? -1 : a.repo > b.repo ? 1 : 0));
  return { human_rows, auth, lead_token_by_reviewer: byReviewer };
}
