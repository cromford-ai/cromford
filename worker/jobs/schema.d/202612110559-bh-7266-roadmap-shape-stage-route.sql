-- stage.roadmap-shape: the roadmap-shape lane's route (BH-7266), copied from
-- the stage.plan route (position 0, claude runner), so no model literal
-- enters. The lane calls bin/agent-call.sh with stage roadmap-shape and role
-- plan. Guarded like 0014-bh-5620: an operator's route or route change wins.
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'stage.roadmap-shape', 0, m.model, m.runner, 'seed', '2026-12-11T05:45:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'stage.plan' AND m.position = 0 AND m.runner = 'claude'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'stage.roadmap-shape')
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'stage.roadmap-shape');
