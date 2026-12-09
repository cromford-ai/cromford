-- BH-11379 W2 (#9557 item 6): the knob rows of the READY and QUEUED rungs of
-- the PR age ladder (bin/lib/pr-owner/stale-queue.sh), read once per run by
-- bin/pr-owner-sweep.sh through ph_knob (bin/lib/pr-health.sh): the row wins,
-- then the env, then the code default (the same values as below). 0 turns a
-- rung off, which is the ladder before BH-11379. Settings rows only: no table
-- is created, so no index and no retention rule apply here.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('pr_stale.ready_rung','1','BH-11379: kill flag of the READY rung of the age ladder; 1 = a READY row past pr_stale.ready_merge_minutes gets one keyed conductor run per (PR, head); 0 = off (READY skipped as before)','seed','2026-12-05T00:00:00Z'),
  ('pr_stale.queued_rung','1','BH-11379: kill flag of the QUEUED rung of the age ladder; 1 = a QUEUED row past pr_stale.queued_hours is requeued (no push, no rebase) up to pr_stale.queued_requeue_max per head, then one alert; 0 = off (QUEUED skipped as before)','seed','2026-12-05T00:00:00Z'),
  ('pr_stale.ready_merge_minutes','30','BH-11379: minutes a conductor row stays READY before the age ladder spawns one keyed conductor run for it (the operator, #9557 7161314422); 0 = rung off','seed','2026-12-05T00:00:00Z'),
  ('pr_stale.queued_hours','6','BH-11379: hours a conductor row stays QUEUED before the age ladder requeues it in the merge queue; 0 = rung off','seed','2026-12-05T00:00:00Z'),
  ('pr_stale.queued_requeue_max','3','BH-11379: requeues the age ladder spends on one head of a stale QUEUED PR before it sends one alert (the operator, #9557 7187313552); 0 = rung off','seed','2026-12-05T00:00:00Z');
