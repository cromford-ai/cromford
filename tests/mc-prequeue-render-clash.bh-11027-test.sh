#!/bin/bash
# tests/mc-prequeue-render-clash.bh-11027-test.sh — BH-11027 item 2: THE MERGE
# CONDUCTOR NEVER PUTS A RENDER/FRAGMENT PAIR IN ONE MERGIFY BATCH. pq_gate
# asks pq_clash (bin/lib/mc-prequeue.d/render-clash.sh) for a READY head: when
# it changes a render and a queued PR changes that render's fragment dir (or
# the same render), or the other way round, the head holds (stays READY, never
# solo) and proceeds into the next batch once the queued PR has merged.
#
#   K1  queued #80 changes config/pipeline-health.d/0500-x.txt, head #77
#       changes bin/pipeline-health.sh -> hold, the why names #80, one
#       PREQUEUE_RENDER_CLASH line (with=#80 render=bin/pipeline-health.sh via=queued)
#   K1b the same call again -> hold, still one line; the head's files are read once
#   K2  the reverse (head changes the fragment, #80 the render) -> hold
#   K3  #80 merged (no longer queued) -> proceed: B goes into the next batch
#   K4  both change only fragments of the same render -> proceed
#   K5  the head touches no render -> proceed, the queued list is never read
#   K6  a different render (rules/CLAUDE.md vs pipeline-health fragments) -> proceed
#   K7  knob MC_PREQUEUE_RENDER_CLASH=0 -> proceed, no GitHub read at all
#   K8  a non-Mergify project -> proceed, no read
#   K9  the queued list cannot be read -> hold, one `unread` line
#   K10 #80 not yet labelled but it passed the check this window (its claim)
#       -> hold via=claim; with MC_PREQUEUE_RENDER_CLASH_CLAIM_S=0 -> proceed
#   K11 #80 carries merge-queue-paused -> proceed
#   K12 a markdown render (prompts/build-discipline.md vs its .d/) -> hold
#   K13 both change the same render -> hold
#   K14 a project whose clone has no render -> proceed, no read
#
# The real bin/lib/mc-prequeue.sh and its hook dir are sourced in a subshell
# per case, the gate off (MC_PREQUEUE_GATE=0, no fallback) so only the hooks
# run; gh_rest is a local fake that serves fixture files and records each call.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mc-prequeue-render-clash.bh-11027-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-prequeue-render-clash: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
LIB="$DIR/bin/lib/mc-prequeue.sh"
[ -r "$LIB" ] || { bad "setup: bin/lib/mc-prequeue.sh is missing"; exit 1; }
[ -r "$DIR/bin/lib/mc-prequeue.d/render-clash.sh" ] || bad "setup: bin/lib/mc-prequeue.d/render-clash.sh is missing"

SLUG=example-org/demo-os
HB=$(printf 'b%.0s' $(seq 40))
HA=$(printf 'a%.0s' $(seq 40))

# The project clone: two registry rows and the rules render.
SRC="$T/src"
mkdir -p "$SRC/catalog/splits.d" "$SRC/config/pipeline-health.d" "$SRC/prompts/build-discipline.d" "$SRC/rules/topics" "$SRC/bin"
printf '# registry\n# <render> TAB <dir>/ TAB <mode>\nbin/pipeline-health.sh\tconfig/pipeline-health.d/\t755\n' > "$SRC/catalog/splits.d/a.tsv"
printf 'prompts/build-discipline.md\tprompts/build-discipline.d/\t644\tmd\n' > "$SRC/catalog/splits.d/b.tsv"
echo x > "$SRC/config/pipeline-health.d/0500-x.txt"; echo x > "$SRC/bin/pipeline-health.sh"
echo x > "$SRC/prompts/build-discipline.d/10-a.md"; echo x > "$SRC/prompts/build-discipline.md"
echo x > "$SRC/rules/topics/01.md"; echo x > "$SRC/rules/CLAUDE.md"
git -C "$SRC" init -q -b main && git -C "$SRC" -c user.email=t@t -c user.name=t add -A \
  && git -C "$SRC" -c user.email=t@t -c user.name=t commit -qm init || bad "setup: fixture repo"
M=$(git -C "$SRC" rev-parse HEAD)
# A project with no render at all.
BARE="$T/bare"; mkdir -p "$BARE"; echo x > "$BARE/README"
git -C "$BARE" init -q -b main && git -C "$BARE" -c user.email=t@t -c user.name=t add -A \
  && git -C "$BARE" -c user.email=t@t -c user.name=t commit -qm init || bad "setup: bare repo"

setup() {
  C="$T/$1"; FX="$C/fx"; MCD="$C/state/merge-conductor"
  mkdir -p "$MCD" "$FX" "$C/repos"
  git clone -q "${2:-$SRC}" "$C/repos/demo" || bad "setup: clone"
  : > "$FX/log"; : > "$FX/calls"; : > "$FX/attempts"
  echo '[]' > "$FX/queued.json"
}
# files <num> <path...> — the PR's changed files.
files() { local n="$1"; shift; printf '%s\n' "$@" | jq -R . | jq -s 'map({filename: .})' > "$FX/files.$n"; }
# queue <num> [label...] — a queued PR in the issues list (merge-queue label + extras).
queue() {
  local n="$1"; shift
  jq --argjson n "$n" --arg ex "$*" '. + [{number: $n, updated_at: "2026-11-30T10:00:00Z", pull_request: {},
    labels: ([{name: "merge-queue"}] + ($ex | split(" ") | map(select(. != "")) | map({name: .})))}]' \
    "$FX/queued.json" > "$FX/q.tmp" && mv "$FX/q.tmp" "$FX/queued.json"
}
gate() { # gate <num> <head> [KNOB=v...]
  local num="$1" hd="$2" kv; shift 2
  rm -f "$FX"/knob.*
  for kv in MC_PREQUEUE_GATE=0 MC_PREQUEUE_FALLBACK=0 MC_PREQUEUE_CALL_BUDGET_S=0 "$@"; do echo "${kv#*=}" > "$FX/knob.${kv%%=*}"; done
  (
    set +u
    export MC_STATE_DIR="$MCD" MC_REPOS="$C/repos" P=demo PROVIDER="${PROV:-mergify}" MERGES=1 ACTIONS=1
    unset MC_TICK_ID MC_TICK_DIR HARNESS_REPO MC_MAIN_RED_LABEL MC_H
    lane_knob() { [ -f "$FX/knob.$2" ] && cat "$FX/knob.$2"; return 0; }
    mc_log() { printf '%s\n' "$*" >> "$FX/log"; }
    mc_attempt_has() { grep -qxF "$1" "$FX/attempts"; }
    mc_attempt_put() { printf '%s\n' "$1" >> "$FX/attempts"; }
    mc_rest_var() { local __v="$1" __o __rc=0; shift; __o=$("$@") || __rc=$?; printf -v "$__v" '%s' "$__o"; return "$__rc"; }
    gh_rest() {
      printf '%s\n' "$2" >> "$FX/calls"
      case "$2" in
        "repos/$SLUG/commits/main") printf '{"sha":"%s"}' "$M" ;;
        "repos/$SLUG/issues") [ -e "$FX/issuesfail" ] && return 44; cat "$FX/queued.json" ;;
        "repos/$SLUG/pulls/"*"/files") local n="${2#repos/$SLUG/pulls/}"; n="${n%/files}"
          [ -f "$FX/files.$n" ] && cat "$FX/files.$n" || echo '[]' ;;
        *) return 44 ;;
      esac
    }
    gh() { return 0; }
    . "$LIB" >/dev/null 2>&1 || exit 97
    pq_restamp() { echo none; }
    pq_mignum_wanted() { return 1; }
    pq_fastlint_wanted() { return 1; }
    pq_hotfix_skip() { return 1; }
    pq_gate "$SLUG" "$num" "https://github.com/$SLUG/pull/$num" "$hd" main >/dev/null
    printf '%s|%s\n' "$PQ_VERDICT" "$PQ_WHY"
  )
}
lines() { grep -c 'PREQUEUE_RENDER_CLASH' "$FX/log" 2>/dev/null || true; }
calls() { grep -c "${1:-.}" "$FX/calls" 2>/dev/null || true; }

# K1 — the acceptance case: queued #80 changes the fragment, head #77 the render.
setup k1; queue 80; files 80 config/pipeline-health.d/0500-x.txt; files 77 bin/pipeline-health.sh
OUT=$(gate 77 "$HB")
case "$OUT" in hold\|*"#80"*bin/pipeline-health.sh*) ok "K1 render vs queued fragments: hold, the why names #80 and the render" ;; *) bad "K1 want hold naming #80, got '$OUT'" ;; esac
[ "$(lines)" = 1 ] && grep -q "$SLUG#77 PREQUEUE_RENDER_CLASH hold head=${HB:0:12} with=#80 render=bin/pipeline-health.sh via=queued" "$FX/log" \
  && ok "K1 one PREQUEUE_RENDER_CLASH hold line" || bad "K1 log: '$(cat "$FX/log")'"
case "$OUT" in *solo*) bad "K1 the hold must not route to solo: '$OUT'" ;; *"next batch"*) ok "K1 the why says next batch, not solo" ;; *) bad "K1 why: '$OUT'" ;; esac
# K1b — asked again: still hold, one line, the head's files read once.
OUT=$(gate 77 "$HB")
case "$OUT" in hold\|*) ok "K1b hold again" ;; *) bad "K1b want hold, got '$OUT'" ;; esac
[ "$(lines)" = 1 ] && ok "K1b still one line per (PR, head, partner)" || bad "K1b lines $(lines)"
[ "$(calls "pulls/77/files")" = 1 ] && [ "$(calls "pulls/80/files")" = 1 ] && ok "K1b each PR's files read once (cached)" \
  || bad "K1b file reads: 77=$(calls pulls/77/files) 80=$(calls pulls/80/files)"

# K2 — the reverse.
setup k2; queue 80; files 80 bin/pipeline-health.sh; files 77 config/pipeline-health.d/0500-x.txt
OUT=$(gate 77 "$HB")
case "$OUT" in hold\|*"#80"*) ok "K2 fragments vs queued render: hold" ;; *) bad "K2 want hold, got '$OUT'" ;; esac

# K3 — #80 merged: no longer in the queued list -> proceed (the next batch).
setup k3; queue 80; files 80 config/pipeline-health.d/0500-x.txt; files 77 bin/pipeline-health.sh
OUT=$(gate 77 "$HB"); case "$OUT" in hold\|*) ok "K3 hold while #80 is queued" ;; *) bad "K3 want hold first, got '$OUT'" ;; esac
echo '[]' > "$FX/queued.json"
OUT=$(gate 77 "$HB" MC_PREQUEUE_RENDER_CLASH_CLAIM_S=0)
case "$OUT" in proceed\|*) ok "K3 #80 merged: proceed" ;; *) bad "K3 want proceed, got '$OUT'" ;; esac

# K4 — both only fragments: no clash.
setup k4; queue 80; files 80 config/pipeline-health.d/0500-x.txt; files 77 config/pipeline-health.d/0600-y.txt
OUT=$(gate 77 "$HB")
case "$OUT" in proceed\|*) ok "K4 fragments vs fragments: proceed" ;; *) bad "K4 want proceed, got '$OUT'" ;; esac
[ "$(lines)" = 0 ] && ok "K4 no line" || bad "K4 lines $(lines)"

# K5 — no render touched: proceed, no queued read.
setup k5; queue 80; files 80 config/pipeline-health.d/0500-x.txt; files 77 bin/other.sh
OUT=$(gate 77 "$HB")
case "$OUT" in proceed\|*) ok "K5 no render: proceed" ;; *) bad "K5 want proceed, got '$OUT'" ;; esac
[ "$(calls "/issues")" = 0 ] && ok "K5 the queued list is not read" || bad "K5 issues reads $(calls /issues)"

# K6 — a different render.
setup k6; queue 80; files 80 config/pipeline-health.d/0500-x.txt; files 77 rules/CLAUDE.md
OUT=$(gate 77 "$HB")
case "$OUT" in proceed\|*) ok "K6 another render: proceed" ;; *) bad "K6 want proceed, got '$OUT'" ;; esac

# K7 — knob 0.
setup k7; queue 80; files 80 config/pipeline-health.d/0500-x.txt; files 77 bin/pipeline-health.sh
OUT=$(gate 77 "$HB" MC_PREQUEUE_RENDER_CLASH=0)
case "$OUT" in proceed\|*) ok "K7 knob 0: proceed" ;; *) bad "K7 want proceed, got '$OUT'" ;; esac
[ "$(calls)" = 0 ] && [ "$(lines)" = 0 ] && ok "K7 knob 0: no GitHub read, no line" || bad "K7 calls '$(cat "$FX/calls")' lines $(lines)"

# K8 — not a Mergify project.
setup k8; queue 80; files 80 config/pipeline-health.d/0500-x.txt; files 77 bin/pipeline-health.sh
OUT=$(PROV=github gate 77 "$HB")
case "$OUT" in proceed\|*) ok "K8 non-Mergify: proceed" ;; *) bad "K8 want proceed, got '$OUT'" ;; esac
[ "$(calls)" = 0 ] && ok "K8 no read" || bad "K8 calls '$(cat "$FX/calls")'"

# K9 — the queued list cannot be read: hold, one unread line.
setup k9; files 77 bin/pipeline-health.sh; touch "$FX/issuesfail"
OUT=$(gate 77 "$HB")
case "$OUT" in hold\|*"could not read"*) ok "K9 unread: hold" ;; *) bad "K9 want hold, got '$OUT'" ;; esac
OUT=$(gate 77 "$HB")
[ "$(grep -c 'PREQUEUE_RENDER_CLASH unread' "$FX/log")" = 1 ] && ok "K9 one unread line per head" || bad "K9 log '$(cat "$FX/log")'"

# K10 — a claim from this window counts as queued.
setup k10; files 80 config/pipeline-health.d/0500-x.txt; files 77 bin/pipeline-health.sh
OUT=$(gate 80 "$HA"); case "$OUT" in proceed\|*) ok "K10 #80 proceeds first (nothing queued)" ;; *) bad "K10 #80 want proceed, got '$OUT'" ;; esac
[ -f "$MCD/prequeue/render-clash/claims/${SLUG//\//_}_80" ] && ok "K10 #80 wrote its claim" || bad "K10 no claim file"
OUT=$(gate 77 "$HB")
case "$OUT" in hold\|*"#80 (claim)"*) ok "K10 #77 holds on #80's claim" ;; *) bad "K10 want hold via claim, got '$OUT'" ;; esac
grep -q 'with=#80 render=bin/pipeline-health.sh via=claim' "$FX/log" && ok "K10 the line says via=claim" || bad "K10 log '$(cat "$FX/log")'"
OUT=$(gate 77 "$HB" MC_PREQUEUE_RENDER_CLASH_CLAIM_S=0)
case "$OUT" in proceed\|*) ok "K10 claim window 0: proceed" ;; *) bad "K10 claim 0: want proceed, got '$OUT'" ;; esac

# K11 — a paused queued PR does not count.
setup k11; queue 80 merge-queue-paused; files 80 config/pipeline-health.d/0500-x.txt; files 77 bin/pipeline-health.sh
OUT=$(gate 77 "$HB")
case "$OUT" in proceed\|*) ok "K11 paused #80: proceed" ;; *) bad "K11 want proceed, got '$OUT'" ;; esac

# K12 — a markdown render.
setup k12; queue 80; files 80 prompts/build-discipline.d/10-a.md; files 77 prompts/build-discipline.md
OUT=$(gate 77 "$HB")
case "$OUT" in hold\|*prompts/build-discipline.md*) ok "K12 markdown render vs its fragments: hold" ;; *) bad "K12 want hold, got '$OUT'" ;; esac

# K13 — both change the same render.
setup k13; queue 80; files 80 bin/pipeline-health.sh config/pipeline-health.d/0500-x.txt; files 77 bin/pipeline-health.sh config/pipeline-health.d/0600-y.txt
OUT=$(gate 77 "$HB")
case "$OUT" in hold\|*) ok "K13 the same render on both: hold" ;; *) bad "K13 want hold, got '$OUT'" ;; esac

# K14 — a project with no render: no read.
setup k14 "$BARE"; queue 80; files 80 config/pipeline-health.d/0500-x.txt; files 77 bin/pipeline-health.sh
OUT=$(gate 77 "$HB")
case "$OUT" in proceed\|*) ok "K14 no render in the project: proceed" ;; *) bad "K14 want proceed, got '$OUT'" ;; esac
[ "$(calls)" = 0 ] && ok "K14 no read" || bad "K14 calls '$(cat "$FX/calls")'"

echo "mc-prequeue-render-clash: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
