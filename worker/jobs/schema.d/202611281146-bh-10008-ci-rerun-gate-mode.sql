-- BH-10008: the CI re-run gate's emergency switch (bin/lib/mc/rerun-gate.sh,
-- _crg_mode). `on` (this seed) = the gate decides: a deterministic red is never
-- re-run on the same head, an infra or unknown red once. `off` = the gate
-- allows any failed run once, as before BH-10008. A per-repo row
-- ci_rerun_gate.mode.<owner>/<repo> wins over this one. No table is created.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('ci_rerun_gate.mode','on','BH-10008: on = the CI re-run gate decides (deterministic red: no re-run; infra or unknown: one); off = any failed run once. Per repo: ci_rerun_gate.mode.<owner>/<repo>','seed','2026-11-24T22:00:00Z');
