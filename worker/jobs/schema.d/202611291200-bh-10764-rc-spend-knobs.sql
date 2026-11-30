-- ── BH-10764: GET /api/metrics/rc-spend read-limit knobs ───────────────────────
-- worker/jobs/src/routes/rc-spend.js reads these rows in its one settings
-- statement (rcSpendKnobs). No table is created here.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('metrics.rc_spend.group_cap','200','BH-10764: the most project/stage/rc/reason groups one GET /api/metrics/rc-spend answer carries (truncated: true past it); integer 1-5000; code fallback 200 (RC_SPEND_GROUP_CAP in worker/jobs/src/routes/rc-spend.js)','seed','2026-11-29T00:00:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('metrics.rc_spend.max_window_days','8','BH-10764: the longest since..until window GET /api/metrics/rc-spend reads, so the idx_cost_rows_ts range stays selective; integer 1-31; code fallback 8 (RC_SPEND_MAX_WINDOW_DAYS in worker/jobs/src/routes/rc-spend.js)','seed','2026-11-29T00:00:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('metrics.rc_spend.reason_max_chars','160','BH-10764: the most characters of the cost row note end= reason one GET /api/metrics/rc-spend group key keeps; integer 8-2000; code fallback 160 (RC_SPEND_REASON_MAX_CHARS in worker/jobs/src/routes/rc-spend.js)','seed','2026-11-29T00:00:00Z');
