-- BH-10908 (slice C1 of BH-9048): the stages that may use a stage render of
-- rules/topics/ in place of the full ~/.claude/CLAUDE.md (bin/lib/stage-rules.sh,
-- SR_STAGES_FALLBACK is the code fallback of this row). The switch itself is the
-- per-project row rules.stage_render.<project>.enabled; no such row is seeded,
-- so no row = off for every project. No table is created.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('rules.stage_render.stages','plan review','BH-10908: stages (space or comma list) that use the stage render when rules.stage_render.<project>.enabled = 1; any other stage keeps the full ~/.claude/CLAUDE.md','seed','2026-11-29T10:37:00Z');
