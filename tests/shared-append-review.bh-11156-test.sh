#!/bin/bash
# tests/shared-append-review.bh-11156-test.sh — BH-11156 (item 4 of BH-10004):
# the lead review notes a diff that appends lines at the end of a known shared
# page whose folder exists on the base. The check is its own libs.d fragment
# (bin/lib/lead-review/libs.d/<yyyymmddhhmm>-bh-11156-shared-append.sh); it
# wraps hc_section, so its block ends the review prompt's `## Conflict
# hotspots` section, and bin/lead-review.sh is not edited (the operator #7410437408).
#
#   R1  a PR appends 2 lines at the end of docs/API.md, docs/api/ is on the
#       base: one `[NOTE] shared-append: docs/API.md` line naming docs/api/.
#   R2  the same for docs/DATABASE.md -> docs/database/ (3 lines).
#   R3  the folder is not on the base: nothing.
#   R4  the folder is added by the same PR only: nothing.
#   R5  lines inserted in the middle of the page: nothing.
#   R6  the last line changed (-1 +1): nothing.
#   R7  only a new file docs/api/x.md: nothing.
#   R8  knob LEAD_REVIEW_SHARED_PAGES=off: nothing; a custom pair list is read;
#       a git error (bad ref): nothing, rc 0, one log line.
#   R9  lrsa_block with an empty sha, base or WT: no block, one log line.
#   R10 the wrap: a stub base hc_section prints BASE and sets HC_STATE=yes;
#       hc_section, called from a review_one with locals sha/base, prints BASE
#       then the block; HC_STATE stays yes; a base rc 3 stays 3; sourcing the
#       fragment twice does not wrap twice; with no hc_section, nothing is
#       wrapped and one log line says so.
#   R11 bin/lead-review.sh still calls `hc_section "$project" > "$WT.hotspots"`
#       inside review_one, review_one still declares the locals sha and base
#       the block reads, WT is a global, and the fragment loads after 0190.
#       No compare to origin/main: in a merge-queue batch HEAD holds newer
#       main commits than a lagging local origin/main ref, so a sibling PR
#       that edits the host would turn this suite red with no fault here.
#   R12 the REAL bin/lead-review.sh tick over a scratch harness (the
#       bh-5271 harness shape): a PR that appends to docs/API.md gets the
#       block in the prompt's ## Conflict hotspots section, after the
#       hotspot rows; a PR that appends to a.txt gets no block.
#   K1  the knob JSON default equals the code fallback LRSA_PAIRS_DEFAULT.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/shared-append-review.bh-11156-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
export LEAD_REVIEW_MAX_PER_PR_DAY=50
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
FRAG=bin/lib/lead-review/libs.d/202612050938-bh-11156-shared-append.sh
KNOB=catalog/lanes.d/lead-review.knobs.d/LEAD_REVIEW_SHARED_PAGES.json
for f in "$FRAG" "$KNOB" bin/lead-review.sh; do
  [ -n "$f" ] && [ -f "$SRC/$f" ] || { echo "FAIL: $f does not exist"; echo "PASS=$PASS FAIL=$((FAIL+1))"; exit 1; }
done
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset LEAD_REVIEW_SHARED_PAGES PLAN_CONTEXT_HOTSPOT_TOP AGENT_CALL_FP AGENT_CALL_GUARD_STAGE LEAD_REVIEW_MAX_PER_TICK

# The fragment's host context: H and log (the host defines both before libs.d).
H="$T/hh"; mkdir -p "$H" "$T/log"
LOGF="$T/log/lr.log"
log() { echo "$*" >> "$LOGF"; }

# mk <name> — a repo whose base (refs/remotes/origin/main) has docs/API.md (3
# lines), docs/api/a.md, docs/DATABASE.md (2 lines), docs/database/t.md and
# a.txt. Prints the repo dir. The PR is built on top in the work tree.
mk() {
  local d="$T/r/$1"
  git init -q -b main "$d"
  mkdir -p "$d/docs/api" "$d/docs/database"
  printf 'one\ntwo\nthree\n' > "$d/docs/API.md"; echo a > "$d/docs/api/a.md"
  printf 'd1\nd2\n' > "$d/docs/DATABASE.md"; echo t > "$d/docs/database/t.md"
  echo x > "$d/a.txt"
  git -C "$d" add -A; git -C "$d" commit -qm base
  git -C "$d" update-ref refs/remotes/origin/main HEAD
  printf '%s\n' "$d"
}
pr() { git -C "$1" add -A; git -C "$1" commit -qm pr; git -C "$1" rev-parse HEAD; }
scan() { : > "$LOGF"; OUT=$(lrsa_scan "$1" origin/main "$2"); RC=$?; }

# shellcheck source=/dev/null
. "$SRC/$FRAG"
for fn in lrsa_pairs lrsa_scan lrsa_block; do
  declare -F "$fn" >/dev/null && ok || bad "the fragment defines no $fn"
done

# ── R1: append at the end of docs/API.md, docs/api/ on base ──
R=$(mk r1); printf 'four\nfive\n' >> "$R/docs/API.md"; S=$(pr "$R")
scan "$R" "$S"
[ "$RC" = 0 ] && ok || bad "R1 rc=$RC"
[ "$(grep -c . <<<"$OUT")" = 1 ] && ok || bad "R1 lines: $OUT"
grep -qxF -- '- [NOTE] shared-append: docs/API.md gets 2 line(s) at its end and its folder docs/api/ exists on origin/main. Put the entry in a new file in docs/api/ (rule "Shared pages and lists", BH-10004).' <<<"$OUT" \
  && ok || bad "R1 line: $OUT"

# ── R2: docs/DATABASE.md, 3 lines ──
R=$(mk r2); printf 'd3\nd4\nd5\n' >> "$R/docs/DATABASE.md"; S=$(pr "$R")
scan "$R" "$S"
grep -qF -- '- [NOTE] shared-append: docs/DATABASE.md gets 3 line(s) at its end and its folder docs/database/ exists on origin/main.' <<<"$OUT" \
  && ok || bad "R2 line: $OUT"
grep -q 'docs/API.md' <<<"$OUT" && bad "R2 an unchanged page is named: $OUT" || ok

# ── R3: the folder is not on the base ──
R=$(mk r3); git -C "$R" rm -rq docs/api; git -C "$R" commit -qm "no folder"
git -C "$R" update-ref refs/remotes/origin/main HEAD
printf 'four\n' >> "$R/docs/API.md"; S=$(pr "$R")
scan "$R" "$S"
[ -z "$OUT" ] && [ "$RC" = 0 ] && ok || bad "R3 output with no folder on base: $OUT"

# ── R4: the folder is added by the same PR only ──
R=$(mk r4); git -C "$R" rm -rq docs/api; git -C "$R" commit -qm "no folder"
git -C "$R" update-ref refs/remotes/origin/main HEAD
mkdir -p "$R/docs/api"; echo n > "$R/docs/api/n.md"; printf 'four\n' >> "$R/docs/API.md"; S=$(pr "$R")
scan "$R" "$S"
[ -z "$OUT" ] && ok || bad "R4 output when the PR adds the folder: $OUT"

# ── R5: lines inserted in the middle ──
R=$(mk r5); printf 'one\nmid1\nmid2\ntwo\nthree\n' > "$R/docs/API.md"; S=$(pr "$R")
scan "$R" "$S"
[ -z "$OUT" ] && ok || bad "R5 output for a mid-file insert: $OUT"

# ── R6: the last line changed ──
R=$(mk r6); printf 'one\ntwo\nTHREE\n' > "$R/docs/API.md"; S=$(pr "$R")
scan "$R" "$S"
[ -z "$OUT" ] && ok || bad "R6 output for a changed last line: $OUT"
# a change of the last line plus an append is not an add-only end hunk either
R=$(mk r6b); printf 'one\ntwo\nTHREE\nfour\n' > "$R/docs/API.md"; S=$(pr "$R")
scan "$R" "$S"
[ -z "$OUT" ] && ok || bad "R6 output for a change + append hunk: $OUT"

# ── R7: only a new file in the folder ──
R=$(mk r7); echo x > "$R/docs/api/x.md"; S=$(pr "$R")
scan "$R" "$S"
[ -z "$OUT" ] && ok || bad "R7 output for a new folder file: $OUT"

# ── R8: knob off; a custom list; a git error ──
R=$(mk r8); printf 'four\n' >> "$R/docs/API.md"; S=$(pr "$R")
: > "$LOGF"; OUT=$(LEAD_REVIEW_SHARED_PAGES=off lrsa_scan "$R" origin/main "$S")
[ -z "$OUT" ] && ok || bad "R8 output with the knob off: $OUT"
[ -s "$LOGF" ] && bad "R8 off read as a pair: $(cat "$LOGF")" || ok
OUT=$(LEAD_REVIEW_SHARED_PAGES='a.txt=docs/api/' lrsa_scan "$R" origin/main "$S")
[ -z "$OUT" ] && ok || bad "R8 docs/API.md noted when the list does not hold it: $OUT"
printf 'y\n' >> "$R/a.txt"; S2=$(pr "$R")
OUT=$(LEAD_REVIEW_SHARED_PAGES='a.txt=docs/api/' lrsa_scan "$R" origin/main "$S2")
grep -qF -- '- [NOTE] shared-append: a.txt gets 1 line(s) at its end and its folder docs/api/ exists' <<<"$OUT" \
  && ok || bad "R8 custom pair not read: $OUT"
: > "$LOGF"; OUT=$(lrsa_scan "$R" origin/nope "$S"); RC=$?
[ -z "$OUT" ] && [ "$RC" = 0 ] && ok || bad "R8 bad ref: rc=$RC out=$OUT"
grep -q 'shared-append' "$LOGF" && ok || bad "R8 bad ref: no log line: $(cat "$LOGF")"

# ── R9: lrsa_block with a missing input ──
R=$(mk r9); printf 'four\n' >> "$R/docs/API.md"; S9=$(pr "$R")
blk() { local sha="$1" base="$2"; WT="$3"; : > "$LOGF"; OUT=$(lrsa_block); RC=$?; }
blk "$S9" main "$R"
grep -qxF 'Shared-page appends (BH-10004):' <<<"$OUT" && grep -q '^- \[NOTE\] shared-append: docs/API.md' <<<"$OUT" \
  && ok || bad "R9 the full block is missing: $OUT"
for c in "|main|$R" "$S9||$R" "$S9|main|"; do
  IFS='|' read -r a b w <<<"$c"
  blk "$a" "$b" "$w"
  [ -z "$OUT" ] && [ "$RC" = 0 ] && ok || bad "R9 ($c) printed: $OUT"
  grep -q 'shared-append' "$LOGF" && ok || bad "R9 ($c) no log line"
done
R=$(mk r9b); printf 'x2\n' >> "$R/a.txt"; S=$(pr "$R")
blk "$S" main "$R"
[ -z "$OUT" ] && ok || bad "R9 a block with no finding: $OUT"

# ── R10: the wrap ──
(
  unset -f hc_section _lrsa_hc_section_base
  : > "$LOGF"
  # shellcheck source=/dev/null
  . "$SRC/$FRAG"
  declare -F _lrsa_hc_section_base >/dev/null && echo "R10 wrapped with no hc_section"
  declare -F hc_section >/dev/null && echo "R10 hc_section defined from nothing"
  grep -q 'shared-append' "$LOGF" || echo "R10 no log line for a missing hc_section"
) > "$T/r10a" 2>&1
[ -s "$T/r10a" ] && bad "$(cat "$T/r10a")" || ok
R9DIR="$T/r/r9"
(
  unset -f hc_section _lrsa_hc_section_base
  BASE_RC=0
  hc_section() { echo "BASE $1"; HC_STATE=yes; return "$BASE_RC"; }
  # shellcheck source=/dev/null
  . "$SRC/$FRAG"
  # shellcheck source=/dev/null
  . "$SRC/$FRAG"
  review_one() { local sha="$S9" base=main rc=0; hc_section cromford > "$T/hs.out"; rc=$?; echo "rc=$rc"; }
  WT="$R9DIR"
  HC_STATE=""; review_one > "$T/r10.rc"; echo "state=$HC_STATE" >> "$T/r10.rc"
  cp "$T/hs.out" "$T/hs0.out"
  BASE_RC=3; review_one >> "$T/r10.rc"; cp "$T/hs.out" "$T/hs3.out"
)
[ "$(head -n 1 "$T/hs0.out")" = "BASE cromford" ] && ok || bad "R10 base output not first: $(cat "$T/hs0.out")"
grep -qxF 'Shared-page appends (BH-10004):' "$T/hs0.out" && ok || bad "R10 no block: $(cat "$T/hs0.out")"
[ "$(grep -c '^- \[NOTE\] shared-append: docs/API.md' "$T/hs0.out")" = 1 ] && ok || bad "R10 block not once (double wrap?): $(cat "$T/hs0.out")"
[ "$(grep -c '^BASE' "$T/hs0.out")" = 1 ] && ok || bad "R10 base ran twice: $(cat "$T/hs0.out")"
grep -qx 'state=yes' "$T/r10.rc" && ok || bad "R10 HC_STATE: $(cat "$T/r10.rc")"
[ "$(sed -n 1p "$T/r10.rc")" = rc=0 ] && ok || bad "R10 rc 0: $(cat "$T/r10.rc")"
[ "$(sed -n 3p "$T/r10.rc")" = rc=3 ] && ok || bad "R10 base rc 3 not kept: $(cat "$T/r10.rc")"
grep -qxF 'Shared-page appends (BH-10004):' "$T/hs3.out" && ok || bad "R10 no block with base rc 3"

# ── R11: the host keeps the names the block reads ──
RO=$(awk '/^review_one\(\) \{/{f=1} f{print} f && /^\}/{exit}' "$SRC/bin/lead-review.sh")
grep -qF 'hc_section "$project" > "$WT.hotspots"' <<<"$RO" && ok || bad "R11 review_one no longer calls hc_section into \$WT.hotspots"
grep -qE '^  local .* sha( |$)' <<<"$RO" && grep -qE '^  local .* base( |$)' <<<"$RO" \
  && ok || bad "R11 review_one does not declare the locals sha and base"
grep -qE '^WT=' "$SRC/bin/lead-review.sh" && ok || bad "R11 WT is not a global of bin/lead-review.sh"
grep -q '^0190-hotspot-context.sh$' <(cd "$SRC/bin/lib/lead-review/libs.d" && ls | LC_ALL=C sort | grep -n . | awk -F: -v f="${FRAG##*/}" '$2==f{exit} {print $2}') \
  && ok || bad "R11 the fragment does not load after 0190-hotspot-context.sh"

# ── K1: knob default = code fallback ──
[ "$(jq -r .default "$SRC/$KNOB")" = "$LRSA_PAIRS_DEFAULT" ] && ok || bad "K1 knob default $(jq -r .default "$SRC/$KNOB") != $LRSA_PAIRS_DEFAULT"
[ "$(jq -r .env "$SRC/$KNOB")" = LEAD_REVIEW_SHARED_PAGES ] && ok || bad "K1 env name"

# ── R12: the REAL bin/lead-review.sh tick ──
HB="$T/h"; mkdir -p "$HB/bin" "$HB/prompts" "$HB/catalog/lanes.d" "$HB/state" "$T/repos" "$T/tmp" "$T/fakebin"
cat > "$HB/bin/agent-call.sh" <<EOF
#!/bin/bash
echo x >> "$T/log/agent-count"
cp "\${6#@}" "$T/log/prompt.\$(wc -l < "$T/log/agent-count" | tr -d ' ')"
printf 'Findings\n- none\n\nVERDICT: MERGE\n' > "\$5"
exit 0
EOF
chmod +x "$HB/bin/agent-call.sh"
scratch_install_closure bin/lead-review.sh "$HB" >/dev/null || bad "closure of bin/lead-review.sh"
scratch_install_closure bin/jobs-client.sh "$HB" >/dev/null || bad "closure of bin/jobs-client.sh"
mkdir -p "$HB/bin/lib/lead-review/libs.d"
cp "$SRC/$FRAG" "$HB/bin/lib/lead-review/libs.d/"
cp "$SRC/bin/box-for.sh" "$SRC/bin/fleet-conf.sh" "$HB/bin/"
cp "$SRC/catalog/lanes.d/_lib.json" "$HB/catalog/lanes.d/"
cp "$SRC/prompts/lead-review.md" "$SRC/prompts/lead-review-checklist.md" "$HB/prompts/"
echo box-demo > "$HB/state/box-name"
cat > "$HB/fleet.conf" <<'EOF'
cromford example-org/cromford https://bh.test    /api/board 1 box-demo
EOF
# mk_pr <pr> <file> — the PR appends one line to <file>; prints the head sha
o="$T/origin/cromford.git"; w="$T/work/cromford"
git init -q --bare -b main "$o"; git init -q -b main "$w"
mkdir -p "$w/docs/api"; printf '# bh\n' > "$w/CLAUDE.md"; echo one > "$w/a.txt"
printf 'one\ntwo\n' > "$w/docs/API.md"; echo a > "$w/docs/api/a.md"
git -C "$w" add -A; git -C "$w" commit -qm base; git -C "$w" push -q "$o" main
mk_pr() {
  git -C "$w" checkout -q -B "pr$1" main
  echo "pr-line-$1" >> "$w/$2"; git -C "$w" commit -qam "pr $1"
  git -C "$w" push -q "$o" "HEAD:refs/pull/$1/head"
  git -C "$w" rev-parse HEAD
}
SHA_API=$(mk_pr 41 docs/API.md)
SHA_TXT=$(mk_pr 42 a.txt)
git clone -q "$o" "$T/repos/cromford"
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
m=GET; body=""; url=""; prev=""
for a in "\$@"; do
  case "\$prev" in -X) m="\$a" ;; --data-binary) body="\$a" ;; esac
  case "\$a" in http*) url="\$a" ;; esac
  prev="\$a"
done
case "\$body" in @*) body=\$(cat "\${body#@}") ;; esac
p="\${url#https://jobs.test}"
printf '%s %s %s\n' "\$m" "\$p" "\$body" >> "$T/log/worker"
code=200; out='{}'
case "\$m \$p" in
  "GET /api/conflict-hotspots"*) out='{"hotspots":[{"file":"worker/jobs/schema.sql","conflicts":17,"rebases":9,"window_days":30}],"run":{"last_ok_at":"2026-10-05T03:00:00Z","window_days":30},"total":1,"limit":10,"truncated":false}' ;;
  "GET /api/lead-reviews"*) out=\$(cat "$T/requests.json") ;;
  "POST /api/jobs") out='{"job":{"id":"job-7"}}' ;;
  "GET /api/model-routes/"*) out='{"ladder":[{"position":0,"model":"stub-model","runner":"claude"}],"source":"hub"}' ;;
esac
printf '%s\n%s' "\$out" "\$code"
EOF
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
case "\$*" in
  *"-X GET repos/"*"/pulls/"*)
    printf 'HTTP/2 200\r\n\r\n'
    jq -nc --arg s "\$(cat "$T/livehead")" '{state:"open",head:{sha:\$s},base:{ref:"main"},title:"t",body:"b"}' ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/curl" "$T/fakebin/gh"
LLOG="$HB/logs/lead-review.log"
tick() { # tick <pr> <sha>
  rm -f "$T/log/agent-count" "$T/log/prompt."* "$T/log/worker" "$LLOG"
  scratch_rm "$HB/state/lead-reviews"
  echo "$2" > "$T/livehead"
  jq -nc --argjson p "$1" --arg s "$2" '{requests:[{id:"lr-1",repo:"example-org/cromford",pr:$p,head_sha:$s,scope_notes:"only the lane",
    prior_verdict_ref:"v",status:"requested"}],truncated:false}' > "$T/requests.json"
  ( cd "$T" && PATH="$T/fakebin:$PATH" HARNESS="$HB" HARNESS_SECRET=test-secret JOBS_URL=https://jobs.test \
      JOBS_RETRIES=0 JOBS_BEAT_SECS=1 TMPDIR="$T/tmp" REPOS_ROOT="$T/repos" FLEET_CONF="$HB/fleet.conf" \
      LANE_GATE_DISABLE=1 GH_ETAG=0 bash "$HB/bin/lead-review.sh" tick ) > "$T/out" 2>&1; RC=$?
}
section() { awk '$0 == "## Conflict hotspots" {f=1; next} $0 == "## Diff" {f=0} f' "$T/log/prompt.1" 2>/dev/null; }
tick 41 "$SHA_API"
[ "$RC" = 0 ] && ok || bad "R12 rc=$RC out=$(cat "$T/out")"
[ -f "$T/log/prompt.1" ] && ok || bad "R12 no review prompt: $(cat "$LLOG" 2>/dev/null)"
S=$(section)
grep -qF '  1. worker/jobs/schema.sql — 17 conflicts, 9 rebases' <<<"$S" && ok || bad "R12 hotspot rows missing: $S"
grep -qxF -- '- [NOTE] shared-append: docs/API.md gets 1 line(s) at its end and its folder docs/api/ exists on origin/main. Put the entry in a new file in docs/api/ (rule "Shared pages and lists", BH-10004).' <<<"$S" \
  && ok || bad "R12 no shared-append note in the hotspot section: $S"
r=$(grep -n 'schema.sql' <<<"$S" | head -n 1 | cut -d: -f1); n=$(grep -n 'Shared-page appends' <<<"$S" | head -n 1 | cut -d: -f1)
[ -n "$r" ] && [ -n "$n" ] && [ "$n" -gt "$r" ] && ok || bad "R12 block not after the rows (rows=$r block=$n)"
grep -q 'conflict hotspots yes$' "$LLOG" 2>/dev/null && ok || bad "R12 HC_STATE log: $(grep hotspots "$LLOG" 2>/dev/null)"
tick 42 "$SHA_TXT"
[ -f "$T/log/prompt.1" ] && ok || bad "R12 (a.txt) no review prompt"
grep -q 'Shared-page appends' <<<"$(section)" && bad "R12 a block for a PR that appends to a.txt: $(section)" || ok

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
