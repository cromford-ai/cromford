-- ── BH-7243.3 (BH-7266): roadmap wave shaping knobs ─────────────────────────
-- Settings rows only. No table is created here: roadmap_waves, roadmap_ideas,
-- roadmap_decisions and their indexes are in
-- 202610182038-bh-7243-roadmap-ideas.sql. settings is created by
-- 0000-base.sql, which sorts first.
-- Reader: src/routes/roadmap-waves.js, through settingsRows (one memoized
-- settings read per request). The lane bin/roadmap-shape.sh reads none of
-- them directly: the routes apply them. The console reads wave_max_ideas
-- (GET /api/roadmap/waves max_ideas) and the two poll rows (GET
-- /api/roadmap/waves/:id poll) from the answers.
-- Note: docs/notes/2026-10-17-BH-7243.3-roadmap-waves.md.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('roadmap.wave_max_ideas','8','BH-7243.3: the most ideas one roadmap wave may hold (1..50). Read by POST /api/roadmap/waves (a larger request is a 400 that carries max_ideas) and shown to the console FLESH OUT A WAVE bar','seed','2026-10-17T06:01:00Z'),
  ('roadmap.wave_shape_stale_min','60','BH-7243.3: minutes after which a shaping roadmap wave is claimable again by POST /api/roadmap/waves/claim (30..1440; a smaller value is raised to 30, above the 1500 s ROADMAP_SHAPE_TIMEOUT_S max, so a live model call is never claimed twice)','seed','2026-10-17T06:01:00Z'),
  ('roadmap.wave_decisions_max','100','BH-7243.3: the most roadmap_decisions rows the wave claim answer carries to the shaping lane, newest first per kind (1..500)','seed','2026-10-17T06:01:00Z'),
  ('roadmap.wave_list_limit','20','BH-7243.3: the default number of waves GET /api/roadmap/waves lists for a project (1..50); ?limit= may ask for 0..50','seed','2026-10-17T06:01:00Z'),
  ('roadmap.wave_fp_limit','5','BH-7243.3: the most waves GET /api/roadmap/waves?input_fp= returns, the shaping lane dedup lookup (1..50)','seed','2026-10-17T06:01:00Z'),
  ('roadmap.wave_view_poll_s','10','BH-7243.3: seconds between two reads of the console wave page while the wave is requested or shaping (5..300), sent in the GET /api/roadmap/waves/:id answer','seed','2026-10-17T06:01:00Z'),
  ('roadmap.wave_view_poll_max','120','BH-7243.3: the most reads the console wave page makes while the wave is requested or shaping (1..1000), sent in the GET /api/roadmap/waves/:id answer','seed','2026-10-17T06:01:00Z');
