-- ── BH-10593 (BH-10211 scope 3): the break-it runner probe ───────────────────
-- bin/break-it-probe.sh runs bin/lib/break-it.sh bi_exec on two fixed cases as
-- nobody, with no model call. It treats break_it.probe_left_s seconds as the
-- time left, so its run timeout is half of it (the bi_exec rule).
--   break_it.probe_left_s  60..3600; the code fallback is 120 (_bi_int in the probe).
-- INSERT OR IGNORE: a re-apply never changes an operator's value.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('break_it.probe_left_s','120','BH-10593: the seconds bin/break-it-probe.sh treats as left; its run timeout is half of it (60..3600; fallback 120)','seed','2026-11-28T00:00:00Z');
