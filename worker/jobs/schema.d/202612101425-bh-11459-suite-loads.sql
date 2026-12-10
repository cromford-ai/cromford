-- ── BH-11459 (C0): the recorded load map of each suite, its knobs ─────────────
-- Read by worker/jobs/src/routes/suite-loads.js (readLoadsKnobs) on every
-- PUT /api/suite-results/loads and POST /api/suite-results/loads/hits; the code
-- fallbacks are LOADS_KNOB_DEFAULTS there, equal to these values. The served
-- put_max_items and post_timeout_s are what bin/suite-loads.sh post uses after
-- its first request. No table is created here: the column suite_results.loads
-- and its index ship in src/lib/core.d/bh-11459-suite-loads.js.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lib.suite-loads.record','1','BH-11459: 1 = the nightly stores each suite''s recorded load set on its suite_results row; 0 = the PUT answers off and writes nothing; fallback 1','seed','2026-12-05T15:19:00Z'),
  ('lib.suite-loads.put_max_items','200','BH-11459: suites one PUT /api/suite-results/loads may carry (more is 413); integer 1-1500; fallback 200','seed','2026-12-05T15:19:00Z'),
  ('lib.suite-loads.max_loads_bytes','262144','BH-11459: bytes of one suite''s loads value; a larger value is counted too_big and not stored; integer 1-1048576; fallback 262144','seed','2026-12-05T15:19:00Z'),
  ('lib.suite-loads.hits_max_suites','4000','BH-11459: suites one POST /api/suite-results/loads/hits may ask (more is 413); integer 1-20000; fallback 4000','seed','2026-12-05T15:19:00Z'),
  ('lib.suite-loads.hits_max_paths','500','BH-11459: paths one POST /api/suite-results/loads/hits may ask (more is 413); integer 1-10000; fallback 500','seed','2026-12-05T15:19:00Z'),
  ('lib.suite-loads.post_timeout_s','30','BH-11459: seconds bin/suite-loads.sh post gives one PUT (curl --max-time) after the first answer; integer 1-600; fallback 30','seed','2026-12-05T15:19:00Z');
