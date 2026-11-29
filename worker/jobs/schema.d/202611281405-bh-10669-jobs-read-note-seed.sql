-- ── BH-10669: the jobs-read alert window ─────────────────────────────────────
-- Reader: bin/lib/jobs/read-note.sh (_jrn_window), from the .values of
-- state/settings-cache.json through _setting_cached, never from the worker:
-- the reader runs when a jobs API read just failed. One jobs-read-failed alert
-- per lane, check and box in each window of this many seconds. 3600 = the
-- ticket's "per UTC hour"; no row, no cache or a bad value = 3600 in code.
-- No table is created here, so no index, RLS or retention rule applies.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('jobs.read_note_window_s','3600','BH-10669: seconds per jobs-read-failed alert window, per lane, check and box; no row = 3600 (bin/lib/jobs/read-note.sh)','seed','2026-11-28T14:05:00Z');
