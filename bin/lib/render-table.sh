#!/bin/bash
# bin/lib/render-table.sh — the one render table (BH-11110, BH-11027 item 3).
# Sourced, never executed; no side effects at source time.
#
# render_table_rows <root> — print every render of <root>, one per line:
#   <render path> TAB <fragment dir>/ TAB <render command>
# The rows are every catalog/splits.d/*.tsv row, read by the root's own
# `bin/render-split.sh --rows` (the registry is the source of truth; a new
# split is covered with no edit here), then the three renders with their own
# renderer:
#   rules/CLAUDE.md                    rules/topics/        bin/render-rules.sh --write
#   .github/workflows/harness-ci.yml   config/harness-ci/   bin/render-ci-workflow.sh --write
#   docs/PR-OWNERSHIP.md               docs/PR-OWNERSHIP.d/ bin/render-doc-sections.sh --write
# A splits row's command starts with `bin/render-split.sh`; the three fixed
# rows' commands do not. rc 0, or rc 2 with no output when <root> has no
# bin/render-split.sh or its registry does not read.
# Readers: bin/render-hand-edit-lint.sh.

render_table_rows() {
  local root=${1:-.} rows
  [ -f "$root/bin/render-split.sh" ] || return 2
  rows=$(bash "$root/bin/render-split.sh" --root "$root" --rows) || return 2
  [ -z "$rows" ] || awk -F'\t' 'NF >= 2 { printf "%s\t%s\tbin/render-split.sh --write %s\n", $1, $2, $1 }' <<<"$rows"
  printf '%s\t%s\t%s\n' \
    rules/CLAUDE.md rules/topics/ "bin/render-rules.sh --write" \
    .github/workflows/harness-ci.yml config/harness-ci/ "bin/render-ci-workflow.sh --write" \
    docs/PR-OWNERSHIP.md docs/PR-OWNERSHIP.d/ "bin/render-doc-sections.sh --write"
}
