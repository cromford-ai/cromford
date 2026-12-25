export default [
  // BH-8845: a stored still is large and can be made again from the video. The
  // paid transcript and the still times stay in video_contexts. Not money or
  // history. Served by idx_video_frames_created.
  {
    rule: "video_frames.age", table: "video_frames", key: "retention.video_frames.days", def: 180,
    ids: "SELECT id FROM video_frames WHERE created_at < ?1 ORDER BY created_at LIMIT ?2",
    del: "DELETE FROM video_frames WHERE id IN (SELECT value FROM json_each(?1))",
  },
];
