# shellcheck shell=bash
# bin/blocked-resolver.d/bh-10756-fixround-fastlints.sh — BH-10756: a fix round
# runs the pre-push fast lints on the head it pushes, and a red set refuses the
# push. A could-not-run of a REQUIRED component refuses the push too. A
# resolver fragment: bin/blocked-resolver.sh sources it, never run.
#
# WHY. Fix rounds pushed heads that CI then failed on a lint step the round
# could have caught: #9477, #9569, #9920, and the second red runs of #9526 and
# #9917. The round's bin/ci-local.sh skips CI's "fast always-lints" step
# (catalog/ci-local-skip.d/bh-6897.tsv), and the BH-10018 pack covers only the
# rules pack of that step, not its fast always-suites. And a pack that could not
# run refused nothing: nothing judged plan-diff-bind, and the head was pushed
# (the #10028 review, NOTE 1).
#
# THE STEP. frfl_verify_lines runs, from the worktree, the pre-push gate's own
# fast-lints call (bin/prepush-gate.sh default_table):
#   bin/fast-lints.sh --run --set catalog/prepush-fast-lints.d --out <od>/run
# With --set no durations file is read (BH-10014), so no CI fetch comes first.
# It runs right after the BH-10018 pack, under its own bound FRFL_BUDGET_S
# (registry knob, fallback 300 s), capped by the verify budget left (BH-9906),
# with TMPDIR a fresh per-round directory, removed after.
#
# frfl_verify_lines <wt> <out-dir> [left-s] [verify-out]
#   Prints `== fast-lints ==`, then ONE exit line:
#     FAST_LINTS_EXIT: 1                              red: <out-dir>/findings.txt
#                                                     (at most 40 lines printed)
#     FAST_LINTS_EXIT: 0                              clean
#     FAST_LINTS_EXIT: could-not-run (rc <n>, <s>s)   rc 2 (set or suite
#                                                     missing), 124 (timeout),
#                                                     any other rc
#     FAST_LINTS_EXIT: skipped (<why>)                no bin/fast-lints.sh or no
#                                                     set (every product repo),
#                                                     or FRFL_BUDGET_S=0
#   Then, when [verify-out] is given, frfl_required_refuse on it. The driver's
#   verify regex reads `FAST_LINTS_EXIT: [1-9]` and `REQUIRED_COULD_NOT_RUN: `
#   as red (vrc=1): the push is refused. Both are this branch's red for the
#   baseline (brlad_vb_rescore) and an earlier red for the verify tail
#   (brvb_tail_skip). Always returns 0.
#
# frfl_required_refuse <verify-out>
#   FRFL_REQUIRED (registry knob, fallback rules-pack,fast-lints) lists the ids,
#   split on commas and spaces: rules-pack -> RULES_PACK_EXIT, fast-lints ->
#   FAST_LINTS_EXIT. An unknown id prints `REQUIRED_NOTE: unknown id <id>
#   ignored`. For each known id whose exit line STARTS `<WORD>_EXIT:
#   could-not-run`, prints `REQUIRED_COULD_NOT_RUN: <id> (<exit line>)` and one
#   "not pushed" say line. Prints to stdout, never appends to <verify-out>: the
#   driver's `{ } > "$out"` holds that file open at its own offset, so an append
#   would be written over. rc 0 when it printed a refusal, else 1. skipped, 0, 1
#   and a missing line never refuse. Empty knob = the BH-10018 behavior.
#
# frfl_brief <out-dir> — the next round's brief text, or nothing. The driver
#   reaches it through frpk_round_brief (bh-10018-fixround-pack.sh), so the
#   driver gains one line only (the tests/br-driver-unjoin.bh-8626-test.sh cap).
#
# Knobs: catalog/lanes.d/blocked-resolver.knobs.d/FRFL_BUDGET_S.json,
#        catalog/lanes.d/blocked-resolver.knobs.d/FRFL_REQUIRED.json.
# Test: tests/fixround-fastlints.bh-10756-test.sh.

frfl_verify_lines() {
  local wt="${1:-}" od="${2:-}" left="${3:-}" vout="${4:-}" b="${FRFL_BUDGET_S:-300}" rc=0 t0 s tmp n   # 300: fallback of the FRFL_BUDGET_S registry knob
  echo "== fast-lints =="
  case "$b" in ''|*[!0-9]*) b=300 ;; esac
  if [ "$b" = 0 ]; then
    [ -n "$od" ] && rm -rf -- "${od:?}"   # no stale findings from an older red round in the next brief
    echo "FAST_LINTS_EXIT: skipped (FRFL_BUDGET_S=0)"
  elif [ -z "$wt" ] || [ ! -x "$wt/bin/fast-lints.sh" ] || ! compgen -G "$wt/catalog/prepush-fast-lints.d/*.txt" >/dev/null; then
    [ -n "$od" ] && rm -rf -- "${od:?}"
    echo "FAST_LINTS_EXIT: skipped (no pre-push fast-lints set in this repo)"
  elif [ -z "$od" ] || ! { rm -rf -- "${od:?}"; mkdir -p "$od/tmp" 2>/dev/null; }; then
    echo "FAST_LINTS_EXIT: could-not-run (no output dir)"
  else
    case "$left" in ''|*[!0-9]*) ;; *) [ "$left" -lt "$b" ] && b="$left" ;; esac
    [ "$b" -ge 1 ] || b=1   # a 0 would turn timeout off
    tmp="$od/tmp"
    t0=$(date +%s)
    ( cd "$wt" && TMPDIR="$tmp" HARNESS_TEST_SANDBOX=1 timeout -k 30 "$b" bin/fast-lints.sh --run \
        --set catalog/prepush-fast-lints.d --out "$od/run" ) > "$od/stdout" 2> "$od/stderr"; rc=$?
    s=$(( $(date +%s) - t0 ))
    rm -rf -- "${tmp:?}" 2>/dev/null
    if [ "$rc" = 1 ]; then
      { grep -E '^fast-lints: done .* rc=[1-9][0-9]* ' "$od/stdout"; cat "$od/stderr"; } 2>/dev/null | head -200 > "$od/findings.txt"
      head -40 "$od/findings.txt"
      echo "FAST_LINTS_EXIT: 1"
      n=$(grep -cE '^fast-lints: done .* rc=[1-9]' "$od/stdout" 2>/dev/null)
      # p, rkey, reason, out are br_fix_round's locals.
      declare -F say >/dev/null 2>&1 && say "${p:-}/${rkey:-} [${reason:-}]: the pre-push fast lints are red on the round's head (${n:-0} suite(s), see ${out:-$od}) — not pushed"
    else
      rm -f "$od/findings.txt"
      if [ "$rc" = 0 ]; then echo "FAST_LINTS_EXIT: 0"
      else
        tail -n 3 "$od/stdout" 2>/dev/null
        echo "FAST_LINTS_EXIT: could-not-run (rc $rc, ${s}s)"
        declare -F say >/dev/null 2>&1 && say "FIXROUND-FASTLINTS-COULD-NOT-RUN wt=${wt##*/} rc=$rc ${s}s bound=${b}s (BH-10756)"
      fi
    fi
  fi
  [ -n "$vout" ] && frfl_required_refuse "$vout"
  return 0
}

frfl_required_refuse() {
  local vout="${1:-}" req="${FRFL_REQUIRED-rules-pack,fast-lints}" id word line hit=1   # fallback of the FRFL_REQUIRED registry knob
  for id in ${req//,/ }; do
    case "$id" in
      rules-pack) word=RULES_PACK ;;
      fast-lints) word=FAST_LINTS ;;
      *) echo "REQUIRED_NOTE: unknown id $id ignored"; continue ;;
    esac
    line=$(grep -m1 "^${word}_EXIT: could-not-run" "$vout" 2>/dev/null) || continue
    echo "REQUIRED_COULD_NOT_RUN: $id ($line)"
    declare -F say >/dev/null 2>&1 && say "${p:-}/${rkey:-} [${reason:-}]: $id could not run on the round's head and FRFL_REQUIRED names it ($line) — not pushed"
    hit=0
  done
  return "$hit"
}

frfl_brief() {
  [ -s "${1:-}/findings.txt" ] || return 0
  printf '\n\nTHE PRE-PUSH FAST LINTS WERE RED ON THE LAST ROUND (bin/fast-lints.sh, the fast always-suites CI'"'"'s lint job runs). The harness runs them again after you and will not push while they are red. Reproduce them with `HARNESS_TEST_SANDBOX=1 bin/fast-lints.sh --run --set catalog/prepush-fast-lints.d`. Fix what each red suite names:\n%s' "$(head -40 "$1/findings.txt")"
}
