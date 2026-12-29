-- ── BH-11925: the revert of a bad deploy ───────────────────────────────────
-- Settings seeds only: no table, no index. Reader: bin/lib/deploy-revert.sh
-- (dr_mode, dr_knob). The code fallback of each number is the same value.
-- deploy_watch.mode is observe for every project at release, so the deploy train
-- records the revert it would open and opens none. One project moves to act with
-- its own row, deploy_watch.mode.<project>. An act row counts only while that
-- project's coverage row is complete and the revert drill is green.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('deploy_watch.mode','observe','BH-11925: off | observe | act. What the deploy train does after a failed deploy. Per project: deploy_watch.mode.<project>','seed','2026-12-28T18:30:00Z'),
  ('deploy_watch.drill_max_age_d','40','BH-11925: days a green revert drill allows act mode','seed','2026-12-28T18:30:00Z'),
  ('deploy_watch.stop_ttl_s','604800','BH-11925: seconds the merges pause of a deploy stop lasts (the worker maximum is 604800)','seed','2026-12-28T18:30:00Z'),
  ('deploy_watch.verified_rows','1000','BH-11925: how many verified deploy rows of the fleet the train reads to find the last good deploy of one project (the worker maximum is 1000)','seed','2026-12-28T18:30:00Z');
