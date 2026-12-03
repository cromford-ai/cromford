-- ── BH-11321 (slice C1 of BH-11148): the unblock tick's per-project time limit ──
-- bin/unblock.sh reads these rows through lane_env_apply unblock (the knob
-- files in catalog/lanes.d/unblock.knobs.d/). No table is created here.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('lane.unblock.unblock_project_timeout_s','540','BH-11321: seconds one project child of the unblock cron tick may run before timeout stops it (tick <p>: stopped by the time limit); integer 1-560; code fallback 540 (UB_LIMIT in bin/unblock.sh)','seed','2026-12-02T00:00:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('lane.unblock.unblock_project_kill_grace_s','10','BH-11321: seconds between TERM and KILL for a project child of the unblock tick past its limit (timeout -k); integer 1-30; code fallback 10 (UB_GRACE in bin/unblock.sh)','seed','2026-12-02T00:00:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('lane.unblock.unblock_time_limit_alert_after','3','BH-11321: stopped-by-the-time-limit ticks of one project in a row before one warn alert unblock-time-limit-<p>; integer 1-100; code fallback 3 (UB_ALERT_AFTER in bin/unblock.sh)','seed','2026-12-02T00:00:00Z');
