-- ── BH-9543 (BH-9532.4, C5 of #9532): Mr Red's outcome judge ─────────────
-- The judge (bin/staff/mr-red-judge.sh mrr_judge_tick) and its readers:
-- GET /api/mr-red/table and GET /api/mr-red/charges
-- (worker/jobs/src/routes/mr-red-charges.js), and the retention rule
-- mr_red_actions.age (src/routes/retention.d/bh-9532-mr-red.js).
-- D1, so no RLS. Add-only: no new table, CREATE INDEX IF NOT EXISTS and
-- INSERT OR IGNORE only; no DROP, ALTER or DELETE.
-- Note: docs/notes/2026-11-28-BH-9543-mr-red-judge.md.
--
-- EXPLAIN QUERY PLAN at 10,000 seeded rows
-- (worker/jobs/test/mr-red-judge.bh-9532-4.test.js, case explain):
--   table lever desc cursor:  SEARCH mr_red_actions USING INDEX ix_mr_red_actions_lever_ca ((lever,created_at)<(?,?))
--   table state asc:           SCAN mr_red_actions USING INDEX ix_mr_red_actions_state_ca
--   table repo desc cursor:    SEARCH mr_red_actions USING INDEX ix_mr_red_actions_repo_ca ((repo,created_at)<(?,?))
--   table charge asc cursor:   SEARCH mr_red_actions USING INDEX ix_mr_red_actions_charged ((charged_minutes,created_at)>(?,?))
--   charges:                   SEARCH mr_red_actions USING INDEX ix_mr_red_actions_charged (charged_minutes>?) | USE TEMP B-TREE FOR GROUP BY
--   judge state=cleared:       SEARCH mr_red_actions USING INDEX ix_mr_red_actions_state_ca (state=?)
--   judge lever=codefix:       SEARCH mr_red_actions USING INDEX ix_mr_red_actions_lever_ca (lever=?)
--   retention ids:             SEARCH mr_red_actions USING INDEX ix_mr_red_actions_created (created_at<?)
-- (sort=time reads ix_mr_red_actions_created of 202611111407-bh-9532-mr-red.sql.)

-- GET /api/mr-red/table?sort=lever (ORDER BY lever, created_at, id, either
-- direction, and its keyset cursor) and the judge's GET /api/mr-red/actions?lever=
-- (lever = ?, created_at DESC, id DESC).
CREATE INDEX IF NOT EXISTS ix_mr_red_actions_lever_ca ON mr_red_actions(lever, created_at, id);
-- GET /api/mr-red/table?sort=state and the judge's GET /api/mr-red/actions?state=cleared.
CREATE INDEX IF NOT EXISTS ix_mr_red_actions_state_ca ON mr_red_actions(state, created_at, id);
-- GET /api/mr-red/table?sort=repo. ix_mr_red_actions_repo (repo, created_at
-- DESC, id DESC) mixes directions, so it cannot serve ORDER BY repo ASC,
-- created_at ASC, id ASC (or all DESC) without a temp B-tree.
CREATE INDEX IF NOT EXISTS ix_mr_red_actions_repo_ca ON mr_red_actions(repo, created_at, id);
-- GET /api/mr-red/table?sort=charge and GET /api/mr-red/charges
-- (WHERE charged_minutes > 0 AND created_at >= ?: a range over the few charged rows).
CREATE INDEX IF NOT EXISTS ix_mr_red_actions_charged ON mr_red_actions(charged_minutes, created_at, id);

-- The judge's knobs. Each reader's code fallback is the same value as the seed.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('staff.mr-red.green_hours','24','BH-9543: a cleared row whose check stays green on main this many hours gets cleared_at. Reader bin/staff/mr-red-judge.sh (staff_knob; fallback 24).','seed','2026-11-11T14:11:00Z'),
  ('staff.mr-red.return_charge_factor','2','BH-9543: a red that returns on the same fingerprint is charged this many times its red minutes. Reader bin/staff/mr-red-judge.sh (staff_knob; fallback 2).','seed','2026-11-11T14:11:00Z'),
  ('staff.mr-red.spend_tripwire_usd_day','50','BH-9543: Mr Red LLM spend (lane mr-red) in one UTC day over this many USD = one warn beat per day, never a stop. Reader bin/staff/mr-red-judge.sh (mrr_setting; fallback 50).','seed','2026-11-11T14:11:00Z'),
  ('retention.mr_red_actions.days','365','BH-9543: terminal mr_red_actions rows older than this many days are deleted (rule mr_red_actions.age, dry run first). Reader POST /api/retention/run (fallback 365, the rule def).','seed','2026-11-11T14:11:00Z'),
  ('staff.mr-red.red_sample_min','5','BH-9543: the minutes one red slot counts (the tick cadence of cron/lanes/781-staff-mr-red.cron). Reader bin/staff/mr-red-judge.sh (staff_knob; fallback 5).','seed','2026-11-11T14:11:00Z'),
  ('staff.mr-red.red_classes','pr-red,parked,dequeued','BH-9543: comma list of the item classes that count as a red PR for red_minutes. Reader bin/staff/mr-red-judge.sh (mrr_setting; fallback pr-red,parked,dequeued).','seed','2026-11-11T14:11:00Z'),
  ('staff.mr-red.test_edit_levers','codefix','BH-9543: comma list of the levers whose rows can carry evidence_json.test_changes (the loosened-test charge). Reader bin/staff/mr-red-judge.sh (mrr_setting; fallback codefix).','seed','2026-11-11T14:11:00Z'),
  ('staff.mr-red.loosened_window_days','30','BH-9543: the judge reads test-edit rows back this many days for the loosened-test charge. Reader bin/staff/mr-red-judge.sh (staff_knob; fallback 30).','seed','2026-11-11T14:11:00Z'),
  ('staff.mr-red.judge_every_min','60','BH-9543: the hourly part of the judge (red_minutes sample, cleared_at, spend) runs at most once per this many minutes. Reader bin/staff/mr-red-judge.sh (staff_knob; fallback 60).','seed','2026-11-11T14:11:00Z'),
  ('staff.mr-red.judge_page_max','10','BH-9543: the most pages of 100 rows one judge read follows. Reader bin/staff/mr-red-judge.sh (staff_knob; fallback 10).','seed','2026-11-11T14:11:00Z');
