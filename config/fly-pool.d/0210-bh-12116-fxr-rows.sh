# BH-12116: pool_fxr_close_if_pr_closed ends a fix-round row of a merged or
# closed PR before the spawn. Missing, FXR- rows spawn with no PR read.
# shellcheck source=bin/lib/pool-fxr-rows.sh
. "$HARNESS/bin/lib/pool-fxr-rows.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-fxr-rows.sh" 2>/dev/null || true
