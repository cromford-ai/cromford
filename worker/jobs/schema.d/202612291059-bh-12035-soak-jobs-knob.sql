-- ── BH-12035: how many CI jobs the new-test soak is split over ────────────────
-- Reader: bin/soak-gate.sh --plan, soak_knob (setting-get through the jobs
-- client; the code fallback equals the seed below). A PR with fewer changed
-- suites uses one job per suite. PR CI holds no jobs token, so it reads the
-- code fallback, as it does for ci.soak.runs.
-- No table is created here, so no index or RLS applies.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('ci.soak.jobs', '6', 'BH-12035: the most CI jobs the PR soak of new or changed test files is split over (1 to 99).', 'seed', '2026-12-29T10:59:00Z');
