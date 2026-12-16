-- ── BH-8844: the fleet store of a paid video transcript ───────────────────────
-- One row per media key (loom:<id> | youtube:<id> | upload:<id> | ghasset:<uuid>).
-- The once-ledger row (ledgers, kind video_media) says a video was read; this
-- row holds what the read paid for, because the ledger detail is cut at 4,000
-- characters (routes/ledger.js). Any box that finds ok/empty in the ledger
-- reads this row and makes no download and no Deepgram call.
-- Writer: vl_store_put (bin/lib/video-ledger.sh) -> PUT /api/video-contexts.
-- Reader: vl_store_get -> GET /api/video-contexts (the PLAN stage through
-- rbv_prepare, and the triage replay bin/ticket-video-context.sh --replay-only).
-- context is the JSON record: lines, title, durationSec, transcribedSec,
-- capped, transcriber, and once complete the points and the still times.
-- complete = 1 once the points and stills are in; a partial PUT never
-- replaces a complete row (routes/video-contexts.js).
-- D1, not Supabase: no RLS applies.
CREATE TABLE IF NOT EXISTS video_contexts (
  media_key TEXT PRIMARY KEY,
  context TEXT NOT NULL,
  complete INTEGER NOT NULL DEFAULT 0,
  chars INTEGER NOT NULL,
  project TEXT,
  ticket TEXT,
  box TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
-- no-index: video_contexts every read and write is by the primary key media_key (sqlite_autoindex_video_contexts_1; test/video-contexts.bh-8844.test.js W5)
-- no-retention: video_contexts one row per linked video (tens a month); a row is a paid transcript, and removing it loses the replay on every other box

-- The knobs of the ledger, the cap, the cost row and the block. Readers:
-- vc_knob in bin/lib/video-context.sh (env VIDEO_<NAME>, then the row
-- video.<name>.<project>, then video.<name>, then the code fallback, which
-- equals the seed below), and video.context_max_chars in
-- worker/jobs/src/routes/video-contexts.js (code fallback 1500000).
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('video.context_max_chars', '1500000', 'BH-8844: PUT /api/video-contexts answers 413 for a context JSON longer than this many characters (under the 2,000,000-byte D1 row).', 'seed', '2026-12-15T00:00:00Z'),
  ('video.max_attempts', '3', 'BH-8844: a video whose read failed this many times is terminal failed in the ledger and is not tried again.', 'seed', '2026-12-15T00:00:00Z'),
  ('video.claim_stale_s', '7200', 'BH-8844: a working claim on a video older than this many seconds is taken over by the next box.', 'seed', '2026-12-15T00:00:00Z'),
  ('video.deepgram_cap_s', '3600', 'BH-8844: Deepgram transcribes the steps that start before this many seconds; later steps go to the local transcriber (0 = no cap).', 'seed', '2026-12-15T00:00:00Z'),
  ('video.deepgram_usd_per_min', '0.0063', 'BH-8844: the Deepgram nova-3 price per billed minute, for the video-transcript cost row.', 'seed', '2026-12-15T00:00:00Z'),
  ('video.block_budget_pct', '25', 'BH-8844: the ## Video context block may use this percent of the lane target_tokens (4 characters per token); a longer transcript is cut with a marker.', 'seed', '2026-12-15T00:00:00Z');
