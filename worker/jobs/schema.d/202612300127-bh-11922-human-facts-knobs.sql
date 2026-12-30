-- ── BH-11934 (BH-11922.0): the knobs of the human-facts step ─────────────────
-- Settings seeds only: no table, no index, no retention change (D1 is SQLite,
-- so RLS does not apply). INSERT OR IGNORE: a re-apply changes nothing and an
-- operator's value stays. The once-only record is the existing `ledgers`
-- table, kind human_facts.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('human_facts.enabled','1','BH-11934: 0 turns off the facts step (a closed blocker rebuilds its plan_blocked ticket). Reader bin/human-gate-sweep.sh; any other value, no row or an outage is on.','seed','2026-12-28T00:01:00Z'),
  ('human_facts.scan_max','50','BH-11934: plan_blocked tickets that name a blocker, checked per tick over all projects, oldest first, 1..200. Reader bin/human-gate-sweep.sh; fallback 50.','seed','2026-12-28T00:01:00Z'),
  ('human_facts.claim_stale_s','1800','BH-11934: seconds until another run may take over a human_facts ledger row left at started, 30..86400. Reader bin/lib/human-facts-act.sh; fallback 1800.','seed','2026-12-28T00:01:00Z'),
  ('human_facts.launch_timeout_s','300','BH-11934: seconds one bin/launch-fastpath.sh run may take, 1..1800. Reader bin/lib/human-facts-act.sh; fallback 300.','seed','2026-12-28T00:01:00Z');
