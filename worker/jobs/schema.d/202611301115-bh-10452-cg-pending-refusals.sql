-- ── BH-10452 (BH-9555.2): call-guard refusals with work pending ─────────────
-- A triage call refused by the call-guard while ready work was pending is a
-- failure, not a skip. bin/lib/cg-pending.sh cg_pending_refused writes one row
-- per such refusal through POST /api/cg-pending-refusals
-- (src/routes/cg-pending-refusals.js). Writers: bin/lib/rt/launch.sh (the
-- triage tick) and bin/triage-shard.sh (a shard whose ticket has a ready line).
-- Reader: GET /api/cg-pending-refusals. Doc: docs/STATE-STORES.md
-- (BH-9555.2 cg_pending_refusals), docs/CALL-GUARD.md.
--
-- INDEXES. Each read and the index that serves it:
--   count of a project's refusals      WHERE project=? AND at >= ?
--                                      idx_cg_pending_refusals_project_at
--   newest refusals of a project       WHERE project=? AND at >= ?
--                                      ORDER BY at DESC LIMIT ?
--                                      idx_cg_pending_refusals_project_at
--   retention ids                      WHERE at < ? ORDER BY at LIMIT ?
--                                      idx_cg_pending_refusals_at
--
-- RETENTION (retention.d/bh-10452-cg-pending-refusals.js, the hourly
-- bin/d1-retention.sh lane; retention.dry_run applies): a row older than
-- retention.cg_pending_refusals.days (30) is deleted. The rows are diagnostic
-- counters, not money or history.
-- D1 is SQLite, not Supabase: RLS does not apply. Only IF NOT EXISTS and
-- INSERT OR IGNORE, so a re-apply through bin/harness-sync.sh is a no-op.
CREATE TABLE IF NOT EXISTS cg_pending_refusals (
  id INTEGER PRIMARY KEY,
  project TEXT NOT NULL,
  key TEXT,
  gate TEXT,
  fp TEXT,
  box TEXT,
  at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_cg_pending_refusals_project_at ON cg_pending_refusals (project, at);
CREATE INDEX IF NOT EXISTS idx_cg_pending_refusals_at ON cg_pending_refusals (at);

INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('retention.cg_pending_refusals.days','30','BH-10452: days a cg_pending_refusals row is kept (retention.d/bh-10452-cg-pending-refusals.js).','seed','2026-11-28T00:30:00Z'),
  ('lib.call-guard.call_guard_pending_fail','1','BH-10452: kill row of bin/lib/cg-pending.sh (env CALL_GUARD_PENDING_FAIL). 0 = a call-guard refusal with work pending logs rc=skip as before.','seed','2026-11-28T00:30:00Z'),
  ('lib.call-guard.call_guard_pending_alert_s','3600','BH-10452: seconds between two call-guard-pending:<project> alerts (env CALL_GUARD_PENDING_ALERT_S).','seed','2026-11-28T00:30:00Z'),
  ('lib.call-guard.triage_cg_age_bucket_s','3600','BH-10452: age bucket of the pending-queue fingerprint (env TRIAGE_CG_AGE_BUCKET_S).','seed','2026-11-28T00:30:00Z'),
  ('lib.call-guard.cg_health_ttl_s','60','BH-10452: seconds the box health vector is cached in state/box-health.json (env CG_HEALTH_TTL_S). 0 = read every call.','seed','2026-11-28T00:30:00Z'),
  ('cg_pending_refusals.recent_max','50','BH-10452: the most recent rows GET /api/cg-pending-refusals answers (ceiling 500).','seed','2026-11-28T00:30:00Z'),
  ('cg_pending_refusals.hours_max','720','BH-10452: the largest hours= GET /api/cg-pending-refusals accepts (ceiling 8760).','seed','2026-11-28T00:30:00Z'),
  ('cg_pending_refusals.text_max','120','BH-10452: characters POST /api/cg-pending-refusals keeps of gate, fp and box (ceiling 1000).','seed','2026-11-28T00:30:00Z');
