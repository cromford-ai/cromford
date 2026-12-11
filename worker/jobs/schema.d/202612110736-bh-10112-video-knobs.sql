-- ── BH-10112: the knobs of a ticket's video context ────────────────────────
-- Reader: bin/lib/video-context.sh vc_knob (env VIDEO_<NAME>, then the row
-- video.<name>.<project>, then video.<name>, then the code fallback, which
-- equals the seed below; tests/video-fallback.bh-10112-test.sh F8 pins that).
-- docs/VIDEO-CONTEXT.md lists each knob. No knob is a ceiling: a long video is
-- read in steps of video.step_s and video.points_step_chars, never cut, and
-- video.cost_alert_usd only alerts. The per-project row
-- video.needs_confirmation_blocks.<project> has no seed: no row reads 0.
-- No table is created here, so no index or RLS applies.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('video.scene_threshold', '0.30', 'BH-10112: ffmpeg scene-change score (0..1) above which a frame is a new screen and gets a still.', 'seed', '2026-11-25T00:00:00Z'),
  ('video.min_gap_s', '2', 'BH-10112: a scene cut closer than this many seconds to the last kept still gets no still of its own.', 'seed', '2026-11-25T00:00:00Z'),
  ('video.time_floor_s', '30', 'BH-10112: the longest gap in seconds with no still; a static screen gets one still per gap.', 'seed', '2026-11-25T00:00:00Z'),
  ('video.step_s', '600', 'BH-10112: audio is transcribed in steps of this many seconds; every step is read, nothing is dropped.', 'seed', '2026-11-25T00:00:00Z'),
  ('video.points_step_chars', '40000', 'BH-10112: a transcript longer than this goes to the point-list call in steps of this many characters; the step lists merge.', 'seed', '2026-11-25T00:00:00Z'),
  ('video.download_timeout_s', '900', 'BH-10112: the timeout of one video download (yt-dlp or curl), in seconds.', 'seed', '2026-11-25T00:00:00Z'),
  ('video.transcript_timeout_s', '900', 'BH-10112: the timeout of one transcript step (Deepgram or bin/transcribe.sh), in seconds.', 'seed', '2026-11-25T00:00:00Z'),
  ('video.points_timeout_s', '600', 'BH-10112: the timeout of one point-list model call, in seconds.', 'seed', '2026-11-25T00:00:00Z'),
  ('video.context_window_s', '15', 'BH-10112: the execute note shows the transcript lines within this many seconds of a point.', 'seed', '2026-11-25T00:00:00Z'),
  ('video.cache_retention_days', '30', 'BH-10112: a state/video-cache dir older than this many days is removed at the next run.', 'seed', '2026-11-25T00:00:00Z'),
  ('video.board_timeout_s', '30', 'BH-10112: the timeout of one board read (the ticket answer or one still), in seconds.', 'seed', '2026-11-25T00:00:00Z'),
  ('video.cost_alert_usd', '5', 'BH-10112: a point-list cost over this many USD for one video writes a warn alert; the work never stops.', 'seed', '2026-11-25T00:00:00Z');

-- The model of the point-list call: role video.points, rank 0 copied from the
-- hub plan role's claude rank 0 (no new model literal; like
-- 202611111514-bh-9068-plan-routes.sql). Tombstone-guarded: a role with a
-- model_route_changes row is the operator's.
-- Serving indexes: idx_model_routes_key (coalesce(project,''), role, position)
-- and idx_model_route_changes_role (role, project, at).
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'video.points', 0, m.model, m.runner, 'seed', '2026-11-25T00:00:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'plan' AND m.position = 0 AND m.runner = 'claude'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'video.points' AND x.position = 0)
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'video.points');

-- stage.video-points: the BH-2536 R1 row of the agent-call stage video-points
-- (bin/lib/video-context.sh _vc_points), so the Models page can switch it. Same
-- source and guards as video.points above (like stage.flow-diagnose in
-- 202611281530-bh-9958-flow-agent-seeds.sql).
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'stage.video-points', 0, m.model, m.runner, 'seed', '2026-11-25T00:00:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'plan' AND m.position = 0 AND m.runner = 'claude'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'stage.video-points' AND x.position = 0)
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'stage.video-points');
