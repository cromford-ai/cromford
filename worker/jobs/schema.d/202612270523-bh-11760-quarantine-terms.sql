-- ── BH-11760: the knobs of the quarantine terms (owner and deadline) ─────────
-- Readers: worker/jobs/src/routes/flakes.js (PUT /api/metrics/flakes/quarantine)
-- and src/routes/flakes-expired.js (GET /api/metrics/flakes/quarantine/expired),
-- one settings read per call;
-- the code fallbacks equal the seeds below.
-- ci.quarantine.max_days is the default and the cap of a quarantine deadline,
-- in days (integer 1 to 365). ci.quarantine.expired_limit is the largest
-- limit the expired route takes, and its default (one sweep page).
-- No table is created here, so no index applies. The owner and deadline
-- columns and idx_flaky_quarantine_deadline come from ensureColumns
-- (src/lib/core.d/bh-11760-quarantine-terms.js): D1 has no
-- ADD COLUMN IF NOT EXISTS and this file re-applies on every deploy.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('ci.quarantine.max_days', '7', 'BH-11760: days a flaky test quarantine lasts by default, and the cap of an explicit deadline (1 to 365).', 'seed', '2026-12-14T00:50:00Z'),
  ('ci.quarantine.expired_limit', '200', 'BH-11760: the largest limit GET /api/metrics/flakes/quarantine/expired takes, and its default.', 'seed', '2026-12-14T00:50:00Z');
