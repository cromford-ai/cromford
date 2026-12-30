-- ── BH-11974: how long a caller token lives ─────────────────────────────────
-- POST /api/caller/tokens (src/routes/caller.js) reads caller_auth.ttl_h.<kind>,
-- a whole number of hours from 1 to 8760. A missing or bad row uses the code
-- fallback, the same numbers. A change applies to the next mint only.
-- No table is created here, so no index applies (rows of the settings table).
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('caller_auth.ttl_h.hub', '24', 'BH-11974: hours a hub caller token lives.', 'seed', '2026-12-28T20:20:00Z'),
  ('caller_auth.ttl_h.box', '168', 'BH-11974: hours a box caller token lives.', 'seed', '2026-12-28T20:20:00Z'),
  ('caller_auth.ttl_h.builder', '72', 'BH-11974: hours a builder caller token lives.', 'seed', '2026-12-28T20:20:00Z'),
  ('caller_auth.ttl_h.lane', '24', 'BH-11974: hours a lane caller token lives.', 'seed', '2026-12-28T20:20:00Z'),
  ('caller_auth.ttl_h.operator', '720', 'BH-11974: hours a operator caller token lives.', 'seed', '2026-12-28T20:20:00Z'),
  ('caller_auth.ttl_h.enrol', '168', 'BH-11974: hours a enrol caller token lives.', 'seed', '2026-12-28T20:20:00Z');
