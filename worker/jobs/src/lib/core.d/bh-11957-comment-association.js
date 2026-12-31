// core.d/bh-11957-comment-association.js — BH-11957: who wrote a stored
// comment. The table exists in the live database, so only this ALTER reaches
// it (ensureColumns in routes/issue-records.js and lib/issue-record-intake.js,
// before the first statement that names the column).
//   author_association  GitHub's word (OWNER, MEMBER, NONE ...). NULL = not
//                       known: a row from before the column. bin/lib/hold.sh
//                       then asks GitHub for the author's permission.
// Nullable, never backfilled: the next delivery or full read of the thread
// fills it. No index: no query filters or sorts on it.
export const ADDED_COLUMNS = {
  issue_comments: [["author_association", "TEXT"]],
};
