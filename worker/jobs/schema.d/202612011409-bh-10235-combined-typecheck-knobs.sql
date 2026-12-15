-- ── BH-10235: the combined type check before the merge queue ───────────────
-- lane.merge-conductor.project-3.mc_combined_typecheck = 1: the merge conductor
-- type-checks project-3's READY PRs together on main plus its QUEUED PRs before
-- it enqueues them (bin/merge-conductor.d/bh-10235-combined-typecheck.sh,
-- bin/prequeue-combined.sh). Every other project stays on the registry
-- default 0 (off). Rollback: set this row to 0.
-- No table is created here, so no index or RLS applies.
-- INSERT OR IGNORE: an operator's row survives a re-apply.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.merge-conductor.project-3.mc_combined_typecheck','1','BH-10235: type-check project-3 READY PRs together before the Mergify queue; hold out the PR that breaks the set (0 = off)','seed','2026-11-26T15:57:00Z');
-- lane.merge-conductor.project-3.mc_combined_typecheck_max_probes = 4: one probe
-- of project-3 on the hub is 2.5 to 4 minutes (measured 2026-11-26: install 8 s,
-- prisma generate 6 s, type check 151 s and 231 s), so 4 probes stay under the
-- 1200 s run timeout. 4 probes find the breaker and its collider in a set of 2;
-- a larger red set ends `incomplete` and the rest enters unchecked. The
-- registry default stays 12 for projects with a faster check.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.merge-conductor.project-3.mc_combined_typecheck_max_probes','4','BH-10235: project-3 probes cost 2.5 to 4 minutes on the hub; 4 probes stay under the 1200 s run timeout (registry default 12)','seed','2026-11-26T15:57:00Z');
