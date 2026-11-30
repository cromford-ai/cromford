-- ── BH-9540 (BH-9532.1, #9540): Mr Red lever 1 (culprit) and lever 5 (main-side) ──
-- The knobs of bin/staff/mr-red.d/10-culprit.sh. Settings rows only: no table,
-- so no index and no retention rule (the lever writes mr_red_actions rows of
-- 202611111407-bh-9532-mr-red.sql, whose retention is mr_red_actions.age).
-- D1, so no RLS. Add-only: INSERT OR IGNORE, no DROP, ALTER or DELETE.
-- Each reader's code fallback is the same value as the seed.
-- Note: docs/notes/2026-11-28-BH-9540-mr-red-culprit.md.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('staff.mr-red.file_max_day','10','BH-9540: the most main-side hotfix issues lever 5 files per repo per UTC day. Reader bin/staff/mr-red.d/10-culprit.sh (staff_knob; fallback 10).','seed','2026-11-11T14:08:00Z'),
  ('staff.mr-red.culprit_repos','example-org/cromford','BH-9540: comma list of the repos whose failed batches get the culprit lever; - = none. The log shapes and the proof runner are this repo''s. Reader bin/staff/mr-red.d/10-culprit.sh (mrr_setting; fallback example-org/cromford).','seed','2026-11-11T14:08:00Z'),
  ('staff.mr-red.proof_tries','2','BH-9540: the most proof dispatches (approach proof:<n>) per failed batch. Reader bin/staff/mr-red.d/10-culprit.sh (staff_knob; fallback 2).','seed','2026-11-11T14:08:00Z'),
  ('staff.mr-red.proof_reruns','2','BH-9540: the runs of one suite on one tree in the proof; red in all of them = culprit, red then green = flaky. Reader bin/staff/mr-red.d/10-culprit.sh (staff_knob; fallback 2).','seed','2026-11-11T14:08:00Z'),
  ('staff.mr-red.proof_suite_timeout_s','1200','BH-9540: one proof run of one suite stops after this many seconds; on plain main that is main-slow. Reader bin/staff/mr-red.d/10-culprit.sh (staff_knob; fallback 1200).','seed','2026-11-11T14:08:00Z'),
  ('staff.mr-red.proof_suites_max','8','BH-9540: the most failing suites one proof runs; the rest are listed as unproved_suites. Reader bin/staff/mr-red.d/10-culprit.sh (staff_knob; fallback 8).','seed','2026-11-11T14:08:00Z'),
  ('staff.mr-red.proof_stale_min','120','BH-9540: a dispatched proof row with no verdict after this many minutes is stale, and the next tick dispatches proof:<n+1>. Reader bin/staff/mr-red.d/10-culprit.sh (staff_knob; fallback 120).','seed','2026-11-11T14:08:00Z'),
  ('staff.mr-red.verdict_tries','3','BH-9540: the most verdict acts (approach verdict:<v>:<t>) per failed batch. Reader bin/staff/mr-red.d/10-culprit.sh (staff_knob; fallback 3).','seed','2026-11-11T14:08:00Z'),
  ('staff.mr-red.map_select_timeout_s','300','BH-9540: one bin/test-impact.sh select of a member file list stops after this many seconds (the member map is then unknown). Reader bin/staff/mr-red.d/10-culprit.sh (staff_knob; fallback 300).','seed','2026-11-11T14:08:00Z'),
  ('staff.mr-red.gh_page_max','10','BH-9540: the most pages of 100 one GitHub list read follows (comments, files, issues, check runs). Reader bin/staff/mr-red.d/10-culprit.sh (staff_knob; fallback 10).','seed','2026-11-11T14:08:00Z'),
  ('staff.mr-red.evidence_suites_max','20','BH-9540 r10: the most unproved suite paths the proof row lists (unproved_count has the full count); the row evidence must fit the worker EVIDENCE_MAX. Reader bin/staff/mr-red.d/10-culprit.sh (staff_knob; fallback 20).','seed','2026-11-11T14:08:00Z');
