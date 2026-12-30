#!/bin/bash
# tests/prepush-rounds.bh-11803-test.sh — the bounded, same-session fix rounds
# of the pre-push gate (BH-11803).
#
# The L cases test the lib bin/lib/prepush-rounds.sh, sourced from a scratch
# harness that scratch_install_closure builds:
#   L1  the knob table: prepush.fix_rounds, prepush.at_bound,
#       prepush.time_budget_s, through a setting_get stub keyed by row name
#   L2  the session pick: a resumable session, no .session file, a bad sid,
#       a .ctxkill marker, a missing transcript
#   L3  the brief: the exact finding lines byte for byte, the plan-paths rule,
#       "Do NOT push"; the green rows and the header are not in it
#   L4  the budget word: within | over | unknown (pure, no sleep)
#   L5  the PR body section names each red component
#   L6  the PR comment names each red component, the head and the round count
#   H0  bin/lib/hub-load-scan.sh (the pre-push set entry, T1): a bad argument
#       and a tree with no hub list are rc 2, never a green
# The S cases run the `# >>> prepush gate` span of bin/lib/rb/pr.sh (the G7
# way: awk-extracted, a stub bin/prepush-gate.sh in a scratch checkout) with a
# scratch harness that holds the lib:
#   S1  green: 0 fix calls, the push, the time line; the 2 new set entries run
#       on this tree below the budget fallback
#   S2  red until 1 fix round, once per finding line: 1 call, to the resumed
#       execute session, with the exact line; the push comes after the 2nd run
#   S3  rounds=2, red for 2 rounds: 2 calls, the push, nothing pushed red
#   S4  the bound is the row: rounds=3 always red, block: 3 calls, exit 6;
#       rounds=0: 0 calls, exit 6
#   S5  at the bound with push: 1 call, the push, the PR body section, the box
#       log line, the LIVE event; the comment span posts 1 comment naming each
#       red check (and logs `not posted` on a failed write)
#   S6  negatives: warn mode, could-not-run only, at_bound unreadable
#   S7  the comment span does nothing without PPG_RED_PUSHED or PR_URL
#   S8  no second gate script and no model call in the gate or the lib
# The P cases run the `# >>> prepush red pushed` block of pipeline-health:
#   P1  an answer -> one `prepush red pushed 7d: <project>=<n> ...` line
#   P2  an empty list -> `none`; an answer that is not a count -> `unknown`
#   P3  no answer -> `unknown (no answer ...)`; a fresh stamp -> no GET;
#       the days knob range
# The C cases prove the content of the 2 new set entries and the bind check:
#   C0  hls_list/scan/check and the 2 regexes equal the ratchet suite's shl_*
#       copy; hls_scan over this checkout equals shl_scan; the CLI's one-pass
#       check equals hls_check
#   C1  fast-lints --set <hub-load-scan>: a new hub stub is rc 1 with the NEW
#       line; a reason excuses; a 2-character reason, a read, a suffix: near misses
#   C2  plan-diff-bind: an unplanned path is `changed-not-planned`
#   C3  fast-lints --set <gh-reason-diff>: an added unreasoned GET is rc 1 and
#       names file:line; GH_REASON= makes it rc 0
#   R1  the D75 fragment and prompts/fix-round.d/plan-paths.md
# Each case uses its own dir under $T/<case>. 0 network calls: setting_get, CC,
# LIVE, prr_write and _jobs_req are shell stubs.
# hub-load: fixture text only (L3 and C1 write fixture lines that name bin/agent-call.sh into scratch trees); no case runs or sources a hub
# Run from anywhere; exit 0 = all pass.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# A scratch harness with the lib and its closure.
SH="$T/harness"; mkdir -p "$SH"
( cd "$DIR" && scratch_install_closure bin/lib/prepush-rounds.sh "$SH" ) >/dev/null \
  && [ -r "$SH/bin/lib/prepush-rounds.sh" ] && ok || bad "setup: scratch_install_closure bin/lib/prepush-rounds.sh failed"
( cd "$DIR" && scratch_install_closure bin/lib/execute-checkpoint-brief.sh "$SH" ) >/dev/null \
  || bad "setup: scratch_install_closure bin/lib/execute-checkpoint-brief.sh failed"
mkdir -p "$SH/prompts/fix-round.d"
[ -r "$DIR/prompts/fix-round.d/plan-paths.md" ] && cp "$DIR/prompts/fix-round.d/plan-paths.md" "$SH/prompts/fix-round.d/"

# lib — runs "$@" in a subshell that sourced the lib, with HARNESS=$SH.
lib() { ( HARNESS="$SH"; . "$SH/bin/lib/prepush-rounds.sh" || exit 99; "$@" ); }

# ── L1 the knob table ──────────────────────────────────────────────────────
# knob <rows-file> <project> <fn> — <fn> with a setting_get stub that answers
# from <rows-file> (`<row>=<value>` lines). A row value `!` is unreadable (rc 1).
knob() {
  ( HARNESS="$SH"; PROJECT="$2"; ROWS="$1"
    setting_get() { local l; l=$(awk -v k="$1" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); f = 1; exit } END { exit !f }' "$ROWS") || return 1
      [ "$l" = '!' ] && return 1; printf '%s' "$l"; }
    . "$SH/bin/lib/prepush-rounds.sh" || exit 99; "$3" )
}
L1="$T/l1"; mkdir -p "$L1"
# l1 <case> <rows> <fn> <want> [project]
l1() {
  printf '%b' "$2" > "$L1/$1.rows"
  local got; got=$(knob "$L1/$1.rows" "${5:-}" "$3")
  [ "$got" = "$4" ] && ok || bad "L1 $1: $3 with rows [$2] must be '$4', got '$got'"
}
l1 r0  'prepush.fix_rounds=0\n'  pprd_rounds 0
l1 r1  'prepush.fix_rounds=1\n'  pprd_rounds 1
l1 r3  'prepush.fix_rounds=3\n'  pprd_rounds 3
l1 r4  'prepush.fix_rounds=4\n'  pprd_rounds 1
l1 rn  'prepush.fix_rounds=-1\n' pprd_rounds 1
l1 rsp 'prepush.fix_rounds=2 \n' pprd_rounds 2
l1 rw  'prepush.fix_rounds=warn\n' pprd_rounds 1
l1 ru  'prepush.fix_rounds=!\n'  pprd_rounds 1
l1 rno ''                        pprd_rounds 1
l1 rp  'prepush.fix_rounds=1\nprepush.fix_rounds.cromford=2\n' pprd_rounds 2 cromford
l1 rpo 'prepush.fix_rounds=3\nprepush.fix_rounds.project-3=0\n' pprd_rounds 3 cromford
l1 ap  'prepush.at_bound=push\n'  pprd_at_bound push
l1 aP  'prepush.at_bound=PUSH\n'  pprd_at_bound push
l1 ab  'prepush.at_bound=block\n' pprd_at_bound block
l1 aw  'prepush.at_bound=warn\n'  pprd_at_bound block
l1 ae  'prepush.at_bound=\n'      pprd_at_bound block
l1 au  'prepush.at_bound=!\n'     pprd_at_bound block
l1 ano ''                         pprd_at_bound block
l1 app 'prepush.at_bound=push\nprepush.at_bound.cromford=block\n' pprd_at_bound block cromford
l1 b0  ''                                pprd_budget_s 300
l1 b1  'prepush.time_budget_s=120\n'     pprd_budget_s 120
l1 b2  'prepush.time_budget_s=0\n'       pprd_budget_s 300
l1 b3  'prepush.time_budget_s=3601\n'    pprd_budget_s 300
l1 b4  'prepush.time_budget_s=x\n'       pprd_budget_s 300
# No setting_get at all: every fallback.
got=$(lib pprd_rounds)/$(lib pprd_at_bound)/$(lib pprd_budget_s)
[ "$got" = "1/block/300" ] && ok || bad "L1 no setting_get: the fallbacks must be 1/block/300, got $got"
# Source time: no output, safe under set -u.
out=$( ( set -u; HARNESS="$SH"; . "$SH/bin/lib/prepush-rounds.sh" ) 2>&1 ); rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok || bad "L1 source: the lib must source quietly under set -u (rc $rc, out [$out])"

# ── L2 the session pick ────────────────────────────────────────────────────
L2="$T/l2"; mkdir -p "$L2/projects/p1"
SID=00000000-0000-0000-0000-000000000001
printf '{"x":1}\n' > "$L2/projects/p1/$SID.jsonl"
# l2 <case> <session-line|-> <want> [ctxkill]
l2() {
  local B="$L2/$1"; mkdir -p "$B"
  [ "$2" = - ] || printf '%s\n' "$2" > "$B/execute-run.txt.session"
  [ "${4:-}" = ctxkill ] && : > "$B/execute-run.txt.ctxkill"
  local got; got=$( CLAUDE_PROJECTS_DIR="$L2/projects" lib pprd_session "$B" ); local rc=$?
  [ "$rc" = 0 ] && [ "$got" = "$3" ] && ok || bad "L2 $1: pprd_session must print '$3' (rc 0), got '$got' (rc $rc)"
}
l2 sid    "$SID"           "$SID"
l2 nofile -                ""
l2 slash  "a/$SID"         ""
l2 ctx    "$SID"           ""  ctxkill
l2 notx   "00000000-0000-0000-0000-000000000002" ""
got=$( lib pprd_session "$L2/no-such-build" ); [ -z "$got" ] && ok || bad "L2 no build dir: must print nothing, got '$got'"

# ── L3 the brief ───────────────────────────────────────────────────────────
L3="$T/l3"; mkdir -p "$L3"
F1='ratchet: NEW tests/x.bh-1-test.sh: cat > "$H/bin/agent-call.sh"'
F2='plan-diff-bind: changed-not-planned catalog/x.d/bh-1.tsv'
F3='gh-reason-diff: bin/x.sh:2: gh_rest GET "repos/o/r/pulls/1" > f'
{ printf 'prepush-gate: base origin/main head abc123 mode block\n'
  printf 'prepush-gate: schema-stamp green rc=0 1s\n'
  printf 'prepush-gate: fast-lints RED rc=1 3s\n'
  printf '  %s\n' "$F1" "$F3"
  printf 'prepush-gate: rules-pack RED rc=1 2s [plan-diff-bind]\n'
  printf '  %s\n' "$F2"
  printf 'prepush-gate: RED green=1 red=2 could-not-run=0\n'; } > "$L3/prepush-gate.txt"
lib pprd_brief "$L3/prepush-gate.txt" "fast-lints, rules-pack [plan-diff-bind]" ticket/bh-1 origin/main 1 2 > "$L3/brief.txt"
for f in "$F1" "$F2" "$F3"; do
  grep -qxF -- "  $f" "$L3/brief.txt" && ok || bad "L3: the brief must hold the finding line byte for byte: [$f]"
done
grep -qF 'prepush-gate: fast-lints RED rc=1 3s' "$L3/brief.txt" && ok || bad "L3: the brief must hold the red component line"
grep -qF 'schema-stamp green' "$L3/brief.txt" && bad "L3: the brief must not hold a green row" || ok
grep -qF 'head abc123' "$L3/brief.txt" && bad "L3: the brief must not hold the header line" || ok
grep -qF 'RED green=1' "$L3/brief.txt" && bad "L3: the brief must not hold the verdict line" || ok
grep -qF 'Files to touch' "$L3/brief.txt" && grep -qF 'TEST-CHANGE:' "$L3/brief.txt" && ok \
  || bad "L3: the brief must carry the plan-paths rule (Files to touch, TEST-CHANGE:)"
grep -qF 'Do NOT push' "$L3/brief.txt" && ok || bad "L3: the brief must say Do NOT push"
grep -qF '(round 1 of 2)' "$L3/brief.txt" && grep -qF 'ticket/bh-1' "$L3/brief.txt" && ok \
  || bad "L3: the brief must name the round, the bound and the branch"
grep -qF 'fast-lints, rules-pack [plan-diff-bind]' "$L3/brief.txt" && ok || bad "L3: the brief must name the red ids"
# pprd_findings on an unreadable file: nothing, rc 0.
got=$(lib pprd_findings "$L3/no-such.txt"); rc=$?
[ "$rc" = 0 ] && [ -z "$got" ] && ok || bad "L3: pprd_findings on a missing file must print nothing, rc 0 (rc $rc)"

# ── L4 the budget word ─────────────────────────────────────────────────────
# l4 <secs> <budget> <want>
l4() { local got; got=$(lib pprd_budget_verdict "$1" "$2"); [ "$got" = "$3" ] && ok || bad "L4: pprd_budget_verdict $1 $2 must be '$3', got '$got'"; }
l4 1 300 within
l4 300 300 within
l4 301 300 over
l4 x 300 unknown
l4 '' 300 unknown

# ── L5 the PR body section ─────────────────────────────────────────────────
L5="$T/l5"; mkdir -p "$L5"
lib pprd_section "fast-lints, rules-pack [plan-diff-bind]" 2 > "$L5/section.md"
grep -qxF '## Pre-push gate: red after 2 fix round(s)' "$L5/section.md" && ok || bad "L5: the section heading must name the round count"
grep -qxF -- '- `fast-lints`' "$L5/section.md" && grep -qxF -- '- `rules-pack [plan-diff-bind]`' "$L5/section.md" && ok \
  || bad "L5: the section must list each red component: $(cat "$L5/section.md")"

# ── L6 the PR comment ──────────────────────────────────────────────────────
L6="$T/l6"; mkdir -p "$L6"
lib pprd_comment "rules-pack [plan-diff-bind]" 1 0123456789abcdef0123 > "$L6/comment.md"
grep -qF 'after 1 fix round(s)' "$L6/comment.md" && ok || bad "L6: the comment must name the round count"
grep -qF '0123456789ab' "$L6/comment.md" && ! grep -qF '0123456789abc' "$L6/comment.md" && ok \
  || bad "L6: the comment must name the head as 12 characters"
grep -qxF -- '- `rules-pack [plan-diff-bind]`' "$L6/comment.md" && grep -qF 'plan-diff-bind' "$L6/comment.md" && ok \
  || bad "L6: the comment must name the red check: $(cat "$L6/comment.md")"
grep -qF 'CI will show the same red' "$L6/comment.md" && ok || bad "L6: the comment must say CI will show the same red"

# ── H0 the hub-load scan CLI refuses what it cannot judge ─────────────────
H0="$T/h0"; mkdir -p "$H0/tree/tests"
HLS="$DIR/bin/lib/hub-load-scan.sh"
bash "$HLS" -x > "$H0/usage.txt" 2>&1; rc=$?
[ "$rc" = 2 ] && grep -qF 'usage: hub-load-scan.sh [repo]' "$H0/usage.txt" && ok || bad "H0: a flag argument must be rc 2 with the usage line (rc $rc)"
bash "$HLS" "$H0/tree" > "$H0/nolist.txt" 2>&1; rc=$?
[ "$rc" = 2 ] && grep -qF 'cannot read' "$H0/nolist.txt" && ok || bad "H0: a tree with no catalog/suite-hubs.txt must be rc 2 (rc $rc: $(cat "$H0/nolist.txt"))"

# ── S the prepush gate span ────────────────────────────────────────────────
PRSH="$DIR/bin/lib/rb/pr.sh"
awk '/^# >>> prepush gate/{f=1} f{print} /^# <<< prepush gate/{exit}' "$PRSH" > "$T/gate-span.sh"
awk '/^# >>> prepush red comment/{f=1} f{print} /^# <<< prepush red comment/{exit}' "$PRSH" > "$T/comment-span.sh"
[ -s "$T/gate-span.sh" ] && ok || bad "S: no '# >>> prepush gate' span in bin/lib/rb/pr.sh"
[ -s "$T/comment-span.sh" ] && ok || bad "S: no '# >>> prepush red comment' span in bin/lib/rb/pr.sh"
SSID=00000000-0000-0000-0000-000000000003
# smk <case> <id> <subids> <finding> <fix-at> [cnr]
#   A scratch checkout whose bin/prepush-gate.sh is a stub. It is red in <id>
#   (summary col 5 <subids>; the id itself when it has none, as the real
#   gate) with the one indented <finding> line while the
#   build's cc-calls file has fewer than <fix-at> lines (99: always red, 0:
#   green). `cnr` makes it could-not-run only. A per-case harness links the
#   scratch harness's bin/ and prompts/ and has its own logs/.
smk() {
  local d="$T/$1"
  mkdir -p "$d/co/bin" "$d/build" "$d/h/logs" "$d/projects/p1"
  ln -s "$SH/bin" "$d/h/bin"; ln -s "$SH/prompts" "$d/h/prompts"
  printf '%s\n' "$2" > "$d/id"; printf '%s\n' "$3" > "$d/sub"; printf '%s\n' "$4" > "$d/finding"
  { printf '#!/bin/bash\nD=%q\nFIXAT=%q\nCNR=%q\n' "$d" "$5" "${6:-}"
    cat <<'EOS'
O=""; while [ $# -gt 0 ]; do case "$1" in --out) O=$2; shift ;; esac; shift; done
echo gate >> "$D/order"; mkdir -p "$O"
ID=$(cat "$D/id"); SUB=$(cat "$D/sub"); F=$(cat "$D/finding")
n=$(grep -c . "$D/build/cc-calls" 2>/dev/null); n=${n:-0}
echo "prepush-gate: base origin/main head 0000aaaa mode block"
echo "prepush-gate: schema-stamp green rc=0 1s"
if [ -n "$CNR" ]; then
  printf 'schema-stamp\tgreen\t0\t1\t-\norphans\tcould-not-run\t125\t3\t-\n' > "$O/summary.tsv"
  echo "prepush-gate: orphans could-not-run rc=125 3s"; exit 1
fi
if [ "$n" -lt "$FIXAT" ]; then
  printf 'schema-stamp\tgreen\t0\t1\t-\n%s\tred\t1\t3\t%s\n' "$ID" "$SUB" > "$O/summary.tsv"
  echo "prepush-gate: $ID RED rc=1 3s"; printf '  %s\n' "$F"
  echo "prepush-gate: RED green=1 red=1 could-not-run=0"; exit 1
fi
printf 'schema-stamp\tgreen\t0\t1\t-\n%s\tgreen\t0\t3\t-\n' "$ID" > "$O/summary.tsv"
echo "prepush-gate: GREEN green=2 red=0 could-not-run=0"; exit 0
EOS
  } > "$d/co/bin/prepush-gate.sh"
  chmod +x "$d/co/bin/prepush-gate.sh"
}
# ssess <case> — a resumable execute session for the case's build.
ssess() { printf '%s\n' "$SSID" > "$T/$1/build/execute-run.txt.session"; printf '{"x":1}\n' > "$T/$1/projects/p1/$SSID.jsonl"; }
# srun <case> <rows> [comment] — runs the gate span (then, with `comment`, the
# comment span with PR_URL set) in the case's checkout with a setting_get stub
# that answers from <rows> (`<row>=<value>` lines, `!` unreadable). Prints the
# exit code. $PRR_RC is the prr_write stub's rc.
srun() {
  local d="$T/$1"
  printf '%b' "$2" > "$d/rows"
  ( cd "$d/co" && env D="$d" BUILD="$d/build" PROJECT=cromford KEY=BH-1 BASE=origin/main HARNESS="$d/h" \
      CLAUDE_PROJECTS_DIR="$d/projects" CLAUDE_CONFIG_DIR="$d/no-config" CMT="${3:-}" PRR_RC="${PRR_RC:-0}" \
      bash -c '
        set -uo pipefail
        STAMP() { echo TS; }
        RESULT() { printf "%s\n" "$1" > "$BUILD/RESULT"; }
        escalate_block() { printf "%s\n%s\n" "$1" "$2" > "$BUILD/escalate"; }
        setting_get() { local l; l=$(awk -v k="$1" "index(\$0, k \"=\") == 1 { print substr(\$0, length(k) + 2); f = 1; exit } END { exit !f }" "$D/rows") || return 1
          [ "$l" = "!" ] && return 1; printf "%s" "$l"; }
        CC() { local n; printf "%s\t%s\t%s\t%s\n" "$1" "$2" "$3" "${LADDER_RESUME_SID:-}" >> "$BUILD/cc-calls"
          n=$(grep -c . "$BUILD/cc-calls"); printf "%s" "$5" > "$BUILD/cc-prompt-$n"; echo cc >> "$D/order"; return 0; }
        LIVE() { printf "%s|%s|%s\n" "$1" "$2" "$3" >> "$BUILD/live"; }
        EXECUTE_MODEL=em; FIX_MODEL=fm; BRANCH=ticket/bh-1
        PREPR_SECTION=""
        . "$0"
        printf "%s" "$PREPR_SECTION" > "$BUILD/section"
        echo push >> "$D/order"; echo PUSH_REACHED
        if [ -n "$CMT" ]; then
          PR_URL=https://github.com/o/r/pull/7; PRR_SLUG=o/r; PRR_NUM=7
          prr_write() { printf "%s\n" "$@" > "$BUILD/prr-$(ls "$BUILD" | grep -c "^prr-")"; return "$PRR_RC"; }
          . "$1"
        fi
      ' "$T/gate-span.sh" "$T/comment-span.sh" > "$d/out.txt" 2>&1; echo $? )
}
ccn() { local n; n=$(grep -c . "$T/$1/build/cc-calls" 2>/dev/null); echo "${n:-0}"; }
order() { tr '\n' ' ' < "$T/$1/order" 2>/dev/null | sed 's/ $//'; }

# S1 green: no fix call, the push, the time line.
smk s1 fast-lints fast-lints 'x' 0
RC=$(srun s1 '')
[ "$RC" = 0 ] && grep -q PUSH_REACHED "$T/s1/out.txt" && ok || bad "S1: green must reach the push (rc $RC): $(cat "$T/s1/out.txt")"
[ "$(ccn s1)" = 0 ] && ok || bad "S1: green must make 0 fix calls, got $(ccn s1)"
grep -qE 'PREPUSH-GATE time=[0-9]+s budget=300s (within|over)$' "$T/s1/build/pipeline.log" && ok \
  || bad "S1: no 'PREPUSH-GATE time=<s>s budget=300s within|over' line: $(cat "$T/s1/build/pipeline.log")"
grep -q 'PREPUSH-GATE round' "$T/s1/build/pipeline.log" && bad "S1: green must log no fix round" || ok
[ ! -s "$T/s1/build/live" ] && ok || bad "S1: green must emit no LIVE event"
# The 2 new set entries on this tree: the time they add is below the budget fallback.
t0=$SECONDS
( cd "$DIR" && bash bin/lib/hub-load-scan.sh . ) > "$T/s1/hls.txt" 2>&1; hrc=$?
( cd "$DIR" && bash bin/lib/gh-reason-diff.sh --base origin/main . ) > "$T/s1/grd.txt" 2>&1; grc=$?
added=$((SECONDS - t0)); echo "added time: ${added}s (hub-load-scan rc $hrc, gh-reason-diff rc $grc)"   # determinism: ok the added-time check of the plan (S1): about 2 s against a 300 s bound
[ "$hrc" -le 1 ] && [ "$grc" -le 1 ] && ok || bad "S1: the 2 new set entries must judge this tree (rc 0 or 1), got $hrc/$grc: $(cat "$T/s1/hls.txt" "$T/s1/grd.txt")"
[ "$added" -lt "$(lib pprd_budget_s)" ] && ok || bad "S1: the 2 new set entries took ${added}s, not below the budget fallback $(lib pprd_budget_s)s"

# S2 red until 1 fix round, once per finding line.
s2() { # s2 <case> <id> <subids> <finding> <red-ids>
  smk "$1" "$2" "$3" "$4" 1; ssess "$1"
  RC=$(srun "$1" 'prepush.fix_rounds=1\nprepush.at_bound=block\n')
  [ "$RC" = 0 ] && grep -q PUSH_REACHED "$T/$1/out.txt" && ok || bad "S2 $1: a red that 1 round clears must reach the push (rc $RC): $(cat "$T/$1/out.txt")"
  [ "$(ccn "$1")" = 1 ] && ok || bad "S2 $1: want exactly 1 fix call, got $(ccn "$1")"
  [ "$(order "$1")" = "gate cc gate push" ] && ok || bad "S2 $1: the push must come after the 2nd gate run, order [$(order "$1")]"
  grep -qxF -- "  $4" "$T/$1/build/cc-prompt-1" && ok || bad "S2 $1: the fix prompt must hold the exact line [$4]"
  grep -qF -- "$5" "$T/$1/build/cc-prompt-1" && ok || bad "S2 $1: the fix prompt must name the red ids [$5]"
  [ "$(cut -f4 "$T/$1/build/cc-calls")" = "$SSID" ] && ok || bad "S2 $1: LADDER_RESUME_SID must be the execute session, got [$(cut -f4 "$T/$1/build/cc-calls")]"
  [ "$(cut -f1,2 "$T/$1/build/cc-calls")" = "$(printf 'fix\tem')" ] && ok || bad "S2 $1: a resumed round must use the execute model, got [$(cut -f1,2 "$T/$1/build/cc-calls")]"
  grep -qF "PREPUSH-GATE round 1/1 session=$SSID red=[$5]" "$T/$1/build/pipeline.log" && ok || bad "S2 $1: no round line: $(cat "$T/$1/build/pipeline.log")"
  grep -q PREPUSH-RED-PUSHED "$T/$1/h/logs/prepush-gate.log" 2>/dev/null && bad "S2 $1: a green head must not be logged as pushed red" || ok
}
s2 s2a fast-lints fast-lints "$F1" fast-lints
s2 s2b rules-pack plan-diff-bind "$F2" 'rules-pack [plan-diff-bind]'
s2 s2c fast-lints fast-lints "$F3" fast-lints

# S3 rounds=2, red for 2 rounds, no session: 2 fresh calls, the push.
smk s3 fast-lints fast-lints "$F1" 2
RC=$(srun s3 'prepush.fix_rounds=2\nprepush.at_bound=push\n')
[ "$RC" = 0 ] && [ "$(ccn s3)" = 2 ] && [ "$(order s3)" = "gate cc gate cc gate push" ] && ok \
  || bad "S3: want 2 fix calls then the push (rc $RC, calls $(ccn s3), order [$(order s3)])"
[ "$(cut -f2,4 "$T/s3/build/cc-calls" | sort -u)" = "$(printf 'fm\t')" ] && ok || bad "S3: no session must be a fresh fix call with the fix model: $(cat "$T/s3/build/cc-calls")"
grep -qF 'PREPUSH-GATE round 2/2 session=fresh' "$T/s3/build/pipeline.log" && ok || bad "S3: no 'round 2/2 session=fresh' line"
grep -qF '(round 2 of 2)' "$T/s3/build/cc-prompt-2" && ok || bad "S3: the 2nd prompt must say round 2 of 2"
[ ! -s "$T/s3/build/live" ] && ! grep -q 'red after' "$T/s3/build/section" && ok || bad "S3: a head green inside the bound must not be pushed red"

# S4 the bound is the row.
smk s4 rules-pack plan-diff-bind "$F2" 99
RC=$(srun s4 'prepush.fix_rounds=3\nprepush.at_bound=block\n')
[ "$RC" = 6 ] && [ "$(ccn s4)" = 3 ] && ok || bad "S4: rounds=3 always red, block: want 3 calls and exit 6, got $(ccn s4) and $RC"
grep -q PUSH_REACHED "$T/s4/out.txt" && bad "S4: block must not reach the push" || ok
grep -q 'REVIEW_BLOCKED prepush-gate' "$T/s4/build/RESULT" 2>/dev/null && ok || bad "S4: want REVIEW_BLOCKED prepush-gate"
smk s4z rules-pack plan-diff-bind "$F2" 99
RC=$(srun s4z 'prepush.fix_rounds=0\nprepush.at_bound=block\n')
[ "$RC" = 6 ] && [ "$(ccn s4z)" = 0 ] && ok || bad "S4: rounds=0: want 0 calls and exit 6, got $(ccn s4z) and $RC"

# S5 at the bound with push: the section, the log, the event and 1 comment.
smk s5 rules-pack plan-diff-bind "$F2" 99
git -C "$T/s5/co" init -q && git -C "$T/s5/co" -c user.email=t@t -c user.name=t commit -q --allow-empty -m s5
S5H=$(git -C "$T/s5/co" rev-parse HEAD)
RC=$(srun s5 'prepush.fix_rounds=1\nprepush.at_bound=push\n' comment)
[ "$RC" = 0 ] && grep -q PUSH_REACHED "$T/s5/out.txt" && [ "$(ccn s5)" = 1 ] && ok \
  || bad "S5: at the bound with push: want 1 call and the push (rc $RC, calls $(ccn s5)): $(cat "$T/s5/out.txt")"
grep -qxF '## Pre-push gate: red after 1 fix round(s)' "$T/s5/build/section" && grep -qF 'plan-diff-bind' "$T/s5/build/section" && ok \
  || bad "S5: PREPR_SECTION must have the red section naming plan-diff-bind: $(cat "$T/s5/build/section")"
grep -qF "PREPUSH-RED-PUSHED project=cromford key=BH-1 head=${S5H:0:12} ids=rules-pack [plan-diff-bind] rounds=1" "$T/s5/h/logs/prepush-gate.log" 2>/dev/null && ok \
  || bad "S5: no PREPUSH-RED-PUSHED line: $(cat "$T/s5/h/logs/prepush-gate.log" 2>/dev/null)"
grep -qxF "prepush-red|PREPUSH_RED_PUSHED|head=${S5H:0:12} rounds=1 red=rules-pack [plan-diff-bind]" "$T/s5/build/live" 2>/dev/null && ok \
  || bad "S5: the LIVE stub must get prepush-red PREPUSH_RED_PUSHED: $(cat "$T/s5/build/live" 2>/dev/null)"
[ "$(ls "$T/s5/build" | grep -c '^prr-')" = 1 ] && ok || bad "S5: want exactly 1 prr_write call, got $(ls "$T/s5/build" | grep -c '^prr-')"
P5="$T/s5/build/prr-0"
[ "$(sed -n '1,4p' "$P5" 2>/dev/null | tr '\n' ' ')" = "o/r 7 comment - " ] && [ "$(sed -n '5,9p' "$P5" | tr '\n' ' ')" = "gh pr comment https://github.com/o/r/pull/7 --body " ] && ok \
  || bad "S5: prr_write must get 'o/r 7 comment - gh pr comment <url> --body': $(cat "$P5" 2>/dev/null)"
grep -qF -- '- `rules-pack [plan-diff-bind]`' "$P5" && grep -qF "${S5H:0:12}" "$P5" && ok || bad "S5: the comment body must name rules-pack, plan-diff-bind and the head: $(cat "$P5")"
grep -qF 'PREPUSH-RED comment posted on https://github.com/o/r/pull/7' "$T/s5/build/pipeline.log" && ok || bad "S5: no 'comment posted' line"
smk s5f fast-lints fast-lints "$F1" 99
RC=$(PRR_RC=1 srun s5f 'prepush.fix_rounds=1\nprepush.at_bound=push\n' comment)
[ "$RC" = 0 ] && grep -qF 'PREPUSH-RED comment not posted on' "$T/s5f/build/pipeline.log" && ok \
  || bad "S5: a failed comment write must log 'not posted' and never fail the build (rc $RC)"

# S6 negatives for the at-bound push.
smk s6w fast-lints fast-lints "$F1" 99
RC=$(srun s6w 'prepush.gate_mode=warn\nprepush.fix_rounds=3\nprepush.at_bound=push\n')
[ "$RC" = 0 ] && [ "$(ccn s6w)" = 0 ] && grep -qF '## Pre-push gate: red (mode warn)' "$T/s6w/build/section" && ok \
  || bad "S6: warn mode red: want 0 calls, the push and the warn section (rc $RC, calls $(ccn s6w))"
[ ! -e "$T/s6w/h/logs/prepush-gate.log" ] && [ ! -s "$T/s6w/build/live" ] && ok || bad "S6: warn mode must not log a head pushed red"
smk s6c fast-lints fast-lints "$F1" 99 cnr
RC=$(srun s6c 'prepush.fix_rounds=3\nprepush.at_bound=push\n')
[ "$RC" = 0 ] && [ "$(ccn s6c)" = 0 ] && ok || bad "S6: could-not-run only: want 0 calls and the push (rc $RC, calls $(ccn s6c))"
grep -q PREPUSH-RED-PUSHED "$T/s6c/h/logs/prepush-gate.log" 2>/dev/null && bad "S6: could-not-run only must not log a head pushed red" || ok
smk s6u fast-lints fast-lints "$F1" 99
RC=$(srun s6u 'prepush.fix_rounds=1\nprepush.at_bound=!\n')
[ "$RC" = 6 ] && [ "$(ccn s6u)" = 1 ] && ok || bad "S6: at_bound unreadable: want exit 6 after 1 call, got $RC after $(ccn s6u)"
grep -q PREPUSH-RED-PUSHED "$T/s6u/h/logs/prepush-gate.log" 2>/dev/null && bad "S6: at_bound unreadable must not push red" || ok

# S7 the comment span alone: nothing without PPG_RED_PUSHED or without PR_URL.
s7() { # s7 <case> <PPG_RED_PUSHED> <PR_URL>
  local d="$T/$1"; mkdir -p "$d"
  ( cd "$d" && env BUILD="$d" PROJECT=cromford KEY=BH-1 PPG_RED_PUSHED="$2" PR_URL="$3" HARNESS="$SH" bash -c '
      set -uo pipefail
      STAMP() { echo TS; }; PRR_SLUG=o/r; PRR_NUM=7
      . "$HARNESS/bin/lib/prepush-rounds.sh"
      prr_write() { echo call >> "$BUILD/prr"; }
      . "$0"' "$T/comment-span.sh" ) > "$d/out.txt" 2>&1
  [ ! -e "$d/prr" ] && ok || bad "S7 $1: the comment span must make no write (PPG_RED_PUSHED=[$2] PR_URL=[$3])"
}
s7 s7a '' https://github.com/o/r/pull/7
s7 s7b 'fast-lints' ''

# S8 no second gate, no model call in the gate or the lib.
[ "$(grep -cF 'bin/prepush-gate.sh --base "$BASE" --out' "$T/gate-span.sh")" = 2 ] && ok || bad "S8: the span must call bin/prepush-gate.sh --base in _ppg_run's 2 branches only"
other=$(grep -oE 'bin/[A-Za-z0-9_./-]*gate[A-Za-z0-9_.-]*\.sh' "$T/gate-span.sh" | sort -u | grep -vxF -e bin/prepush-gate.sh -e bin/lib/gate-after.sh)   # gate-after.sh (BH-11938) is the hook lib the span sources; it runs no gate
[ -z "$other" ] && ok || bad "S8: the span names a second gate script: $(tr '\n' ' ' <<<"$other")"
for f in bin/prepush-gate.sh bin/fast-lints.sh bin/lib/prepush-rounds.sh; do
  calls=$(grep -nE 'agent-call|(^|[^A-Za-z0-9_])CC([^A-Za-z0-9_]|$)' "$DIR/$f" | grep -vE '^[0-9]+:[[:space:]]*#')
  [ -z "$calls" ] && ok || bad "S8: $f makes a model call: $(head -3 <<<"$calls")"
done

# ── P the pipeline-health block ────────────────────────────────────────────
# P1-P3 run the `# >>> prepush red pushed` block of
# config/pipeline-health.d/4850-prepush-red-pushed.txt (extracted by its
# markers) with a stub _jobs_req. Every date in a stub answer is relative to now.
PFRAG="$DIR/config/pipeline-health.d/4850-prepush-red-pushed.txt"
awk '/^# >>> prepush red pushed/{f=1;next} /^# <<< prepush red pushed/{exit} f' "$PFRAG" > "$T/ph-block.sh" 2>/dev/null
[ -s "$T/ph-block.sh" ] && ok || bad "P: no '# >>> prepush red pushed' block in $PFRAG"
awk '/^# >>> prepush red pushed/{f=1;next} /^# <<< prepush red pushed/{exit} f' "$DIR/bin/pipeline-health.sh" | cmp -s - "$T/ph-block.sh" \
  && ok || bad "P: the block in bin/pipeline-health.sh differs from its fragment (render not written?)"
# One anchor for the P cases: every since/last_at is relative to it, never a calendar literal.
NOW=$(date -u +%s)
PSINCE=$(date -u -d "@$((NOW - 7*86400))" +%FT%TZ); PL1=$(date -u -d "@$((NOW - 86400))" +%FT%TZ); PL2=$(date -u -d "@$((NOW - 2*86400))" +%FT%TZ)
# pblk <case> <answer-file|-> [stamp-epoch] — runs the block; '-' = _jobs_req fails.
pblk() {
  local d="$T/$1"; mkdir -p "$d/logs" "$d/state"
  [ -n "${3:-}" ] && echo "$3" > "$d/state/prepush-red.stamp"
  ( export H="$d" NOW; ANS="$2"
    STAMP() { echo TS; }
    _jobs_req() { echo "$*" >> "$H/req.txt"; [ "$ANS" != - ] || return 1; cat "$ANS"; }
    set -u; . "$T/ph-block.sh" ) > "$d/out.txt" 2>&1
}
# P1 an answer with 2 projects -> one line, project=count, in name order.
mkdir -p "$T/p1"
printf '{"days":7,"since":"%s","projects":[{"project":"cromford","count":2,"last_at":"%s"},{"project":"project-3","count":1,"last_at":"%s"}]}\n' \
  "$PSINCE" "$PL1" "$PL2" > "$T/p1/answer.json"
pblk p1 "$T/p1/answer.json"
[ "$(grep -c 'prepush red pushed' "$T/p1/logs/pipeline-health.log" 2>/dev/null)" = 1 ] \
  && grep -qxF 'TS prepush red pushed 7d: cromford=2 project-3=1' "$T/p1/logs/pipeline-health.log" && ok \
  || bad "P1: want one 'prepush red pushed 7d: cromford=2 project-3=1' line, got: $(cat "$T/p1/logs/pipeline-health.log" 2>/dev/null) $(cat "$T/p1/out.txt")"
grep -qxF 'GET /api/prepush-red/count?days=7' "$T/p1/req.txt" 2>/dev/null && ok || bad "P1: want GET /api/prepush-red/count?days=7, got: $(cat "$T/p1/req.txt" 2>/dev/null)"
# P2 an empty list -> none; an answer that is not a count -> unknown, never none.
mkdir -p "$T/p2"
printf '{"days":7,"since":"%s","projects":[]}\n' "$PSINCE" > "$T/p2/answer.json"
pblk p2 "$T/p2/answer.json"
grep -qxF 'TS prepush red pushed 7d: none' "$T/p2/logs/pipeline-health.log" 2>/dev/null && ok \
  || bad "P2: empty list: want 'none', got: $(cat "$T/p2/logs/pipeline-health.log" 2>/dev/null) $(cat "$T/p2/out.txt")"
mkdir -p "$T/p2b"; echo '{"error":"x"}' > "$T/p2b/answer.json"
pblk p2b "$T/p2b/answer.json"
grep -qxF 'TS prepush red pushed 7d: unknown (answer not a prepush-red count)' "$T/p2b/logs/pipeline-health.log" 2>/dev/null && ok \
  || bad "P2: bad answer: want 'unknown (answer not a prepush-red count)', got: $(cat "$T/p2b/logs/pipeline-health.log" 2>/dev/null)"
# P3 no answer -> unknown; a fresh stamp -> no GET and no line.
pblk p3 -
grep -qxF 'TS prepush red pushed 7d: unknown (no answer from GET /api/prepush-red/count)' "$T/p3/logs/pipeline-health.log" 2>/dev/null && ok \
  || bad "P3: no answer: want 'unknown (no answer from GET /api/prepush-red/count)', got: $(cat "$T/p3/logs/pipeline-health.log" 2>/dev/null) $(cat "$T/p3/out.txt")"
pblk p3f "$T/p1/answer.json" "$NOW"
[ ! -e "$T/p3f/req.txt" ] && [ ! -s "$T/p3f/logs/pipeline-health.log" ] && ok \
  || bad "P3: a fresh stamp must make no GET and no line (req: $(cat "$T/p3f/req.txt" 2>/dev/null))"
# P3 the days knob: out of range falls back to 7; in range is passed through.
( export PREPUSH_RED_DAYS=31; pblk p3d "$T/p1/answer.json" )
grep -qxF 'GET /api/prepush-red/count?days=7' "$T/p3d/req.txt" 2>/dev/null && ok || bad "P3: PREPUSH_RED_DAYS=31 must fall back to 7, got: $(cat "$T/p3d/req.txt" 2>/dev/null)"
( export PREPUSH_RED_DAYS=3; pblk p3e "$T/p1/answer.json" )
grep -qxF 'GET /api/prepush-red/count?days=3' "$T/p3e/req.txt" 2>/dev/null && grep -qF 'prepush red pushed 3d:' "$T/p3e/logs/pipeline-health.log" && ok \
  || bad "P3: PREPUSH_RED_DAYS=3 must ask for days=3 and say 3d, got: $(cat "$T/p3e/req.txt" 2>/dev/null)"

# ── C0 parity: the lib's copy equals the ratchet suite's code ──────────────
# fdef <file> <name> — the text of function <name> (its `name() {` line to the
# first `}` line, or the one line of a one-line function).
fdef() { awk -v n="$2" '$0 ~ "^" n "\\(\\) \\{" { f = 1 } f { print } f && /^}/ { exit } f && /\}$/ && $0 ~ "^" n "\\(\\)" { exit }' "$1"; }
RAT="$DIR/tests/suite-hub-load-ratchet.bh-11460-test.sh"
C0="$T/c0"; mkdir -p "$C0"
for fn in list scan check; do
  fdef "$RAT" "shl_$fn" | sed 's/shl_/hls_/g; s/SHL_/HLS_/g' > "$C0/rat-$fn.txt"
  fdef "$HLS" "hls_$fn" > "$C0/lib-$fn.txt"
  [ -s "$C0/rat-$fn.txt" ] && cmp -s "$C0/rat-$fn.txt" "$C0/lib-$fn.txt" && ok \
    || bad "C0: hls_$fn differs from the ratchet suite's shl_$fn: $(diff "$C0/rat-$fn.txt" "$C0/lib-$fn.txt" | head -5)"
done
for re in READ RUN; do
  r1=$(grep -E "^SHL_${re}_RE=" "$RAT" | sed "s/^SHL_/HLS_/"); r2=$(grep -E "^HLS_${re}_RE=" "$HLS")
  [ -n "$r1" ] && [ "$r1" = "$r2" ] && ok || bad "C0: HLS_${re}_RE differs from the ratchet suite's SHL_${re}_RE"
done
# The two scans over this checkout print the same rows.
{ grep -E '^SHL_(READ|RUN)_RE=' "$RAT"; for fn in list scan; do fdef "$RAT" "shl_$fn"; done; } > "$C0/shl.sh"
( . "$C0/shl.sh" && shl_scan "$DIR" "$DIR/catalog/suite-hubs.txt" ) > "$C0/shl.out" 2>&1
( . "$HLS" && hls_scan "$DIR" "$DIR/catalog/suite-hubs.txt" ) > "$C0/hls.out" 2>&1
[ -s "$C0/hls.out" ] && cmp -s "$C0/shl.out" "$C0/hls.out" && ok \
  || bad "C0: hls_scan over this checkout differs from shl_scan ($(wc -l < "$C0/hls.out") vs $(wc -l < "$C0/shl.out") rows)"

# ── C1 the hub-load row of the pre-push set catches a new stub of a hub ────
# c1tree <case> <fixture-line> [<excuse-line>] — a scratch tree with
# fast-lints and the scan (scratch_install_closure), a one-hub list, an empty
# allowlist and one fixture suite; then fast-lints --run --set <a set that
# names bin/lib/hub-load-scan.sh>. Leaves rc in $T/<case>/rc, the log in out.txt.
c1tree() {
  local d="$T/$1" tr="$T/$1/tree"
  mkdir -p "$tr/catalog" "$tr/tests/fixtures" "$d/set"
  ( cd "$DIR" && scratch_install_closure bin/fast-lints.sh "$tr" && scratch_install_closure bin/lib/hub-load-scan.sh "$tr" ) >/dev/null \
    || { bad "C1 $1: scratch_install_closure failed"; return; }
  printf 'bin/agent-call.sh\n' > "$tr/catalog/suite-hubs.txt"
  printf '# none\n' > "$tr/tests/fixtures/suite-hub-allowlist.txt"
  { echo '#!/bin/bash'; [ -n "${3:-}" ] && echo "$3"; echo "$2"; } > "$tr/tests/new-fixture.bh-1-test.sh"
  printf 'bin/lib/hub-load-scan.sh\n' > "$d/set/hub-load-scan.txt"
  HARNESS_TEST_SANDBOX=1 bash "$tr/bin/fast-lints.sh" --run --set "$d/set" --out "$d/fl" > "$d/out.txt" 2>&1; echo $? > "$d/rc"
}
STUB='cat > "$H/bin/agent-call.sh" <<'"'"'X'"'"''
c1tree c1a "$STUB"
[ "$(cat "$T/c1a/rc")" = 1 ] && grep -qxF "ratchet: NEW tests/new-fixture.bh-1-test.sh: $STUB" "$T/c1a/out.txt" && ok \
  || bad "C1: a new stub of a hub must be rc 1 with the NEW line (rc $(cat "$T/c1a/rc")): $(cat "$T/c1a/out.txt")"
c1tree c1b "$STUB" '# hub-load: writes a stub of the hub for the fixture'
[ "$(cat "$T/c1b/rc")" = 0 ] && ok || bad "C1: with a '# hub-load:' reason it must be rc 0 (rc $(cat "$T/c1b/rc")): $(cat "$T/c1b/out.txt")"
c1tree c1c "$STUB" '# hub-load: ab'
[ "$(cat "$T/c1c/rc")" = 1 ] && ok || bad "C1: a 2-character reason must not excuse (rc $(cat "$T/c1c/rc"))"
c1tree c1d 'grep x "$H/bin/agent-call.sh"'
[ "$(cat "$T/c1d/rc")" = 0 ] && ok || bad "C1: a pure read of the hub must pass (rc $(cat "$T/c1d/rc")): $(cat "$T/c1d/out.txt")"
c1tree c1e 'cat > "$H/bin/agent-call.sh.bak" <<X'
[ "$(cat "$T/c1e/rc")" = 0 ] && ok || bad "C1: a hub name with a suffix must pass (rc $(cat "$T/c1e/rc")): $(cat "$T/c1e/out.txt")"
# The CLI's one-pass check equals hls_check on the red and the excused tree.
for c in c1a c1b; do
  a=$( . "$HLS" && hls_check "$T/$c/tree" "$T/$c/tree/catalog/suite-hubs.txt" "$T/$c/tree/tests/fixtures/suite-hub-allowlist.txt"; echo "rc=$?")
  b=$( . "$HLS" && hls_fast_check "$T/$c/tree" "$T/$c/tree/catalog/suite-hubs.txt" "$T/$c/tree/tests/fixtures/suite-hub-allowlist.txt"; echo "rc=$?")
  [ "$a" = "$b" ] && ok || bad "C0: hls_fast_check differs from hls_check on $c: [$a] vs [$b]"
done

# ── C2 plan-diff-bind names a path the plan does not name ─────────────────
G() { git -C "$1" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "${@:2}"; }
C2="$T/c2/repo"; mkdir -p "$C2"
G "$C2" init -q -b main && echo base > "$C2/README" && G "$C2" add -A && G "$C2" commit -qm base
C2F=$(G "$C2" rev-parse HEAD)
mkdir -p "$C2/.harness/specs/BH-1" "$C2/catalog/x.d"
printf '# BH-1\n\n## Files to touch\n\n- `README`\n' > "$C2/.harness/specs/BH-1/plan.md"
echo row > "$C2/catalog/x.d/bh-1.tsv"; echo more >> "$C2/README"
G "$C2" add -A && G "$C2" commit -qm 'BH-1 work'
bash "$DIR/bin/lib/plan-diff-bind.sh" --base "$C2F" "$C2" > "$T/c2/out.txt" 2>"$T/c2/err.txt"; rc=$?
[ "$rc" = 1 ] && grep -q '^changed-not-planned catalog/x.d/bh-1.tsv' "$T/c2/out.txt" && ok \
  || bad "C2: want rc 1 and 'changed-not-planned catalog/x.d/bh-1.tsv' (rc $rc): $(cat "$T/c2/out.txt" "$T/c2/err.txt")"
grep -q 'README' "$T/c2/out.txt" && bad "C2: a planned path must not be named: $(cat "$T/c2/out.txt")" || ok

# ── C3 the gh-reason-diff row of the pre-push set catches an unreasoned GET ─
# c3repo <case> <line> — a scratch git repo with fast-lints and the check
# (scratch_install_closure), origin/main at the base, and a commit that adds
# bin/x.sh with <line>; then fast-lints --run --set <a set naming the check>.
c3repo() {
  local d="$T/$1" r="$T/$1/repo"
  mkdir -p "$r" "$d/set"
  ( cd "$DIR" && scratch_install_closure bin/fast-lints.sh "$r" && scratch_install_closure bin/lib/gh-reason-diff.sh "$r" ) >/dev/null \
    || { bad "C3 $1: scratch_install_closure failed"; return; }
  G "$r" init -q -b main && G "$r" add -A && G "$r" commit -qm base && G "$r" update-ref refs/remotes/origin/main HEAD
  printf '#!/bin/bash\n# x\n%s\n' "$2" > "$r/bin/x.sh"
  G "$r" add -A && G "$r" commit -qm 'add x'
  printf 'bin/lib/gh-reason-diff.sh\n' > "$d/set/gh-reason-diff.txt"
  # The check skips itself in a merge queue batch (grd_skip_reason), and CI runs
  # this suite in one: the case sets both variables empty, so it always judges.
  GITHUB_HEAD_REF='' GITHUB_EVENT_NAME='' HARNESS_TEST_SANDBOX=1 bash "$r/bin/fast-lints.sh" --run --set "$d/set" --out "$d/fl" > "$d/out.txt" 2>&1; echo $? > "$d/rc"
}
c3repo c3a 'gh_rest GET "repos/o/r/pulls/1" > f'
[ "$(cat "$T/c3a/rc")" = 1 ] && grep -qF 'bin/x.sh:3' "$T/c3a/out.txt" && ok \
  || bad "C3: an added unreasoned GET must be rc 1 naming bin/x.sh:3 (rc $(cat "$T/c3a/rc")): $(cat "$T/c3a/out.txt")"
c3repo c3b 'GH_REASON="probe the PR" gh_rest GET "repos/o/r/pulls/1" > f'
[ "$(cat "$T/c3b/rc")" = 0 ] && ok || bad "C3: with GH_REASON= it must be rc 0 (rc $(cat "$T/c3b/rc")): $(cat "$T/c3b/out.txt")"

# ── R1 the two prompt rules ───────────────────────────────────────────────
D75=$(ls "$DIR"/prompts/build-discipline.d/1160-*.md 2>/dev/null | head -1)
# The fragment only: tests/render-split-md.bh-10696-test.sh (M1) pins the render
# to its fragments, and a read of the render here would put this whole suite in
# the selection of every prompt change (test-impact-always-cut R4, Z2_MAX).
[ -n "$D75" ] && grep -qF 'D75' "$D75" && grep -qF 'hub-load' "$D75" && grep -qF 'Files to touch' "$D75" && ok \
  || bad "R1: ${D75:-the D75 fragment} must hold D75, hub-load and Files to touch"
grep -qF 'Files to touch' "$DIR/prompts/fix-round.d/plan-paths.md" && grep -qF 'TEST-CHANGE:' "$DIR/prompts/fix-round.d/plan-paths.md" && ok \
  || bad "R1: prompts/fix-round.d/plan-paths.md must hold 'Files to touch' and 'TEST-CHANGE:'"

echo "prepush-rounds (BH-11803): $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
