-- ── BH-9958 (BH-9924.8 to .12): the flow agent's PR arms, diagnosis, panel and
-- retention: knobs, retention windows and two model routes ──────────────────
-- Additive only: INSERT OR IGNORE, one statement per seed (bin/harness-sync.sh
-- applies statement by statement). No table is created here, so no index is
-- due: the tables and their indexes are 202611242152-bh-9924-flow-agent.sql.
-- flow_agent.saved_min_default (60) is that fragment's row; the panel reads it.
-- Each note names its reader and its code fallback.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('flow_agent.diagnose_timeout_s','120','BH-9958: seconds the one cause-unknown model call may take; reader bin/lib/flow-agent/diagnose.sh, code fallback FA_DIAG_TIMEOUT_S_DEFAULT (120)','seed','2026-11-28T15:30:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('flow_agent.pr_comment_max','500','BH-9958: most PR comments the pr_red arm reads in its marker search; reader bin/lib/flow-agent/arms/pr_red_same_test_as_main.sh, code fallback FA_PR_COMMENT_MAX_DEFAULT (500)','seed','2026-11-28T15:30:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('flow_agent.panel_limit','200','BH-9958: most waiting rows GET /api/flow-agent/panel answers; reader worker/jobs/src/routes/flow-agent-panel.js, code fallback PANEL_LIMIT_DEFAULT (200)','seed','2026-11-28T15:30:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('flow_agent.actions_limit','50','BH-9958: most action rows GET /api/flow-agent/actions answers; reader worker/jobs/src/routes/flow-agent-panel.js, code fallback ACTIONS_LIMIT_DEFAULT (50)','seed','2026-11-28T15:30:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('retention.flow_actions.days','180','BH-9958: flow_actions rows older than this many days are archived, then deleted (a claimed row stays); reader rule flow_actions.age in worker/jobs/src/routes/retention.d/bh-9924-flow-agent.js, code fallback def 180','seed','2026-11-28T15:30:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('retention.flow_waiting.days','7','BH-9958: flow_waiting rows not seen for this many days are deleted (a snapshot, not history); reader rule flow_waiting.age in worker/jobs/src/routes/retention.d/bh-9924-flow-agent.js, code fallback def 7','seed','2026-11-28T15:30:00Z');

-- The diagnosis model routes, copied from stage.execute rung 0 (the bh-8537
-- shape), so no model literal enters. The lane role flow.diagnose is what
-- bin/lib/flow-agent/diagnose.sh reads through lane_role_model;
-- stage.flow-diagnose is the BH-2536 R1 row for the agent-call stage. The NOT
-- EXISTS guards keep an operator's cut: a role with a model_route_changes row
-- is never put back.
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'flow.diagnose', 0, m.model, m.runner, 'seed', '2026-11-28T15:30:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'stage.execute' AND m.position = 0 AND m.runner = 'claude'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'flow.diagnose')
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'flow.diagnose');
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'stage.flow-diagnose', 0, m.model, m.runner, 'seed', '2026-11-28T15:30:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'stage.execute' AND m.position = 0 AND m.runner = 'claude'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'stage.flow-diagnose')
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'stage.flow-diagnose');
