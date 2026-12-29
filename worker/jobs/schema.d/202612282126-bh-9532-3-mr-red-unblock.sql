-- ── BH-9542 (BH-9532.3, #9542): Mr Red unblock (freeze lift, unstick, prod migration) ──
-- The knobs of bin/staff/mr-red-collect.d/40-main-red.sh, 50-parks.sh,
-- 55-ttl-green.sh, bin/staff/mr-red.d/40-freeze.sh, 50-unstick.sh,
-- 60-migration.sh and bin/lib/mr-red-unblock.sh, bin/lib/mr-red-apply.sh.
-- Settings rows only: no CREATE TABLE, so no index and no retention rule (the
-- levers write mr_red_actions rows of 202611111407-bh-9532-mr-red.sql, whose
-- retention is BH-9539's). D1, so no RLS. Add-only: INSERT OR IGNORE, no DROP,
-- ALTER or DELETE. No authority row: the four authority rows stay as
-- 202611111407 seeds them (off).
-- Number knobs are read with `staff_knob mr-red <k> <fallback>`, text rows with
-- `mrr_setting <k> <fallback>`. Each reader's code fallback is the seed value.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('staff.mr-red.park_ttl_min','120','BH-9542: a conductor park (BLOCKED_HUMAN, RED_TWICE) older than this many minutes is an unstick item, when MC_TTL_<STATE> is unset (120 = the conductor BLOCKED_HUMAN TTL of 7200 s). Reader bin/staff/mr-red-collect.d/50-parks.sh (staff_knob; fallback 120)','seed','2026-12-15T04:00:00Z'),
  ('staff.mr-red.relabel_after_min','10','BH-9542: this many minutes after a freeze lift, the PRs that still carry the pause label are relabeled and requeued (two breaker ticks of 5 min). Reader bin/staff/mr-red-collect.d/40-main-red.sh (staff_knob; fallback 10)','seed','2026-12-15T04:00:00Z'),
  ('staff.mr-red.queue_stale_min','30','BH-9542: an enqueue that Mergify did not acknowledge after this many minutes means the queue is broken (a direct merge needs authority.merge=on too). Reader bin/staff/mr-red.d/50-unstick.sh (staff_knob; fallback 30)','seed','2026-12-15T04:00:00Z'),
  ('staff.mr-red.unblock_tries','3','BH-9542: the most tries (approach <base>, <base>:t2, ...) per unblock approach; past it the outcome row is declined tries-spent. Reader bin/lib/mr-red-unblock.sh mru_try (staff_knob; fallback 3)','seed','2026-12-15T04:00:00Z'),
  ('staff.mr-red.unblock_repos','example-org/cromford','BH-9542: comma list of the repos the unblock collectors and levers act on; - = none. Reader bin/lib/mr-red-unblock.sh mru_repo_ok (mrr_setting; fallback HARNESS_REPO from bin/lib/deployment.sh, example-org/cromford)','seed','2026-12-15T04:00:00Z'),
  ('staff.mr-red.apply_path.cromford','-','BH-9542: how lever 60 applies a migration to production for this project: - or empty = not configured (no apply, an outcome row not-configured); workflow:<file.yml> = dispatch that workflow with inputs file and ref. This repo has no production SQL apply. Reader bin/lib/mr-red-apply.sh mra_kind (mrr_setting; fallback -)','seed','2026-12-15T04:00:00Z');
