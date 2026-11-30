-- ── BH-10643: queue-solo sources, fragment-aware break-risk score ──────────
-- No table, no column and no index is created here: 7 settings seeds only.
-- Reader: bin/lib/queue-risk.sh qr_rules_load (all seven rows, once per
-- conductor tick). Each row's code fallback is the QR_*_DEFAULT constant named
-- in its note (tests/queue-risk-globs.bh-10643-test.sh G7 pins seed = fallback).
-- queue_risk.globs.fragment: paths that count as neither `registry` nor
--   `shared_lib` (a *.d/ fragment is one ticket's own file).
-- queue_risk.globs.solo_paths: the operator rule's exception paths (CI, the
--   Mergify config, the merge conductor and queue code). A PR that touches one
--   routes solo whatever its score; a manual queue-solo on such a PR is not
--   alerted (QRISK_MANUAL_SOLO).
-- queue_risk.shared_lib_min_lanes: a bin/lib/ path counts `shared_lib` only
--   when this many top-level bin/*.sh lanes source it.
-- queue_risk.solo_share_hours / queue_risk.solo_share_max: the daily
--   QRISK_SHARE window, and the solo share (percent, strictly above) that sends
--   one QRISK_SOLO_SHARE warn alert a day. The alert stops nothing.
-- queue_risk.share_read_limit: rows of GET /api/queue-risk the daily share
--   reads (200 is the route's maximum; ~60 enqueued heads a day fit).
-- queue_risk.source_read_limit: rows of GET /api/queue-risk?repo=&pr= the
--   label-source read takes to find a PR's last tagged row (1..200).
-- queue_risk.mode is NOT seeded here: it stays `shadow` (0011).
-- INSERT OR IGNORE: an operator's row survives a re-apply.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('queue_risk.globs.fragment','catalog/lanes.d/*.knobs.d/* catalog/*.d/* bin/*.d/* config/*.d/*','BH-10643: paths that count as neither registry nor shared_lib in the break-risk score. Reader: bin/lib/queue-risk.sh _qr_first_kept (fallback QR_GLOBS_DEFAULT_fragment)','seed','2026-11-28T14:45:00Z'),
  ('queue_risk.globs.solo_paths','.github/* .mergify.yml config/mergify/* bin/merge-conductor.sh bin/merge-conductor.d/* config/merge-conductor.d/* bin/lib/mc/* bin/lib/merge-conductor-lib.sh bin/lib/queue-risk.sh bin/mergify-template.sh','BH-10643: the operator rule exception paths; a PR touching one routes solo, and a manual queue-solo on it is not alerted. Reader: bin/lib/queue-risk.sh qr_score (fallback QR_GLOBS_DEFAULT_solo_paths)','seed','2026-11-28T14:45:00Z'),
  ('queue_risk.shared_lib_min_lanes','3','BH-10643: a bin/lib path counts shared_lib only when this many top-level bin/*.sh lanes source it. Reader: bin/lib/queue-risk.sh _qr_lib_lanes (fallback QR_SHARED_LIB_MIN_LANES_DEFAULT)','seed','2026-11-28T14:45:00Z'),
  ('queue_risk.solo_share_max','40','BH-10643: percent; one QRISK_SOLO_SHARE warn alert a day when the solo share of enqueues is strictly above it. Reader: bin/lib/queue-risk.sh qr_share_daily (fallback QR_SOLO_SHARE_MAX_DEFAULT)','seed','2026-11-28T14:45:00Z'),
  ('queue_risk.solo_share_hours','24','BH-10643: the window in hours of the daily QRISK_SHARE line. Reader: bin/lib/queue-risk.sh qr_share_daily (fallback QR_SOLO_SHARE_HOURS_DEFAULT)','seed','2026-11-28T14:45:00Z'),
  ('queue_risk.share_read_limit','200','BH-10643: rows of GET /api/queue-risk the daily QRISK_SHARE line reads (the route maximum is 200). Reader: bin/lib/queue-risk.sh qr_share_daily (fallback QR_SHARE_READ_LIMIT_DEFAULT)','seed','2026-11-28T14:45:00Z'),
  ('queue_risk.source_read_limit','20','BH-10643: rows of GET /api/queue-risk?repo=&pr= the label-source read takes to find the PR last tagged row (1..200). Reader: bin/lib/queue-risk.sh _qr_label_source (fallback QR_SOURCE_READ_LIMIT_DEFAULT)','seed','2026-11-28T14:45:00Z');
