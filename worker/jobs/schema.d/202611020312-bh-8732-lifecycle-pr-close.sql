-- BH-8732 (lifecycle 2/6): a PR closed unmerged moves its ticket to abandoned.
-- Additive only: two indexes on existing base columns and five knob rows.
--
-- idx_build_queue_ticket_key serves the close hook's row read by key alone
-- (lib/pr-close-lifecycle.js ROWS_SQL: the hook knows the key from the
-- branch, not the project). The hook's sibling and train reads (SIBLING_SQL,
-- TRAIN_SQL) bind the repo and use the existing idx_pr_records_repo_head
-- (repo, head_ref; lib/core.d/bh-8973-ticket-status.js). idx_pr_records_number
-- serves the merged-PR check of a move to merged or closed
-- (routes/ticket-lifecycle.js READ_MERGED_SQL: the mover knows the PR number,
-- not its repo or branch).
-- test/pr-close-lifecycle.bh-8732.test.js X1 EXPLAINs each at 10 000
-- build_queue and 20 000 pr_records rows. No new table, so no new retention
-- rule: the hook writes ticket_events rows, which BH-8731's rule covers.
CREATE INDEX IF NOT EXISTS idx_build_queue_ticket_key ON build_queue(ticket_key);
CREATE INDEX IF NOT EXISTS idx_pr_records_number ON pr_records(number);

INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lifecycle.pr_close.enabled','1','BH-8732: 1 = a PR record that moves to closed (not merged) moves its ticket to abandoned, and a reopen undoes it (lib/pr-close-lifecycle.js). Any other value turns the hook off; a missing row acts.','seed','2026-11-02T00:00:00Z'),
  ('lifecycle.pr_close.train_window_min','1440','BH-8732: a closed PR is a train member (not abandoned) when a train PR merged in the last this-many minutes names it on its Harness-Train line (whole number >= 0; code default 1440).','seed','2026-11-02T00:00:00Z'),
  ('lifecycle.pr_close.train_limit','50','BH-8732: how many recently merged train PRs the close hook reads (whole number >= 1; code default 50).','seed','2026-11-02T00:00:00Z'),
  ('lifecycle.backfill.issue_limit','500','BH-8732: how many open ai-build issues bin/lifecycle-backfill.sh lists per project; a list of exactly this many is reported truncated (code default 500).','seed','2026-11-02T00:00:00Z'),
  ('lifecycle.backfill.pr_limit','200','BH-8732: how many PRs bin/lifecycle-backfill.sh reads per ticket key (gh pr list --limit); a raw answer of this many is not the whole list, and the key is kept as pr_list_truncated (whole number 1..1000; code default 200).','seed','2026-11-02T00:00:00Z');
