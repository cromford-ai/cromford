-- BH-10909 (slice C2 of BH-9048): the stage arm of the stage-rules A/B replay
-- (bin/stage-rules-ab.sh). The replay calls agent-call with the project label
-- cromford-ab-stage, and this row turns the stage render on for that label
-- through C1's resolver (bin/lib/stage-rules.sh). No lane uses the label except
-- this replay. The full arm (cromford-ab-full) has no row, so it keeps the
-- full rules. The live row rules.stage_render.cromford.enabled is not
-- seeded or changed. No table is created. The lane's day cap is seeded as the
-- settings row lane.stage-rules-ab.llm_usd_cap_day = 60 (the registry knob
-- default stays 0, as the bh-2533 ratchet requires of every agent-call lane).
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('rules.stage_render.cromford-ab-stage.enabled','1','BH-10909: the stage arm of the stage-rules A/B replay (bin/stage-rules-ab.sh); no lane uses the project label cromford-ab-stage except that replay','seed','2026-12-04T12:56:00Z'),
  ('lane.stage-rules-ab.llm_usd_cap_day','60','BH-10909: dollars the stage-rules A/B replay lane may spend a UTC day (bin/lib/llm-gate.sh), the same as STAGE_RULES_AB_MAX_USD','seed','2026-12-04T12:56:00Z');
