-- ── BH-11926: the knobs of the merge record ──────────────────────────────────
-- Readers: mr_mode and mr_knob in bin/lib/merge-record.sh. The record itself is
-- a `ledgers` row (kind merge_record), so no table is created here and no index
-- or RLS applies. mode: off | shadow | enforce. bin/merge-record.sh arm writes
-- enforce, after shadow_days days and with no open difference.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('merge_record.mode.example-org.cromford', 'shadow', 'BH-11926: off, shadow (record the decision, change no merge) or enforce (a no-merge record holds the enqueue). No row for a repo: merge_record.mode, else off.', 'seed', '2026-12-29T15:00:00Z'),
  ('merge_record.proof_tries_max', '3', 'BH-11926: test-proof runs for one head, 1..9. The next run starts only after one that could not finish. Fallback 3.', 'seed', '2026-12-29T15:00:00Z'),
  ('merge_record.settle_batch', '20', 'BH-11926: pending records the conductor looks at per project and tick, 1..200. Fallback 20.', 'seed', '2026-12-29T15:00:00Z'),
  ('merge_record.settle_every_s', '1800', 'BH-11926: seconds before a pending record with no news is built again, 60..86400. Each build costs 4 GitHub reads. Fallback 1800.', 'seed', '2026-12-29T15:00:00Z'),
  ('merge_record.settle_max_h', '24', 'BH-11926: hours after which a pending record gets its final status, 1..720. Fallback 24.', 'seed', '2026-12-29T15:00:00Z'),
  ('merge_record.shadow_days', '7', 'BH-11926: days of shadow records that arm needs, 1..90. Fallback 7.', 'seed', '2026-12-29T15:00:00Z'),
  ('merge_record.proof_file_timeout_s', '600', 'BH-11926: seconds for one test file on one side of a test-proof run, 10..3600. Fallback 600.', 'seed', '2026-12-29T15:00:00Z'),
  ('merge_record.proof_timeout_s', '3600', 'BH-11926: seconds for one test-proof check, 60..3600 (checks.timeout_max_s). Fallback 3600.', 'seed', '2026-12-29T15:00:00Z');
