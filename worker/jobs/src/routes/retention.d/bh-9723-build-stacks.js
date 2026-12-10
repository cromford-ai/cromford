export default [
  // BH-9723: a retargeted or replanned build_stacks row past
  // build_stacks.retention_days is deleted. A stacked or held row never goes:
  // the id read and the delete both require one of the two done statuses.
  // The rows are operational; they hold no money or history value past the
  // window, so there is no rollup. The id read uses idx_build_stacks_done; the
  // delete uses the PRIMARY KEY.
  {
    rule: "build_stacks.done", table: "build_stacks", key: "build_stacks.retention_days", def: 30,
    ids: `SELECT id FROM build_stacks WHERE status IN ('retargeted','replanned') AND updated_at < ?1 ORDER BY updated_at LIMIT ?2`,
    del: `DELETE FROM build_stacks WHERE id IN (SELECT value FROM json_each(?1)) AND status IN ('retargeted','replanned')`,
  },
];
