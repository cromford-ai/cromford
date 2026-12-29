-- ── BH-11921: the knobs of the ticket branch cleanup ─────────────────────────
-- Reader: bin/ticket-branch-sweep.sh, through the jobs client setting-get.
-- dry_run 1 lists only; an operator sets it to 0 after the first reviewed run.
-- D1 is SQLite. No table is created here, so no index or RLS applies.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('ticket_branch_sweep.dry_run', '1', 'BH-11921: 1 lists the ticket/<key>-rN branches the daily cleanup would delete, 0 deletes them. Reader bin/ticket-branch-sweep.sh; fallback 1 (also on an outage or a bad value).', 'seed', '2026-12-27T23:40:00Z'),
  ('ticket_branch_sweep.merged_keep_days', '14', 'BH-11921: days the head branch of a merged PR stays, 1..9999. Reader bin/ticket-branch-sweep.sh; fallback 14.', 'seed', '2026-12-27T23:40:00Z'),
  ('ticket_branch_sweep.reads_max', '400', 'BH-11921: tickets read per project and run, 1..99999. The start moves each UTC day, so a cap covers every ticket in turn. Reader bin/ticket-branch-sweep.sh; fallback 400.', 'seed', '2026-12-27T23:40:00Z'),
  ('ticket_branch_sweep.deletes_max', '200', 'BH-11921: branches deleted (or listed in dry-run) per project and run, 1..99999. Reader bin/ticket-branch-sweep.sh; fallback 200.', 'seed', '2026-12-27T23:40:00Z');
