#!/bin/bash
# tests/hot-files-console.bh-9925-test.sh — the console HOT FILES section on
# /p/<project> (BH-9925 slice C0).
#
# The screen's behaviour is proved by node --test in
# console-ui/tests/hot-files-panel.bh-9925.test.js (the console-ui CI job).
# This suite is the part the impact lane and the orphan ratchet can see: it
# names the two new sources by path, drives the pure half for real, and runs
# the node suite (the conflict-hotspots-console.bh-5267 pattern).
#   1. lib/hot-files-panel.js, DRIVEN: the share text and its sort value; a
#      file links to its GitHub history only with a repo AND a sha, a function
#      never links; the run note is true in each state.
#   2. the node suite, run for real when the console-ui dependencies exist.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/hot-files-console.bh-9925-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

LIB="$DIR/console-ui/src/lib/hot-files-panel.js"
SCREEN="$DIR/console-ui/src/screens/HotFilesPanel.js"
for f in "$LIB" "$SCREEN"; do
  [ -f "$f" ] && ok || bad "missing $f"
done
grep -q "import HotFilesPanel from './HotFilesPanel.js';" "$DIR/console-ui/src/screens/Project.js" && ok \
  || bad "console-ui/src/screens/Project.js does not import HotFilesPanel"

command -v node >/dev/null 2>&1 || { echo "hot-files-console: SKIPPED — node is not installed on this box"; exit 0; }

OUT=$(node --input-type=module -e "
import { hotFileCells, hotFilesNote, shareText, shareValue } from '$LIB';
const eq = (name, got, want) =>
  console.log((JSON.stringify(got) === JSON.stringify(want) ? 'ok ' : 'no ') + name + ' got=' + JSON.stringify(got));
const SHA = 'abcdef0123456789abcdef0123456789abcdef01';
const NOW = Date.parse('2026-11-30T12:00:00Z');
const run = (o) => ({ repo: 'example-org/project-3', status: 'ok', detail: null, window_days: 14, share_pct: 20,
  pr_merges: 103, ref_sha: SHA, run_at: '2026-11-30T09:00:00Z', last_ok_at: '2026-11-30T09:00:00Z', ...o });
eq('share',         shareText(32, 103), '32 of 103 (31%)');
eq('share-floor',   shareText(21, 103), '21 of 103 (20%)');
eq('share-none',    shareText(3, 0), '—');
eq('share-order',   shareValue({ changed_prs: 21, pr_merges: 103 }) > shareValue({ changed_prs: 20, pr_merges: 200 }), true);
eq('file-href',     hotFileCells({ kind: 'file', name: 'prisma/schema.prisma' }, 'project-3', run()).href,
  'https://github.com/example-org/project-3/commits/' + SHA + '/prisma/schema.prisma');
eq('fn-no-href',    hotFileCells({ kind: 'function', name: 'mk_erase_company' }, 'project-3', run()).href, null);
eq('file-no-repo',  hotFileCells({ kind: 'file', name: 'a.ts' }, 'p', run({ repo: null })).href, null);
eq('note-never',    hotFilesNote(null, NOW), 'never measured');
eq('note-ok',       hotFilesNote(run(), NOW), 'last measured 3h ago, 103 merged PRs in 14 days, hot above 20%');
eq('note-kept',     hotFilesNote(run({ status: 'shallow', run_at: '2026-11-30T11:00:00Z' }), NOW),
  'latest run failed: shallow — showing the list from 3h ago');
eq('note-none',     hotFilesNote(run({ status: 'no-checkout', last_ok_at: null }), NOW),
  'latest run failed: no-checkout — no successful run yet');
" 2>&1)
while IFS= read -r line; do
  case "$line" in
    ok\ *) ok ;;
    no\ *) bad "lib: ${line#no }" ;;
    *) [ -n "$line" ] && bad "lib: unexpected output: $line" ;;
  esac
done <<< "$OUT"

if [ ! -d "$DIR/console-ui/node_modules/preact" ]; then
  echo "hot-files-console: node suite SKIPPED — console-ui dependencies are not installed (the console-ui CI job runs it)"
else
  if NOUT=$(cd "$DIR/console-ui" && node --test tests/hot-files-panel.bh-9925.test.js 2>&1); then ok
  else bad "console-ui/tests/hot-files-panel.bh-9925.test.js failed:"; printf '%s\n' "$NOUT" | grep -E '^not ok|Error' | head -20
  fi
fi

echo "hot-files-console: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
