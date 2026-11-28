-- ── BH-9557 (slice C0): dequeue-watch acts by default; one kill flag per action ──
-- Additive only: no table, no DROP, no UPDATE. One statement per seed
-- (bin/harness-sync.sh applies the file statement by statement, BH-1000).
--
-- The act flag: 0002-base-rest.sql seeded lane.dequeue-watch.dequeue_watch_act
-- at '0' (BH-3859, observe mode). This upsert moves ONLY a row nobody changed
-- (actor seed, value '0') to '1': an operator's row (any other actor) keeps its
-- value, and a second apply matches nothing. It stays INSERT OR IGNORE
-- (tests/schema-additive.bh-1000-test.sh), the 0002 precedent for
-- lane.archie-research.archie_research_usd_cap_day. Read by
-- bin/lib/dequeue-watch/act.sh through lane_env_apply, code fallback 1.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.dequeue-watch.dequeue_watch_act','1','BH-9557: dequeue-watch acts by default (no shadow phase); 0 is an operator observe mode that logs WOULD_<ACTION> only. Code fallback 1 in bin/lib/dequeue-watch/act.sh','seed','2026-11-12T00:00:00Z')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value, note = excluded.note, updated_at = excluded.updated_at
  WHERE settings.actor = 'seed' AND settings.value = '0';
-- The kill flags, default 1 (on). 0 stops that one action kind; the lane
-- claims nothing for it and raises one warn dqw-kill:<kind>. Each is read by
-- bin/lib/dequeue-watch/act.sh (_dqw_killed) as DEQUEUE_WATCH_ACT_<KIND>,
-- code fallback 1.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.dequeue-watch.dequeue_watch_act_requeue','1','BH-9557 kill flag: 0 stops the dequeue-watch plain requeue of a bystander or flake. Code fallback 1','seed','2026-11-12T00:00:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.dequeue-watch.dequeue_watch_act_requeue_solo','1','BH-9557 kill flag: 0 stops the dequeue-watch solo requeue of a PR whose cause is unknown. Code fallback 1','seed','2026-11-12T00:00:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.dequeue-watch.dequeue_watch_act_fix_round','1','BH-9557 kill flag: 0 stops the dequeue-watch fix round for a PR that caused the red. Code fallback 1','seed','2026-11-12T00:00:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.dequeue-watch.dequeue_watch_act_lead_request','1','BH-9557 kill flag: 0 stops the dequeue-watch lead-verdict request for a PR with no standing verdict. Code fallback 1','seed','2026-11-12T00:00:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.dequeue-watch.dequeue_watch_act_hold','1','BH-9557 kill flag: 0 stops the dequeue-watch needs-human hold. Code fallback 1','seed','2026-11-12T00:00:00Z');
