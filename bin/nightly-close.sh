#!/bin/bash
# bin/nightly-close.sh <verdict-dir> — BH-11924: a green night closes the
# nightly ticket of each suite that passed. The other half of
# bin/nightly-ticket.sh, which opens them and, on the next red night, opens the
# same ticket again.
#
# .github/workflows/harness-nightly.yml runs it on main after the verdict step,
# on a red night too: suite A may be green while suite B is red.
#
# A SUITE IS PROVEN GREEN when a shard that left its verdict (shard-<i>.txt) has
# a `--- <suite> rc=0` line for it, no shard has a non-zero line for it, and no
# shard has a `SUITE-SKIP <suite>` line (bin/test-trace-safety.sh --gate).
# Absent, unfinished, skipped or red closes nothing.
#
# A TICKET IS OURS when it is an open issue with the exact title `Nightly:
# <suite> red on main` and the marker `<!-- harness-nightly-red:<suite> -->` in
# its body. A person's issue that quotes the marker, or a split child that
# copied it, has another title. The run-level ticket names no suite and stays.
#
# For each: one comment (sha, run URL, `<!-- harness-nightly-green:<suite> -->`,
# the mark bin/nightly-ticket.sh reads before it reopens), then the close as the
# App, then the state in GitHub's answer. Only a `closed` answer is reported as
# closed. A refusal is one stderr line and exit 1; the ticket stays open and the
# next green night tries again.
#
# Environment: NT_REPO, NT_SHA, NT_RUN_URL, NT_APP_TOKEN (writes), GH_TOKEN
# (reads), NT_GH (the gh binary, the test seam), NT_SEARCH_PACE_S (seconds
# between two tickets, code default 2, as in bin/nightly-ticket.sh),
# NIGHTLY_AUTO_CLOSE (the repo variable that bin/ci-plan-settings.sh projects
# from lane.ci-plan-settings.nightly_auto_close; unset is 1; 0 = no call).
# rc 0 done or nothing to do, 1 a read or write was refused, 2 usage.
# Tests: tests/nightly-close.bh-11924-test.sh.
set -uo pipefail
VDIR="${1:-}"
[ -n "$VDIR" ] && [ -n "${NT_REPO:-}" ] || { echo "nightly-close: usage: NT_REPO=<owner/name> $0 <verdict-dir>" >&2; exit 2; }
[ "${NIGHTLY_AUTO_CLOSE:-1}" != 0 ] || { echo "nightly-close: off (NIGHTLY_AUTO_CLOSE=0)"; exit 0; }
GH="${NT_GH:-gh}"; SHA="${NT_SHA:-main}"
PACE="${NT_SEARCH_PACE_S:-2}"; case "$PACE" in ''|*[!0-9]*) PACE=2 ;; esac
WORK=$(mktemp -d "${TMPDIR:-/tmp}/nightly-close.XXXXXX") || { echo "nightly-close: no temp dir" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT

# ── the suites proven green ─────────────────────────────────────────────────
: > "$WORK/lines"; : > "$WORK/skips"
for f in "$VDIR"/shard-*.log; do
  [ -e "$f" ] || continue
  i="${f##*/shard-}"; fin=0; [ -r "$VDIR/shard-${i%.log}.txt" ] && fin=1
  sed -n 's/^--- \(tests\/[A-Za-z0-9._/-]*\) rc=\([0-9][0-9]*\)\( .*\)\{0,1\}$/\1 \2/p' "$f" | sed "s/\$/ $fin/" >> "$WORK/lines"
  sed -n 's/^SUITE-SKIP \(tests\/[A-Za-z0-9._/-]*\)$/\1/p' "$f" >> "$WORK/skips"
done
awk 'FILENAME == ARGV[1] { no[$1] = 1; next } $2 != 0 { no[$1] = 1 } $2 == 0 && $3 == 1 { g[$1] = 1 }
     END { for (s in g) if (!(s in no)) print s }' "$WORK/skips" "$WORK/lines" | LC_ALL=C sort > "$WORK/green"
[ -s "$WORK/green" ] || { echo "nightly-close: no suite is proven green tonight; nothing to close"; exit 0; }
[ -n "${NT_APP_TOKEN:-}" ] || { echo "nightly-close: no App token; no ticket was changed" >&2; exit 1; }

# ── the tracker seam, as bin/nightly-ticket.sh sets it up ───────────────────
export HARNESS="${HARNESS:-$WORK/harness}"
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# shellcheck source=bin/lib/tracker/github-issues.sh
. "$LIB/tracker/github-issues.sh" 2>/dev/null
command -v trk_gh_close_completed >/dev/null 2>&1 && command -v gh_rest >/dev/null 2>&1 \
  || { echo "nightly-close: the tracker seam did not load; no ticket was changed" >&2; exit 1; }
if [ "$GH" != gh ]; then gh() { "$GH" "$@"; }; fi
TRK_SLUG="$NT_REPO"

# ── the open tickets, every page ────────────────────────────────────────────
: > "$WORK/mine"; page=1
while :; do
  trk_gh_open_issue_page "$page" > "$WORK/page" 2>/dev/null \
    && n=$(jq -e 'if type == "array" then length else error("not a list") end' "$WORK/page" 2>/dev/null) \
    && jq -r --rawfile g "$WORK/green" '($g | split("\n") | map(select(. != ""))) as $s
         | .[] | select(.pull_request == null) | . as $i
         | $s[] as $x | select($i.title == "Nightly: \($x) red on main" and (($i.body // "") | contains("<!-- harness-nightly-red:\($x) -->")))
         | "\($i.number) \($x)"' "$WORK/page" >> "$WORK/mine" 2>/dev/null \
    || { echo "nightly-close: page $page of the open issues of $NT_REPO did not read cleanly; no ticket was changed" >&2; exit 1; }
  [ "$n" -ge 100 ] || break
  page=$((page + 1))
done

RC=0; first=1
while read -r num suite; do
  [ -n "$num" ] || continue
  [ "$first" = 1 ] || [ "$PACE" = 0 ] || sleep "$PACE"; first=0
  {
    printf 'Green on `%s`: `%s` passed in the nightly run.\n\nRun: %s\n\n' "$SHA" "$suite" "${NT_RUN_URL:-(no run url)}"
    printf 'This ticket closes now. If a later night is red for this suite, this same ticket opens again.\n<!-- harness-nightly-green:%s -->\n' "$suite"
  } > "$WORK/comment.md"
  if ! GH_TOKEN="$NT_APP_TOKEN" trk_gh_comment "$num" "$WORK/comment.md" >/dev/null 2>&1; then
    echo "nightly-close: the comment on #$num ($suite) was refused; it stays open" >&2; RC=1; continue
  fi
  if GH_TOKEN="$NT_APP_TOKEN" trk_gh_close_completed "$num" > "$WORK/answer" 2>/dev/null \
     && [ "$(jq -r '.state // empty' "$WORK/answer" 2>/dev/null)" = closed ]; then
    echo "nightly-close: closed #$num ($suite)"
  else
    echo "nightly-close: GitHub refused to close #$num ($suite); it stays open" >&2; RC=1
  fi
done < "$WORK/mine"
[ -s "$WORK/mine" ] || echo "nightly-close: no open ticket for the $(grep -c . "$WORK/green") green suite(s)"
exit "$RC"
