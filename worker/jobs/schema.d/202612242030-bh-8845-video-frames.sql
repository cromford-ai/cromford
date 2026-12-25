-- ── BH-8845: the fleet store of a video's kept stills ────────────────────────
-- One row per (media key, time): the JPEG that ffmpeg cut from the video on the
-- box that downloaded it, base64. video_contexts (BH-8844) holds the paid
-- transcript and the still TIMES; a box that replays it makes no download, so
-- without this table it has no image. One row there may already hold 1,500,000
-- characters, so the bytes cannot live beside the transcript.
-- Writer: vf_push (bin/lib/video-frames.sh) -> PUT /api/video-frames.
-- Reader: vf_pull -> GET /api/video-frames (the PLAN stage through rbv_prepare,
-- and the triage read bin/ticket-video-context.sh --replay-only).
-- jpeg_b64 is the LAST column on purpose: the list read selects at_ms and
-- chars only, and SQLite then never loads the bytes.
-- created_at is the time of the last PUT of the row.
-- D1, not Supabase: no RLS applies.
--
-- INDEXES (EXPLAIN QUERY PLAN on 10,000 seeded rows,
-- test/video-frames.bh-8845.test.js N3):
--   list, single read and the upsert's conflict target:
--     SEARCH video_frames USING INDEX idx_video_frames_key_at (media_key=? [AND at_ms=?])
--   retention: SEARCH video_frames USING COVERING INDEX idx_video_frames_created (created_at<?)
--
-- RETENTION (src/routes/retention.d/bh-8845-video-frames.js, rule
-- video_frames.age): a row older than retention.video_frames.days is deleted.
-- An image is large and can be made again from the video; the transcript stays.
-- Expected volume: about 50 videos a month x at most 12 frames, so about 3,600
-- rows at 180 days.
CREATE TABLE IF NOT EXISTS video_frames (
  id INTEGER PRIMARY KEY,
  media_key TEXT NOT NULL,
  at_ms INTEGER NOT NULL,
  chars INTEGER NOT NULL,
  project TEXT,
  ticket TEXT,
  created_at TEXT NOT NULL,
  jpeg_b64 TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_video_frames_key_at ON video_frames (media_key, at_ms);
CREATE INDEX IF NOT EXISTS idx_video_frames_created ON video_frames (created_at);

-- The knobs. Readers: vc_knob in bin/lib/video-context.sh for the first five
-- (env VIDEO_<NAME>, then video.<name>.<project>, then video.<name>, then the
-- code fallback); worker/jobs/src/routes/video-frames.js for the next two; the
-- retention rule for the last. Each code fallback equals the seed below.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('video.frames_per_video', '12', 'BH-8845: at most this many stills are kept per video, spread evenly in time; the times of the others are recorded in framesOmitted (0 = keep none).', 'seed', '2026-12-24T00:00:00Z'),
  ('video.frames_per_ticket', '20', 'BH-8845: at most this many images are listed in one prompt for all videos of a ticket; the others are named by time (0 = none).', 'seed', '2026-12-24T00:00:00Z'),
  ('video.frames_ticket_max_bytes', '6000000', 'BH-8845: the total size in bytes of the images listed in one prompt; the others are named by time.', 'seed', '2026-12-24T00:00:00Z'),
  ('video.frame_max_width', '1280', 'BH-8845: a wider video frame is scaled down to this many pixels before it is saved.', 'seed', '2026-12-24T00:00:00Z'),
  ('video.frame_dedupe_max_diff', '16', 'BH-8845: a scene cut is near-identical to a kept one when the largest channel difference (0..255) of their 32x32 thumbnails is at most this.', 'seed', '2026-12-24T00:00:00Z'),
  ('video.frame_store_max_chars', '1000000', 'BH-8845: PUT /api/video-frames answers 413 for a base64 JPEG longer than this many characters (under the 2,000,000-byte D1 row).', 'seed', '2026-12-24T00:00:00Z'),
  ('video.frame_list_max', '200', 'BH-8845: the most rows one list read of GET /api/video-frames answers.', 'seed', '2026-12-24T00:00:00Z'),
  ('retention.video_frames.days', '180', 'BH-8845: days a stored video still is kept after its last write (0 = off).', 'seed', '2026-12-24T00:00:00Z');
