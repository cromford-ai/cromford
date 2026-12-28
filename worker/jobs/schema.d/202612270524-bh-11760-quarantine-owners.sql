-- ── BH-11760: who answers for the quarantines a lane writes ──────────────────
-- PUT /api/metrics/flakes/quarantine refuses an active=1 write with no owner,
-- and never uses the actor in its place. The three lanes that quarantine on
-- their own read their owner from these rows through
-- metric_flake_quarantine_owner (bin/lib/jobs/cost.sh):
--   ci.quarantine.owner.flaky-tier       bin/flaky-tier.sh (suite quarantine)
--   ci.quarantine.owner.flaky-e2e        bin/lib/flaky-e2e.sh (Playwright tests)
--   ci.quarantine.owner.main-red-bisect  bin/lib/mrb-act.sh (not-a-merge reds)
-- A missing or unreadable row (or one that is not a login) means that lane
-- quarantines nothing and raises one warn alert; there is no code fallback.
-- No table is created here, so no index applies (rows of the settings table).
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('ci.quarantine.owner.flaky-tier', 'operator', 'BH-11760: the login that owns the flaky-test quarantines bin/flaky-tier.sh writes.', 'seed', '2026-12-16T12:00:00Z'),
  ('ci.quarantine.owner.flaky-e2e', 'operator', 'BH-11760: the login that owns the Playwright quarantines bin/lib/flaky-e2e.sh writes.', 'seed', '2026-12-16T12:00:00Z'),
  ('ci.quarantine.owner.main-red-bisect', 'operator', 'BH-11760: the login that owns the quarantines main-red-bisect writes for a not-a-merge red.', 'seed', '2026-12-16T12:00:00Z');
