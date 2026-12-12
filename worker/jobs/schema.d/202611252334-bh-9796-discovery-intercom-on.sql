-- BH-9796: the Intercom product key of project-6-os.
-- The product key project-6-os (INSERT OR IGNORE: an operator row is kept).
-- The sources row is NOT changed here: the schema folder is additive-only
-- (tests/schema-additive.bh-1000-test.sh), so the BH-9795 default `sentry`
-- stays (decided by the operator on 2026-12-11). The operator turns Intercom on with
-- bin/discovery-setup.sh --project project-6-os --sources sentry,intercom,
-- in the same step as adding DISCOVERY_INTERCOM_TOKEN to env/project-6-os.env.
-- Until then the run reads Sentry only and makes no Intercom request.
-- A second apply changes nothing. No CREATE TABLE, so no index is owed.
-- Reader: lane_env_apply discovery-daily project-6-os (bin/lib/lane-gate.sh).
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.discovery-daily.project-6-os.discovery_ic_product','project-6-os','BH-9796: Intercom product key of project-6-os (project-6-os | project-5). Reader: bin/lib/discovery-daily.sh dd_knobs (fallback empty = intercom not-configured).','seed','2026-11-25T23:34:00Z');
