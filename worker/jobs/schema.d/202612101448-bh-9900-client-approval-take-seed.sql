-- ── BH-9900 (BH-9887 slice C1): the client approval take knobs ─────────────
-- Readers: bin/lib/client-approval.sh (ca_knob) from
-- bin/merge-conductor.d/bh-9900-client-approval-take.sh and
-- bin/client-approval-take.sh (poll_s, hold_reason_max_chars), and the jobs
-- worker's board seam worker/jobs/src/lib/client-approval-board.js through
-- routes/client-approvals.js (confirm_timeout_ms, hold_reason_max_chars).
-- No table is created here, so no index, RLS or retention rule applies. The
-- approval itself is a verdicts row (idx_verdicts_pr_head); the marker files
-- keep the C0 prune (marker_keep_d).
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('client_approval_board.poll_s','60','BH-9900: seconds between two approval checks of one withheld PR head (one jobs worker call per head per interval); code fallback CA_POLL_S_DEFAULT','seed','2026-11-28T18:37:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('client_approval_board.hold_reason_max_chars','500','BH-9900: characters of the client hold reason the worker returns and the ticket comment repeats at most; code fallback CA_HOLD_REASON_MAX_DEFAULT (box) and the route fallback (worker)','seed','2026-11-28T18:37:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('client_approval_board.confirm_timeout_ms','10000','BH-9900: milliseconds the jobs worker waits for the product board GET /approvals answer; code fallback CONFIRM_TIMEOUT_MS_DEFAULT in worker/jobs/src/lib/client-approval-board.js','seed','2026-11-28T18:37:00Z');
