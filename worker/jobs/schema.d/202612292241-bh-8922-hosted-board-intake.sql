-- ── BH-8922 (BH-7913.5): the tracker intake of the hosted board ────────────
-- A project's connected tracker (src/lib/tracker-mirror-sources.js) is mirrored
-- into the hosted board tables. A comment, move or turn on a mirrored ticket is
-- one row here, sent once by the box lane.
--
-- TABLES
--   hosted_board_tracker_writes  one row per write a person asked for on a
--                                mirrored ticket. verb: comment, move, turn.
--                                status: pending, sending, sent, done, failed.
--                                Both are checked in code, not by a CHECK list.
--                                payload is the write as JSON.
-- The columns this ticket adds to hosted_board_boards, _tickets and _comments,
-- and the two indexes on them, are in src/lib/core.d/bh-8922-hosted-board-intake.js:
-- this file is applied again on every deploy, so it cannot hold an ALTER, and an
-- index here on a column that is not there yet stops the deploy (BH-2473).
--
-- INDEXES. Each query (src/lib/hosted-board-intake.js) and its index:
--   ticket by external id  WHERE project=?1 AND source=?2 AND external_id IN (json_each)
--                          ux_hosted_board_tickets_external (partial, unique)
--   open writes            WHERE project=?1 AND status IN (the three open ones)
--                          ORDER BY created_at, rowid
--                          idx_hosted_board_tracker_writes_open (partial: it
--                          holds the open rows only, in order, no sort)
--   one open move or turn  the unique ux_hosted_board_tracker_writes_one (partial)
--   writes of a ticket     WHERE project=?1 AND ticket_id=?2
--                          ORDER BY created_at DESC, rowid DESC, LIMIT the
--                          settings row hosted_board.tracker_writes_shown
--                          idx_hosted_board_tracker_writes_ticket, read backwards
--   retention ids          WHERE created_at < ?1 AND status IN ('done','failed')
--                          ORDER BY created_at LIMIT ?2
--                          idx_hosted_board_tracker_writes_created
-- EXPLAIN QUERY PLAN at 20,000 tickets, 80,000 comments and 20,000 writes over
-- 5 projects (test/hosted-board-intake-schema.bh-8922.test.js E3, ANALYZE):
--   ticket by external id  SEARCH hosted_board_tickets USING INDEX ux_hosted_board_tickets_external (project=? AND source=? AND external_id=?)
--                          SCAN json_each: the list of the request, not a table
--   stale open tickets     SEARCH hosted_board_tickets USING INDEX idx_hosted_board_tickets_external_read (project=? AND external_read_at<?)
--   the oldest read        the same index, first row (the first watermark is not newer)
--                          MERGE (UNION ALL) with the same index for external_read_at=NULL, a half copied ticket
--   comment by ext. id     SEARCH hosted_board_comments USING INDEX ux_hosted_board_comments_external (project=? AND source=? AND external_id=?)
--   comment count          SEARCH hosted_board_comments USING INDEX idx_hosted_board_comments_ticket (project=? AND ticket_id=?)
--   open writes            SEARCH hosted_board_tracker_writes USING INDEX idx_hosted_board_tracker_writes_open (project=?)
--   writes of a ticket     SEARCH hosted_board_tracker_writes USING INDEX idx_hosted_board_tracker_writes_ticket (project=? AND ticket_id=?)
--   lowest, highest number SEARCH hosted_board_tickets USING COVERING INDEX ux_hosted_board_tickets_number (project=? AND board_id=?)
--   retention ids          SEARCH hosted_board_tracker_writes USING INDEX idx_hosted_board_tracker_writes_created (created_at<?)
-- The writes of one tick (E3, same seed) find their rows by ux_hosted_board_tickets_external,
-- ux_hosted_board_comments_external, the primary key of the write and
-- ux_hosted_board_boards_key (the lease). SCAN j is the page of the request.
-- The lease is not given to an adopted project (LEASE_CLAIM_SQL, ADOPTED_SQL):
--   adopted before         SEARCH a USING COVERING INDEX ux_hosted_board_tickets_external (project=? AND source=? AND external_id>?)
--
-- An adopt (E3, same seed) changes the tickets of one project and source by
-- ux_hosted_board_tickets_external; its conditions use ux_hosted_board_boards_key,
-- idx_hosted_board_tracker_writes_open and the primary key of settings. The lane
-- token of a project is found by ux_hosted_board_tokens_id.
--
-- RETENTION (src/routes/retention.d/bh-8922-hosted-board-tracker-writes.js, on
-- the hourly bin/d1-retention.sh lane; retention.dry_run applies). A finished
-- write is a send log: it is deleted after
-- retention.hosted_board_tracker_writes.days (90). An open write is never deleted.
-- D1 is SQLite, not Supabase, so RLS does not apply. Only IF NOT EXISTS and
-- INSERT OR IGNORE, so a re-apply through bin/harness-sync.sh is a no-op.
CREATE UNIQUE INDEX IF NOT EXISTS ux_hosted_board_tickets_external ON hosted_board_tickets(project, source, external_id) WHERE external_id IS NOT NULL;
CREATE TABLE IF NOT EXISTS hosted_board_tracker_writes (
  id TEXT PRIMARY KEY,
  project TEXT NOT NULL,
  ticket_id TEXT NOT NULL,
  source TEXT NOT NULL,
  external_id TEXT NOT NULL,
  verb TEXT NOT NULL,
  payload TEXT NOT NULL,
  actor_id TEXT NOT NULL,
  actor_name TEXT,
  status TEXT NOT NULL DEFAULT 'pending',
  error TEXT,
  created_at TEXT NOT NULL,
  claimed_at TEXT,
  finished_at TEXT
);
CREATE INDEX IF NOT EXISTS idx_hosted_board_tracker_writes_open ON hosted_board_tracker_writes(project, created_at) WHERE status IN ('pending','sending','sent');
CREATE UNIQUE INDEX IF NOT EXISTS ux_hosted_board_tracker_writes_one ON hosted_board_tracker_writes(ticket_id, verb) WHERE verb IN ('move','turn') AND status IN ('pending','sending','sent');
CREATE INDEX IF NOT EXISTS idx_hosted_board_tracker_writes_ticket ON hosted_board_tracker_writes(project, ticket_id, created_at);
CREATE INDEX IF NOT EXISTS idx_hosted_board_tracker_writes_created ON hosted_board_tracker_writes(created_at);
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('hosted_board.adopt_enabled','0','BH-8922: 1 lets the operator adopt a mirrored project (one-way: the mirror stops and the board owns the tickets); 0 = off','seed','2026-12-27T23:00:00Z'),
  ('hosted_board.intake_lease_s','300','BH-8922: seconds one intake tick holds the mirror lease of its project (an integer >= 1); each apply and write step extends it','seed','2026-12-27T23:00:00Z'),
  ('hosted_board.intake_overlap_s','60','BH-8922: seconds the intake watermark stays behind the newest change it saw (an integer >= 1), so a change in the second of the last read is read again','seed','2026-12-27T23:00:00Z'),
  ('hosted_board.intake_stale_hours','24','BH-8922: hours after which an open mirrored ticket is read again without a change in the list (an integer >= 1)','seed','2026-12-27T23:00:00Z'),
  ('hosted_board.intake_stale_reads_max','10','BH-8922: such re-reads one intake tick makes (an integer >= 1)','seed','2026-12-27T23:00:00Z'),
  ('hosted_board.tracker_writes_shown','10','BH-8922: tracker writes the ticket page of a mirrored ticket lists, newest first (an integer >= 1)','seed','2026-12-27T23:00:00Z'),
  ('hosted_board.tracker_error_max_chars','300','BH-8922: characters of a tracker error kept on a board or a tracker write (an integer >= 1); a longer one is cut','seed','2026-12-27T23:00:00Z'),
  ('retention.hosted_board_tracker_writes.days','90','BH-8922: days a finished hosted_board_tracker_writes row is kept before the retention lane deletes it (0 = off). Reader: retention.d/bh-8922-hosted-board-tracker-writes.js','seed','2026-12-27T23:00:00Z'),
  ('lane.board-intake.board_intake_reads_max','60','BH-8922: tickets one intake tick reads from the tracker (an integer >= 1); the rest wait for the next tick','seed','2026-12-27T23:00:00Z'),
  ('lane.board-intake.board_intake_list_max','1000','BH-8922: rows the GitHub list of one intake tick asks for (an integer >= 1); it reaches the adapter as TRK_LIST_MAX','seed','2026-12-27T23:00:00Z'),
  ('lane.board-intake.board_intake_apply_max_bytes','100000','BH-8922: bytes of one apply request of the intake lane (an integer >= 1); a longer thread goes in more than one','seed','2026-12-27T23:00:00Z'),
  ('lane.board-intake.board_intake_alert_after','3','BH-8922: failed intake ticks in a row before the lane writes one alert for the project (an integer >= 1)','seed','2026-12-27T23:00:00Z'),
  ('lane.board-intake.board_intake_gh_timeout_s','30','BH-8922: seconds one GitHub request of an intake tick may take (an integer >= 1)','seed','2026-12-27T23:00:00Z');
