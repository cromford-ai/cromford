// issue-record-counts route — BH-11177 (rest of BH-10199): the comment-count
// compare of the PR record sweep (bin/prr-sweep.sh, its `comments` step).
// Tables: issue_records and issue_comments
// (worker/jobs/schema.d/202611270600-bh-10199-issue-records.sql). No new table.
// test/route-table.d/bh-11177-issue-record-counts.txt pins this route.
//
// POST /api/issue-record-counts  {repo, items: [{number, comments, updated_at}]}
//   One open-issue list read (`issues?state=open`, the PR items): GitHub's
//   `comments` count and `updated_at` of each PR. Each valid item runs the
//   webhook's count check (COUNT_STALE_SQL, issue-records.js): a record that
//   holds the whole thread (backfill_at set), whose gh_updated_at is not past
//   the item, that is not already stale at or after the item, and whose stored
//   count of comments that are not deleted differs from the item's, gets
//   stale_at = the item's updated_at and rev + 1. The next reader's read is
//   then a miss, and its GitHub read repairs the record (a lost webhook). An
//   equal count, no row, no backfill, an older item and a replay change 0 rows.
//   An item whose number is not a positive integer, whose comments is not an
//   integer in 0..1000000 or whose updated_at is not a GitHub time is skipped
//   and counted. ONE batch, one statement per valid item.
//   200 {sent, stale: [numbers marked stale], skipped}. 400 on a bad body, an
//   unknown key, a bad repo, or more items than issue_records.items_max (the
//   existing row, 500). Bearer-gated.
//
// INDEXES. The UPDATE finds its row by ux_issue_records_repo_number (repo,
// number); its COUNT is one SEARCH on idx_issue_comments_thread (repo, number,
// ...). Proof: test/issue-record-counts.bh-11177.test.js W7 (EXPLAIN QUERY PLAN
// on 50,000 records and 200,000 comments: SEARCH, no SCAN).
import { d1Guarded, json } from "../lib/http.js";
import { ensureTable } from "../lib/core.js";
import { REPO_RE } from "./pr-records.js";
import { COUNT_STALE_SQL, isoOf, knobs } from "./issue-records.js";

const isObj = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const COMMENTS_MAX = 1e6;

// The valid {number, comments, updated_at} of one item, or null.
export function countItemOf(it) {
  if (!isObj(it)) return null;
  const n = it.number, c = it.comments, at = isoOf(it.updated_at);
  if (!(Number.isSafeInteger(n) && n >= 1 && n <= 1e12)) return null;
  if (!(Number.isSafeInteger(c) && c >= 0 && c <= COMMENTS_MAX)) return null;
  return at ? { number: n, comments: c, updated_at: at } : null;
}

async function postCounts({ env, t, body }) {
  if (!isObj(body)) return json(400, { error: "invalid_body" });
  for (const key of Object.keys(body)) {
    if (!["repo", "items"].includes(key)) return json(400, { error: "unknown_key", field: key });
  }
  const repo = typeof body.repo === "string" ? body.repo.trim().toLowerCase() : "";
  if (!REPO_RE.test(repo)) return json(400, { error: "invalid_field", field: "repo" });
  const k = await knobs(env);
  if (!Array.isArray(body.items) || body.items.length > k.itemsMax) return json(400, { error: "invalid_field", field: "items" });
  const items = body.items.map(countItemOf);
  const valid = items.filter((x) => x !== null);
  const skipped = items.length - valid.length;
  if (valid.length === 0) return json(200, { sent: 0, stale: [], skipped });
  for (const tb of ["issue_records", "issue_comments"]) await ensureTable(env, tb);
  const sql = COUNT_STALE_SQL();
  const res = await env.DB.batch(valid.map((x) => env.DB.prepare(sql).bind(repo, x.number, x.comments, x.updated_at, t)));
  const stale = valid.filter((_, i) => ((res[i] && res[i].meta && res[i].meta.changes) || 0) > 0).map((x) => x.number);
  return json(200, { sent: valid.length, stale, skipped });
}

export const routes = [
  ["POST", "/api/issue-record-counts", (ctx) => d1Guarded("issue_records", () => postCounts(ctx))],
];
