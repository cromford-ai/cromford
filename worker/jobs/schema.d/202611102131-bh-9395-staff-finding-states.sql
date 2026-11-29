-- ── BH-9395: staff agents, one row per finding ─────────────────────────────
-- staff_finding_states: one row per STATE SPAN of a staff finding. The open
-- row (closed_at IS NULL) is the finding's current state; at most one open row
-- per fingerprint (ux_staff_finding_states_open, "unique while open"). A new
-- row is written only when the state changes: a new finding (reason new), a
-- severity change (severity), a clear (state off, reason cleared, written by
-- POST /api/staff/findings/sweep) and a cleared finding seen again (reopened).
-- A repeat in the same state is ONE indexed UPDATE of last_checked_at.
-- Writers: worker/jobs/src/routes/staff-findings.js (the claim) and
-- staff-finding-states.js (the sweep). Seen counts stay in staff_finding_seen.
-- Note: docs/notes/2026-11-10-BH-9395-staff-finding-states.md.
--
-- INDEXES. Each query and the index that serves it:
--   claim touch UPDATE, open-row read, close before a transition, the
--   findings-list LEFT JOIN       WHERE fingerprint=? AND closed_at IS NULL
--                                 ux_staff_finding_states_open (unique, partial)
--   sweep close UPDATE            WHERE agent=? AND closed_at IS NULL AND state='on'
--                                 idx_staff_finding_states_agent_on (partial)
--   sweep INSERT ... SELECT       WHERE closed_at=? AND closed_by=? AND agent=?
--   closed-row retention          WHERE closed_at IS NOT NULL AND closed_at < ?
--                                 idx_staff_finding_states_closed (partial)
--   timeline finding.state source, sweep answer read
--                                 WHERE agent=? AND reason <> 'new' ORDER BY opened_at, id
--                                 idx_staff_finding_states_agent_change (partial)
--   finding detail history        WHERE fingerprint=? ORDER BY opened_at, id
--                                 idx_staff_finding_states_fp
--   orphan retention              WHERE closed_at IS NULL AND last_checked_at < ?
--                                 idx_staff_finding_states_open_checked (partial)
--   timeline tick source (work ticks only, staff_ticks)
--                                 WHERE agent=? AND <the work predicate> ORDER BY started_at, id
--                                 idx_staff_ticks_agent_work (partial). The
--                                 predicate text is identical in the index and in
--                                 routes/staff-activity.js WORK_TICK, so SQLite
--                                 can use the partial index.
--
-- RETENTION (retention.d/bh-9395-staff-finding-states.js, the hourly
-- bin/d1-retention.sh lane; retention.dry_run applies):
--   a CLOSED row older than retention.staff_finding_states.closed_days (365)
--   an OPEN row whose finding is gone, checked longer ago than
--   retention.staff_finding_states.orphan_days (1)
-- D1 is SQLite, not Supabase: RLS does not apply. Only IF NOT EXISTS and
-- INSERT OR IGNORE, so a re-apply through bin/harness-sync.sh is a no-op.
CREATE TABLE IF NOT EXISTS staff_finding_states (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  fingerprint TEXT NOT NULL CHECK (length(fingerprint) = 64),
  agent TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('on','off')),
  severity TEXT,
  reason TEXT NOT NULL CHECK (reason IN ('new','reopened','severity','cleared')),
  opened_at TEXT NOT NULL,
  last_checked_at TEXT NOT NULL,
  closed_at TEXT,
  closed_by TEXT,
  tick_key TEXT
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_staff_finding_states_open ON staff_finding_states(fingerprint)
  WHERE closed_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_staff_finding_states_agent_on ON staff_finding_states(agent, last_checked_at)
  WHERE closed_at IS NULL AND state = 'on';
CREATE INDEX IF NOT EXISTS idx_staff_finding_states_closed ON staff_finding_states(closed_at)
  WHERE closed_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_staff_finding_states_agent_change ON staff_finding_states(agent, opened_at, id)
  WHERE reason <> 'new';
CREATE INDEX IF NOT EXISTS idx_staff_finding_states_fp ON staff_finding_states(fingerprint, opened_at, id);
CREATE INDEX IF NOT EXISTS idx_staff_finding_states_open_checked ON staff_finding_states(last_checked_at)
  WHERE closed_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_staff_ticks_agent_work ON staff_ticks(agent, started_at, id)
  WHERE (phase NOT IN ('collect','done') OR collector_rc <> 0 OR model_rc <> 0 OR new_items > 0 OR deferred > 0 OR model_calls > 0 OR digested > 0 OR filed > 0 OR refused > 0 OR unsupported > 0 OR failed > 0 OR held > 0);

INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('staff.sweep.keep_max','200','BH-9395: the most fingerprints POST /api/staff/findings/sweep accepts in keep (more is 400, never a clamp). STAFF_MAX_ITEMS is at most 100. Fallback 200.','seed','2026-11-10T21:31:00Z'),
  ('staff.finding_states_max','50','BH-9395: the state rows GET /api/staff/finding returns, newest first (states_truncated says when more exist). Fallback 50.','seed','2026-11-10T21:31:00Z'),
  ('retention.staff_finding_states.closed_days','365','BH-9395: days a CLOSED staff_finding_states row is kept (0 = off). An open row is never removed by this rule.','seed','2026-11-10T21:31:00Z'),
  ('retention.staff_finding_states.orphan_days','1','BH-9395: days an OPEN staff_finding_states row whose finding is gone is kept (0 = off).','seed','2026-11-10T21:31:00Z');
