-- ── BH-12075: the bounds of Archie's union validators ──────────────────────
-- Settings seeds only: no table, no index. Reader: afm_rr_run in
-- bin/lib/archie-fm-repair.sh. The code fallbacks there are the same values.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('archie.fm.validator_s','10','BH-12075: seconds one check of a resolved .sql, .js or .sh union may take (1 to 300); past it the path is refused and goes to the fix round','seed','2026-12-31T04:30:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('archie.fm.validator_mb','512','BH-12075: MB of memory the check of a resolved .sql union may use (128 to 4096); past it the path is refused','seed','2026-12-31T04:30:00Z');
