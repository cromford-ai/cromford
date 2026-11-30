-- BH-10089: cromford blocked-resolver fix rounds run on the Fly pool. The
-- row was set to fly by hand on 2026-11-25 11:14Z; this seed makes it durable.
-- Before it, every cromford fix round ran on box-small under
-- FIX_ROUND_RUN_MAX 1. The reader is frp_placed (bin/lib/fix-round-pool.sh),
-- called by bin/fix-round-claim.sh on the project box; it moves a round only
-- when the project routing is pool|0. KILL KNOB: set this row to box. The next
-- claimed round then runs on the project box, with no deploy. INSERT OR IGNORE
-- keeps an operator value. No table is created, so no index and no retention
-- rule apply.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane_placement.blocked-resolver-fix.cromford','fly','BH-10089: cromford fix rounds run on the Fly pool; set box to return them to the project box with no deploy','seed','2026-11-29T00:00:00Z');
