-- ── BH-11757: the knobs of the new-test soak gate ─────────────────────────────
-- Reader: bin/soak-gate.sh soak_knob (setting-get through the jobs client;
-- the code fallback equals the seed below). ci.soak.runs is the number of
-- serial runs per new or changed test file, ci.soak.parallel the number of
-- concurrent runs after those, and ci.soak.enabled.<project> switches the gate
-- per project (fallback 1 for cromford, 0 for any other project).
-- No table is created here, so no index or RLS applies.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('ci.soak.runs', '5', 'BH-11757: serial runs of each new or changed test file in the PR soak step.', 'seed', '2026-12-12T19:10:00Z'),
  ('ci.soak.parallel', '2', 'BH-11757: concurrent runs of each new or changed test file after the serial runs (0 = none).', 'seed', '2026-12-12T19:10:00Z'),
  ('ci.soak.enabled.cromford', '1', 'BH-11757: 1 runs the new-test soak gate on cromford PRs.', 'seed', '2026-12-12T19:10:00Z'),
  ('ci.soak.enabled.project-6', '0', 'BH-11757: 1 runs the new-test soak gate on project-6 PRs.', 'seed', '2026-12-12T19:10:00Z'),
  ('ci.soak.enabled.project-3', '0', 'BH-11757: 1 runs the new-test soak gate on project-3 PRs.', 'seed', '2026-12-12T19:10:00Z'),
  ('ci.soak.enabled.project-1', '0', 'BH-11757: 1 runs the new-test soak gate on project-1 PRs.', 'seed', '2026-12-12T19:10:00Z'),
  ('ci.soak.enabled.project-2', '0', 'BH-11757: 1 runs the new-test soak gate on project-2 PRs.', 'seed', '2026-12-12T19:10:00Z'),
  ('ci.soak.enabled.project-4', '0', 'BH-11757: 1 runs the new-test soak gate on project-4 PRs.', 'seed', '2026-12-12T19:10:00Z'),
  ('ci.soak.enabled.project-5', '0', 'BH-11757: 1 runs the new-test soak gate on project-5 PRs.', 'seed', '2026-12-12T19:10:00Z');
