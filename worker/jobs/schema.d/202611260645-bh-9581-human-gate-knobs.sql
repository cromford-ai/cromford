-- ── BH-9581 (BH-9559 slice 2): human gate knobs ────────────────────────────
-- Settings seeds only: no table, no index, no retention change (D1 is SQLite,
-- so RLS does not apply). The table is human_gates
-- (202611121730-bh-9559-human-gates.sql). INSERT OR IGNORE keeps an
-- operator's value, so a re-apply through bin/harness-sync.sh is a no-op.
--   human_gate.sweep_lanes         lanes whose defaultable gates the sweep
--                                  defaults at the deadline (comma list)
--   human_gate.sweep_max_rows      gates one sweep call defaults (1..500)
--   human_gate.reply_scan_max      open gates whose ticket comments one sweep
--                                  tick reads for an ANSWER: reply
--   human_gate.reask_max_per_tick  hold/parked items one re-ask tick handles
--   human_gate.open_max_rows       open gates GET /api/human-gates/open
--                                  returns when the caller gives no limit
--   human_gate.sweep_epoch         the UTC time this file was FIRST applied
--                                  (strftime 'now'; INSERT OR IGNORE keeps the
--                                  first value on every re-apply). An open gate
--                                  created before it gets a deadline of at
--                                  least epoch + human_gate.deadline_hours, so
--                                  no contract-era gate defaults on the first
--                                  sweep tick (BH-9581 review)
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('human_gate.sweep_lanes','plan,conductor,tackler,needs-human','BH-9581: lanes whose defaultable gates get the default at the deadline. Reader: routes/human-gates-sweep.js sweepLanes (comma list, fallback plan,conductor,tackler,needs-human).','seed','2026-11-13T02:10:00Z'),
  ('human_gate.sweep_max_rows','50','BH-9581: gates one POST /api/human-gates/sweep defaults. Reader: routes/human-gates-sweep.js (integer 1..500, fallback 50).','seed','2026-11-13T02:10:00Z'),
  ('human_gate.reply_scan_max','20','BH-9581: open gates whose ticket comments one tick reads for an ANSWER: reply. Reader: bin/human-gate-sweep.sh (fallback 20).','seed','2026-11-13T02:10:00Z'),
  ('human_gate.reask_max_per_tick','20','BH-9581: hold/parked items one re-ask tick handles. Readers: routes/human-gates-reask.js GET /reask-due default limit (1..500, fallback 20), bin/human-gate-reask.sh.','seed','2026-11-13T02:10:00Z'),
  ('human_gate.open_max_rows','50','BH-9581: open gates GET /api/human-gates/open returns with no limit. Reader: routes/human-gates-answer.js (integer 1..500, fallback 50).','seed','2026-11-13T02:10:00Z'),
  ('human_gate.sweep_epoch',strftime('%Y-%m-%dT%H:%M:%SZ','now'),'BH-9581: the time this seed was first applied. An open gate created before it gets a deadline of at least this + human_gate.deadline_hours. Reader: routes/human-gates-sweep.js sweepEpoch (ISO UTC second; anything else = no grace).','seed','2026-11-13T02:10:00Z');
