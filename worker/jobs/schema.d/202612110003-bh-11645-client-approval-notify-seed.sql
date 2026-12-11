-- ── BH-11645 (BH-9887 scope 3): the approval.decided notify knob ───────────
-- Reader: bin/client-approval-notify.sh through ca_knob (bin/lib/
-- client-approval.sh); code fallback CA_NOTIFY_MAX_HEADS_DEFAULT in that
-- script. No table is created here, so no index, RLS or retention rule
-- applies. INSERT OR IGNORE: a re-apply changes nothing and an operator's
-- value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('client_approval_board.notify_max_heads','3','BH-11645: the most open PR heads of one ticket that one board approval.decided notify asks the jobs worker about (one take run each, newest first); code fallback CA_NOTIFY_MAX_HEADS_DEFAULT in bin/client-approval-notify.sh','seed','2026-12-11T00:03:00Z');
