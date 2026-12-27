-- ── BH-8923 (BH-7913.6): outgoing webhooks of the hosted board ─────────────
-- A project can subscribe a URL to its hosted-board events. Each write of
-- src/routes/hosted-board.js fans out one delivery row per live subscription
-- whose event filter matches, in the same batch as the write. The delivery
-- lane (bin/hosted-board-deliver.sh, every minute on the hub) calls
-- POST /api/hosted-board-webhooks/drain, which sends the due rows, signed,
-- and retries a failure with backoff until it is dead. The SQL text of every
-- hot read is a named constant in src/lib/hosted-board-webhooks.js, and
-- test/hosted-board-webhooks-explain.bh-8923.test.js runs EXPLAIN QUERY PLAN
-- on those same strings at 120,000 deliveries and 1,000 subscriptions.
-- Doc: docs/HOSTED-BOARD-WEBHOOKS.md.
--
-- TABLES
--   hosted_board_webhooks    one row per subscription: url, event filter
--                            (a JSON array of event kinds, or ["*"]), the
--                            signing secret, revoked_at
--   hosted_board_deliveries  one row per (subscription, event), id
--                            '<webhook id>:<event id>', or one per test-send
--                            ('<webhook id>:ping:<uuid>', event_id NULL).
--                            status: pending, delivered, dead, failed (a
--                            test-send only), cancelled (the hook was revoked).
--                            alerted_at: the lane wrote the alert of a dead row
--
-- INDEXES. Each query and the index that serves it:
--   due scan       WHERE d.status='pending' AND d.next_at <= ?1
--                  ORDER BY d.next_at LIMIT ?2, joined to the live hook by id
--                  idx_hosted_board_deliveries_due (partial, pending only: the
--                  scan reads only due rows, in order, no sort) + the hook PK
--   dead list      WHERE d.status='dead' AND d.alerted_at IS NULL
--                  ORDER BY d.done_at LIMIT ?1, the hook by its PK
--                  idx_hosted_board_deliveries_dead (partial: only the dead rows
--                  whose alert the lane has not confirmed)
--   dead confirm   WHERE id IN (json_each) — the PK
--   delivery list  WHERE webhook_id=?1 ORDER BY created_at DESC LIMIT ?2
--                  idx_hosted_board_deliveries_webhook, read backwards
--   revoke cancel  WHERE webhook_id=?1 AND status='pending'
--                  idx_hosted_board_deliveries_webhook
--   live hooks     WHERE project=?1 AND revoked_at IS NULL ORDER BY created_at
--   revoked hooks  WHERE project=?1 AND revoked_at IS NOT NULL
--                  ORDER BY revoked_at DESC LIMIT ?2
--                  idx_hosted_board_webhooks_project
--   live count     WHERE project=?1 AND revoked_at IS NULL
--                  idx_hosted_board_webhooks_project
--   fan-out join   hosted_board_events by its PK (the event just written),
--                  hooks WHERE project = e.project AND revoked_at IS NULL
--                  idx_hosted_board_webhooks_project, the ticket by its PK
--   retention ids  WHERE created_at < ?1 ORDER BY created_at
--                  idx_hosted_board_deliveries_created
-- EXPLAIN QUERY PLAN at 120,000 deliveries (10% pending, 50 projects) and
-- 1,000 subscriptions (test/hosted-board-webhooks-explain.bh-8923.test.js):
--   due scan       SEARCH d USING INDEX idx_hosted_board_deliveries_due (next_at<?)
--                  BLOOM FILTER ON w (id=?)
--                  SEARCH w USING INDEX sqlite_autoindex_hosted_board_webhooks_1 (id=?)
--   dead list      SCAN d USING INDEX idx_hosted_board_deliveries_dead (the
--                  partial index: unconfirmed dead rows only, in order, LIMIT)
--                  SEARCH w USING INDEX sqlite_autoindex_hosted_board_webhooks_1 (id=?)
--   dead confirm   SEARCH hosted_board_deliveries USING INDEX sqlite_autoindex_hosted_board_deliveries_1 (id=?)
--   delivery list  SEARCH hosted_board_deliveries USING INDEX idx_hosted_board_deliveries_webhook (webhook_id=?)
--   revoke cancel  SEARCH hosted_board_deliveries USING INDEX idx_hosted_board_deliveries_webhook (webhook_id=?)
--   live hooks     SEARCH hosted_board_webhooks USING INDEX idx_hosted_board_webhooks_project (project=? AND revoked_at=?)
--   revoked hooks  SEARCH hosted_board_webhooks USING INDEX idx_hosted_board_webhooks_project (project=? AND revoked_at>?)
--   live count     SEARCH hosted_board_webhooks USING COVERING INDEX idx_hosted_board_webhooks_project (project=? AND revoked_at=?)
--   fan-out join   SEARCH e USING INTEGER PRIMARY KEY (rowid=?)
--                  SEARCH w USING INDEX idx_hosted_board_webhooks_project (project=? AND revoked_at=?)
--                  CORRELATED SCALAR SUBQUERY 1, SCAN j VIRTUAL TABLE: the
--                  json_each of one hook's event filter (a few elements), not
--                  a scan of a large table
--                  SEARCH k USING INDEX sqlite_autoindex_hosted_board_tickets_1 (id=?)
--   retention ids  SEARCH hosted_board_deliveries USING INDEX idx_hosted_board_deliveries_created (created_at<?)
--
-- RETENTION (src/routes/retention.d/bh-8923-hosted-board-deliveries.js, on the
-- hourly bin/d1-retention.sh lane; retention.dry_run applies). A delivery is a
-- send log, not money: it is deleted after retention.hosted_board_deliveries.days
-- (30). Subscriptions are a handful of rows per project and are kept: a
-- revoked one is the record of where events went.
-- D1 is SQLite, not Supabase, so RLS does not apply. Only IF NOT EXISTS and
-- INSERT OR IGNORE, so a re-apply through bin/harness-sync.sh is a no-op.
-- no-retention: hosted_board_webhooks a handful of rows per project; a revoked subscription is kept as the record of where events went
CREATE TABLE IF NOT EXISTS hosted_board_webhooks (
  id TEXT PRIMARY KEY,
  project TEXT NOT NULL,
  url TEXT NOT NULL,
  events TEXT NOT NULL DEFAULT '["*"]',
  secret TEXT NOT NULL,
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  revoked_at TEXT
);
CREATE INDEX IF NOT EXISTS idx_hosted_board_webhooks_project ON hosted_board_webhooks(project, revoked_at, created_at);
CREATE TABLE IF NOT EXISTS hosted_board_deliveries (
  id TEXT PRIMARY KEY,
  project TEXT NOT NULL,
  webhook_id TEXT NOT NULL,
  event_id INTEGER,
  kind TEXT NOT NULL,
  payload TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  attempts INTEGER NOT NULL DEFAULT 0,
  next_at TEXT NOT NULL,
  last_status INTEGER,
  last_error TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  done_at TEXT,
  alerted_at TEXT
);
CREATE INDEX IF NOT EXISTS idx_hosted_board_deliveries_due ON hosted_board_deliveries(next_at) WHERE status = 'pending';
CREATE INDEX IF NOT EXISTS idx_hosted_board_deliveries_dead ON hosted_board_deliveries(done_at) WHERE status = 'dead' AND alerted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_hosted_board_deliveries_webhook ON hosted_board_deliveries(webhook_id, created_at);
CREATE INDEX IF NOT EXISTS idx_hosted_board_deliveries_created ON hosted_board_deliveries(created_at);
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('hosted_board.webhook_max_retries','5','BH-8923: retries after the first send of a hosted-board webhook delivery (an integer >= 1); a failed send past them marks it dead and the lane raises one alert. Reader: drainDue in src/lib/hosted-board-webhooks.js','seed','2026-12-15T07:19:00Z'),
  ('hosted_board.webhook_backoff_base_s','60','BH-8923: seconds before the first retry of a hosted-board webhook delivery (an integer >= 1); retry n waits base x factor^(n-1). Reader: backoffS in src/lib/hosted-board-webhooks.js','seed','2026-12-15T07:19:00Z'),
  ('hosted_board.webhook_backoff_factor','4','BH-8923: the factor of the hosted-board webhook retry backoff (an integer >= 1). Reader: backoffS in src/lib/hosted-board-webhooks.js','seed','2026-12-15T07:19:00Z'),
  ('hosted_board.webhook_timeout_ms','10000','BH-8923: milliseconds one hosted-board webhook POST may take before it counts as a failure (an integer >= 1). Reader: sendOne in src/lib/hosted-board-webhooks.js','seed','2026-12-15T07:19:00Z'),
  ('hosted_board.webhook_error_max_chars','200','BH-8923: characters of a failed send''s error text kept in hosted_board_deliveries.last_error (an integer >= 1). Reader: drainDue in src/lib/hosted-board-webhooks.js','seed','2026-12-15T07:19:00Z'),
  ('hosted_board.webhook_drain_max','50','BH-8923: due deliveries one POST /api/hosted-board-webhooks/drain sends (an integer >= 1); the rest stay pending for the next minute. Reader: drainDue in src/lib/hosted-board-webhooks.js','seed','2026-12-15T07:19:00Z'),
  ('hosted_board.webhook_claim_s','120','BH-8923: seconds a drain holds its claim on a delivery before another drain may send it again (an integer >= 1). Reader: drainDue in src/lib/hosted-board-webhooks.js','seed','2026-12-15T07:19:00Z'),
  ('hosted_board.webhook_send_parallel','6','BH-8923: webhook sends one drain has open at once (an integer >= 1); the next wave starts when the wave before it ended. Keep it at or under the Workers limit on simultaneous outbound connections. Reader: drainDue in src/lib/hosted-board-webhooks.js','seed','2026-12-15T07:19:00Z'),
  ('hosted_board.webhooks_per_project_max','20','BH-8923: live webhook subscriptions one hosted-board project may hold (an integer >= 1); one more is a 409. Reader: src/routes/hosted-board-webhooks.js','seed','2026-12-15T07:19:00Z'),
  ('hosted_board.webhook_url_max_chars','2000','BH-8923: characters of a hosted-board webhook URL (an integer >= 1); a longer one is a 400. Reader: src/routes/hosted-board-webhooks.js','seed','2026-12-15T07:19:00Z'),
  ('hosted_board.deliveries_list_max','100','BH-8923: rows one GET .../deliveries answers at most (an integer >= 1). Reader: src/routes/hosted-board-webhooks.js','seed','2026-12-15T07:19:00Z'),
  ('hosted_board.pr_link_keys_max','10','BH-8923: ticket keys one pull_request delivery may link (an integer >= 1); keys past it are ignored. Reader: prLinksOf in src/lib/hosted-board-pr-link.js','seed','2026-12-15T07:19:00Z'),
  ('retention.hosted_board_deliveries.days','30','BH-8923: days a hosted_board_deliveries row is kept before the retention lane deletes it (0 = off). Reader: retention.d/bh-8923-hosted-board-deliveries.js','seed','2026-12-15T07:19:00Z');
