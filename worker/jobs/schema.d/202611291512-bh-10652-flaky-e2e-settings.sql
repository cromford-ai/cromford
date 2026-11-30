-- ── BH-10652: the Playwright test level of the flake ledger ─────────────────
-- bin/lib/flaky-e2e.sh reads these rows. The project list and every path are
-- rows, so a second project needs rows and no code. No row for a listed
-- project's path = that project is skipped with one log line.
-- flaky_e2e.<p>.protected: space list of path globs never quarantined; an
-- empty or unreadable row protects every test. flaky_e2e.<p>.spec_root: a record
-- file path with no reading under it (absolute, testDir-relative) is protected.
-- No table is created here, so no index or RLS applies.
-- INSERT OR IGNORE: an operator's row survives a re-apply.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('flaky_e2e.projects','project-3','BH-10652: space list of fleet projects whose Playwright record.json artifacts bin/flaky-detect.sh reads and bin/flaky-tier.sh quarantines from','seed','2026-11-28T11:24:00Z'),
  ('flaky_e2e.project-3.workflow','.github/workflows/e2e.yml','BH-10652: the E2E workflow whose runs carry the per-test record artifacts','seed','2026-11-28T11:24:00Z'),
  ('flaky_e2e.project-3.artifact_prefix','e2e-result-shard-','BH-10652: name prefix of the artifacts that hold the record file','seed','2026-11-28T11:24:00Z'),
  ('flaky_e2e.project-3.record_file','record.json','BH-10652: the per-test record file inside each artifact zip (scripts/ci/e2e-rerun.mjs)','seed','2026-11-28T11:24:00Z'),
  ('flaky_e2e.project-3.main_branch','main','BH-10652: branch for the failed-on-main evidence and the Production QA run','seed','2026-11-28T11:24:00Z'),
  ('flaky_e2e.project-3.variable','E2E_QUARANTINE','BH-10652: repo variable that gets the active list as a JSON array of test ids (TK-977 reads it)','seed','2026-11-28T11:24:00Z'),
  ('flaky_e2e.project-3.protected','e2e/roles/** e2e/tier1-critical/** e2e/**/*access*api* e2e/**/*api*access* e2e/**/*payment*api* e2e/**/*api*payment* e2e/api/*access* e2e/api/*payment*','BH-10652: space list of spec path globs never quarantined (* crosses /); empty = every test protected','seed','2026-11-28T11:24:00Z'),
  ('flaky_e2e.project-3.spec_root','e2e/','BH-10652: repo-relative spec dir; a record file with no reading under it is protected and counts as a changed spec (fail closed)','seed','2026-11-28T11:24:00Z'),
  ('flaky_e2e.project-3.prodqa_workflow','.github/workflows/e2e-prod.yml','BH-10652: the Production QA workflow; a red page on its newest main run gets one board ticket','seed','2026-11-28T11:24:00Z');
