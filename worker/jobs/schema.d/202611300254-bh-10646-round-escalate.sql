-- build.escalated: the model route of EXECUTE and FIX on a build round at or
-- above ROUND_ESCALATE_AT (BH-10646, bin/lib/round-escalate.sh re_models).
-- Rank 0 is a copy of build.review rank 0 (the strongest rung a build uses
-- today), rank 1 a copy of build.execute rank 0, both on the claude runner, so
-- no model literal enters. Rank 1 is seeded only once rank 0 exists, so the
-- ladder never starts at rank 1. Guarded like bh-9795: an operator's route or
-- route change for the role wins. Reads and writes go through the unique
-- index idx_model_routes_key (coalesce(project,''), role, position); no new
-- table, so no new index or retention rule.
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'build.escalated', 0, m.model, m.runner, 'seed', '2026-11-28T11:44:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'build.review' AND m.position = 0 AND m.runner = 'claude'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'build.escalated' AND x.position = 0)
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'build.escalated');
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'build.escalated', 1, m.model, m.runner, 'seed', '2026-11-28T11:44:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'build.execute' AND m.position = 0 AND m.runner = 'claude'
    AND EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'build.escalated' AND x.position = 0 AND x.updated_by = 'seed')
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'build.escalated' AND x.position = 1)
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'build.escalated');
