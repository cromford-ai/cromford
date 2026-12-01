-- ── BH-10987 (rest of BH-9424): the impact-lane switch ─────────────────────
-- queue_partition.lanes = off|on. Two readers, both through qp_lanes
-- (bin/lib/queue-partition.sh) and setting_get:
--   1. bin/mergify-sync.sh exports it as MERGIFY_QUEUE_LANES, so a
--      queue_mode=parallel conf renders the parallel .mergify.yml only with on.
--   2. qp_enqueue_step treats a queue_mode=parallel conf as parallel only with
--      on; off is serial, so a missing MERGIFY_CI_KEY never holds a PR.
-- No row, no jobs client, an outage or an unknown value reads as off.
-- Rollback: set off, run bin/mergify-sync.sh apply example-org/cromford and
-- merge its PR. No table is created here (D1, not Supabase: no RLS applies).
-- INSERT OR IGNORE: an operator's row survives a re-apply.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('queue_partition.lanes','off','BH-10987: the impact lanes of a queue_mode=parallel conf (off|on). off: the render is the serial .mergify.yml and the conductor treats the conf as serial. on: bin/mergify-sync.sh apply writes the parallel file and the conductor uploads scopes (fail-closed). Flip checklist: docs/notes/2026-11-30-BH-10987-queue-lanes-flip.md. Rollback: off, then mergify-sync apply','seed','2026-11-30T02:12:00Z');
