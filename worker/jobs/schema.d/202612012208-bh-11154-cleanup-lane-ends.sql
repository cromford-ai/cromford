-- ── BH-11154: end states for the two cleanup lanes ──────────────────────────
-- Read by bin/builds-retention.sh (setting_get, daily on every box):
--   builds_retention.unreadable_age_days  a rule-2 group with no ticket id moves
--       once its newest name stamp is older than N + 1 days. 0 = off (kept as
--       tracker-unreadable). Code fallback 30.
--   builds_retention.growth_moved_min  one warn alert when dirs rose on 3 real
--       runs in a row and each moved fewer than N dirs. 0 = off. Code fallback 10.
--   builds_retention.growth_span_days  those 3 run lines must be at most N days
--       old. Code fallback 4.
-- Read by POST /api/secrets/envelope/sweep (src/routes/secret-envelope-apply.js):
--   secret_envelope_events_unarchived_delete  1 = with no ARCHIVE binding, a
--       real sweep deletes events older than the retention row with no copy,
--       except the newest event of each envelope and its `stored` event (the
--       rows every state reader uses); the run's one `sweep` event is the
--       audit row. 0 = keep them. Code fallback 0 (a settings outage deletes
--       nothing).
-- No CREATE TABLE: seed rows in the shared settings table only.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('builds_retention.unreadable_age_days','30','BH-11154: days after which a builds-retention rule-2 group with no ticket id moves; 0 = off. Code default 30','seed','2026-11-30T21:30:00Z'),
  ('builds_retention.growth_moved_min','10','BH-11154: builds-retention growth alert when dirs rise on 3 real runs that each move fewer dirs than this; 0 = off. Code default 10','seed','2026-11-30T21:30:00Z'),
  ('builds_retention.growth_span_days','4','BH-11154: the 3 run lines of the builds-retention growth alert are at most this many days old. Code default 4','seed','2026-11-30T21:30:00Z'),
  ('secret_envelope_events_unarchived_delete','1','BH-11154: 1 = with no archive bound, the envelope sweep deletes events past retention with no copy, never the newest or stored event of an envelope (one sweep event per run is the audit row); 0 = keep. Code default 0','seed','2026-11-30T21:30:00Z');
