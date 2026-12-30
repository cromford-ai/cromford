// core.d/bh-8922-hosted-board-intake.js — BH-8922: the columns the tracker
// intake adds to the three hosted board tables, and the indexes on them. The
// tables exist in the live D1, so these are ensureColumns statements, not
// schema.d text (the new table is in schema.d/*-bh-8922-hosted-board-intake.sql).
//   hosted_board_comments  source, external_id: the tracker and its comment id;
//                          NULL on a comment written on the board
//   hosted_board_tickets   external_status: the tracker's own status name;
//                          external_read_at: when the tracker was last read
//   hosted_board_boards    mirror_*: the tracker, the tick lease (id, until), the
//                          list watermark, and the last tick's result. NULL
//                          mirror_source = never mirrored. A one-to-one side
//                          table for these is not allowed (BH-9925)
//
// ux_hosted_board_comments_external is the exactly-once key of a mirrored
// comment. idx_hosted_board_tickets_external_read serves STALE_TICKETS_SQL
// (lib/hosted-board-intake.js). It leaves out finished tickets: they are never
// re-read by age, and they would stay at the front of the index for ever. The
// plans are in the header of the schema.d fragment;
// test/hosted-board-intake-schema.bh-8922.test.js E3 asserts them.
export const ADDED_COLUMNS = {
  hosted_board_comments: [["source", "TEXT"], ["external_id", "TEXT"]],
  hosted_board_tickets: [["external_status", "TEXT"], ["external_read_at", "TEXT"]],
  hosted_board_boards: [
    ["mirror_source", "TEXT"], ["mirror_lease_id", "TEXT"], ["mirror_lease_until", "TEXT"], ["mirror_watermark", "TEXT"],
    ["mirror_ok_at", "TEXT"], ["mirror_error", "TEXT"], ["mirror_fail_count", "INTEGER NOT NULL DEFAULT 0"],
  ],
};
export const ADDED_INDEXES = {
  hosted_board_comments: ["CREATE UNIQUE INDEX IF NOT EXISTS ux_hosted_board_comments_external ON hosted_board_comments(project, source, external_id) WHERE external_id IS NOT NULL"],
  hosted_board_tickets: ["CREATE INDEX IF NOT EXISTS idx_hosted_board_tickets_external_read ON hosted_board_tickets(project, external_read_at) WHERE external_id IS NOT NULL AND status NOT IN ('done','closed')"],
};
