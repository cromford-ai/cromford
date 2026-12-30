// core.d/bh-11928-verdict-block-class.js — BH-11928: verdicts.block_class, the
// classes of a BLOCK as a comma list ("tenant-leak,auth-bypass"), so a reader
// does not parse them out of the report again. Nullable, never backfilled: NULL
// is a row that is not a BLOCK, or a BLOCK whose writer sent no class.
// Writer: POST /api/verdicts (src/routes/verdicts.js blockClassOf). Reader: GET
// /api/verdicts, on the row. No query filters on it, so it has no index.
export const ADDED_COLUMNS = {
  verdicts: [["block_class", "TEXT"]],
};
