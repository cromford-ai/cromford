-- ── BH-11585: the no-output and cost-per-pr alerts, their limits ────────────
-- bin/lib/no-output.sh (noo_check, called by bin/pipeline-health.sh) reads
-- these rows with setting_get. Each value is a whole number; no row, or a value
-- out of range, is the code fallback named in the note. Alerts only: no row
-- here pauses a board or stops a build.
-- No CREATE TABLE: settings rows only, so no index and no retention rule apply.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('health.no_output.min_builds','20','BH-11585: build jobs a project must start in 24 h before 0 PRs opened is a no-output alert; whole number 1-100000; code fallback 20 (bin/lib/no-output.sh)','seed','2026-12-08T12:00:00Z'),
  ('health.no_output.every_s','3600','BH-11585: seconds between two runs of the no-output and cost-per-pr check in bin/pipeline-health.sh; whole number 0-86400, 0 = both alerts off; code fallback 3600 (bin/lib/no-output.sh)','seed','2026-12-08T12:00:00Z'),
  ('health.cost_per_pr.max_usd','150','BH-11585: 7-day list cost per merged PR of a project, in USD, above which the cost-per-pr alert fires; whole number 1-1000000; code fallback 150 (bin/lib/no-output.sh)','seed','2026-12-08T12:00:00Z'),
  ('health.cost_per_pr.min_builds','10','BH-11585: build jobs a project must have in 7 d before the cost-per-pr alert can fire; whole number 1-100000; code fallback 10 (bin/lib/no-output.sh)','seed','2026-12-08T12:00:00Z');
