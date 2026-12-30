-- ── BH-12016: the live check after a deploy ────────────────────────────────
-- Settings seeds only: no table, no index. Readers: bin/deploy-watch.sh and
-- bin/deploy-revert-review.sh, through dr_knob in bin/lib/deploy-revert.sh. The
-- code fallback of each number is the same value. The mode row and three more
-- numbers are in 202612282315-bh-11925-deploy-revert-knobs.sql.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('deploy_watch.window_min','30','BH-12016: minutes the live check watches a new served sha','seed','2026-12-29T05:33:00Z'),
  ('deploy_watch.recheck_wait_s','30','BH-12016: seconds between a failed check and its one second try','seed','2026-12-29T05:33:00Z'),
  ('deploy_watch.batch_max','20','BH-12016: with more merges than this since the last good sha, no revert is opened','seed','2026-12-29T05:33:00Z'),
  ('deploy_watch.signin_wait_s','20','BH-12016: seconds the sign-in check waits for the QA account; past it the check is unknown','seed','2026-12-29T05:33:00Z'),
  ('deploy_watch.signin_timeout_s','180','BH-12016: seconds one sign-in may take; past it the check is unknown','seed','2026-12-29T05:33:00Z'),
  ('deploy_watch.version_timeout_s','15','BH-12016: seconds one read of the version address may take','seed','2026-12-29T05:33:00Z'),
  ('deploy_watch.claim_stale_s','1800','BH-12016: seconds until the claim of a run that died is taken again (the worker takes 30 to 86400)','seed','2026-12-29T05:33:00Z'),
  ('deploy_watch.parallel','4','BH-12016: projects one box checks at the same time','seed','2026-12-29T05:33:00Z'),
  ('deploy_watch.review_rows','200','BH-12016: how many opened deploy_revert rows the hub reads for an unsent review request, newest first (the worker maximum is 1000)','seed','2026-12-29T05:33:00Z');
