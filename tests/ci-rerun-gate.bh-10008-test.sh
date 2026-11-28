#!/bin/bash
# tests/ci-rerun-gate.bh-10008-test.sh — BH-10008: the fleet never re-runs a
# failed workflow run on the same head when the failure is deterministic, and
# re-runs an infra failure at most once per (run, head).
#
#   THE INCIDENT (CI audit 2026-11-10..24). PR #8979 run 42860361609 was
#   re-run 31 times on head aafe51ff, red every time on the fast always-lints
#   step. 185 extra attempts on cromford, 0 went green; 31 on
#   project-2 and 12 on project-3, all red again.
#
# Cases (fixtures are raw GitHub jobs JSON):
#   R1  lint / rules step failed (the #8979 shape)          -> deterministic
#   R2  a test step failed (app repo shape)                  -> deterministic
#   R3  typecheck and build steps failed                     -> deterministic
#   R4  only `infra:` steps failed (BH-2165 names)           -> infra
#   R5  Set up job / Initialize containers / checkout failed -> infra
#   R6  a timed_out job, a cancelled job                     -> infra
#   R7  a failed job with no failed step; no failed job      -> infra
#   R8  an infra step AND a lint step failed                 -> deterministic
#   R9  run_attempt 2 (already re-run)                       -> once
#   R10 truncated list, not JSON, a run on another head      -> refused
#   R11 crg_check end to end: infra allowed once, the second ask refused,
#       deterministic refused with a log line, a 403 jobs read refused
#   R29 br_rerun_ci calls the fragment's br_rerun_one once per run; its rc 2
#       sets u (rc 2), rc 1 skips, rc 0 counts a dispatch.
#   R12 blocked-resolver br_rerun_ci: a deterministic red sends no POST, rc 1,
#       and says why; an infra red sends one POST
#   R13 conductor mc_red_rerun: a deterministic red sends no rerun and spends
#       the rung at once (RED_TWICE); an infra red sends one rerun
#   R14 a step the rule cannot place, and a jobs read that does not answer,
#       are class unknown: ONE re-run like infra, then stop
#   R15 an allowed re-run waits the delay plus spread after the run ended:
#       rc 2 (wait), nothing claimed; the resolver spends nothing (rc 2)
#   R16 a known flake is re-run only with the caller's explicit
#       known-flake:<names> permission, and the log names it
#   R17 the record line carries repo, run, head, caller, class, attempt, reason
#   R18 one layer: a run another layer already re-ran (attempt 2) is refused
#       by every gated lane
#   R19 a POST that fails after the claim gives the claim back (resolver and
#       ladder): the next ask may re-run; the resolver spends nothing (rc 2)
#   R20 one shared fallback: a run the resolver claimed is refused to the
#       conductor, and the reverse
#   R21 mc_flake_kick: a cancelled run gets one full re-run; a run another
#       layer re-ran gets none and the rung moves
#   R22 mc_flake_rerun: a test red the flake ledger names gets one re-run,
#       logged as known-flake; the same red with no ledger entry gets none
#   R23 stranded: a run re-run once that failed on infra again alerts
#   R24 the emergency switch: ci_rerun_gate.mode.<repo>=off allows a
#       deterministic red once (class gate-off)
#   R25 retention: a once line older than CRG_ONCE_KEEP_DAYS is dropped
#   R26 a startup_failure run with 0 jobs (project-6: 245 extra attempts, up to
#       50 per run): infra "no job failed", ONE re-run, the next ask refused
#       (the once-claim; a 0-job run carries no run_attempt)
#   R27 a failed step that unpacks or downloads an earlier job's artifact
#       (project-6 run 44899429399, "Unpack the build"): class artifact, ZERO
#       re-runs, the reason says the artifact is gone; "Restore cache" stays infra
#   R28 parallel conductor workers share one $$: distinct runs claimed at once
#       all land in the once file; one run claimed at once is won exactly once
# Run from anywhere; exit 0 = all pass.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "ci-rerun-gate.bh-10008-test: SKIPPED — jq is not installed"; exit 0; }

GATE="$DIR/bin/lib/mc/rerun-gate.sh"
[ -r "$GATE" ] || { echo "FAIL: $GATE is missing"; exit 1; }
# shellcheck source=bin/lib/mc/rerun-gate.sh
. "$GATE" || { echo "FAIL: $GATE did not source"; exit 1; }

HEAD=aafe51ff0000000000000000000000000000beef
OTHER=1111111100000000000000000000000000000000

# job <name> <conclusion> <step:conclusion>... -> one job object
job() {
  local n="$1" c="$2" s steps="[]"; shift 2
  for s in "$@"; do
    steps=$(jq -c --arg n "${s%:*}" --arg c "${s##*:}" '. + [{name: $n, conclusion: $c}]' <<<"$steps")
  done
  jq -nc --arg n "$n" --arg c "$c" --arg h "${JOB_HEAD:-$HEAD}" --argjson a "${JOB_ATT:-1}" --argjson s "$steps" \
    '{name: $n, conclusion: $c, head_sha: $h, run_attempt: $a, steps: $s}'
}
# jobs <file> <job-json>... -> a jobs list
jobs() {
  local f="$1"; shift
  printf '%s\n' "$@" | jq -s -c '{total_count: length, jobs: .}' > "$f"
}
class_of() { crg_classify "$1" "$HEAD" | cut -f1; }
why_of() { crg_classify "$1" "$HEAD" | cut -f3; }
expect() { # expect <case> <file> <class>
  local got; got=$(class_of "$2")
  [ "$got" = "$3" ] && ok || bad "$1: want $3, got '$got' ($(why_of "$2"))"
}

# R1 the #8979 shape
jobs "$T/r1.json" "$(job 'Syntax + shellcheck + config integrity' failure 'infra: apt-get install:success' 'fast always-lints (BH-3860):failure')" \
  "$(job 'Test determinism lint' success)" "$(job 'Tests, traced' skipped)"
expect R1 "$T/r1.json" deterministic
why_of "$T/r1.json" | grep -q 'fast always-lints' && ok || bad "R1: the reason must name the failed step"

# R2 a test step
jobs "$T/r2.json" "$(job unit failure 'Set up job:success' 'Run actions/checkout@v4:success' 'Run unit tests:failure')"
expect R2 "$T/r2.json" deterministic

# R3 typecheck and build
jobs "$T/r3.json" "$(job typecheck failure 'Typecheck:failure')" "$(job build failure 'Build:failure')"
expect R3 "$T/r3.json" deterministic

# R4 infra: steps only
jobs "$T/r4.json" "$(job 'Syntax + shellcheck + config integrity' failure 'infra: apt-get install:failure')"
expect R4 "$T/r4.json" infra

# R5 GitHub's own setup steps
jobs "$T/r5.json" "$(job unit failure 'Set up job:failure')" "$(job e2e failure 'Initialize containers:failure')" \
  "$(job lint failure 'Run actions/checkout@v4:failure')" "$(job deps failure 'Setup Node:failure' 'Restore cache:failure')"
expect R5 "$T/r5.json" infra

# R6 timed out, cancelled
jobs "$T/r6.json" "$(job unit timed_out 'Run unit tests:cancelled')" "$(job e2e cancelled)"
expect R6 "$T/r6.json" infra

# R7 no failed step; no failed job at all
jobs "$T/r7a.json" "$(job unit failure 'Set up job:success')"
expect R7a "$T/r7a.json" infra
jobs "$T/r7b.json" "$(job unit success 'Run unit tests:success')"
expect R7b "$T/r7b.json" infra
why_of "$T/r7b.json" | grep -q 'no job failed' && ok || bad "R7b: the reason must say no job failed"

# R8 mixed: one deterministic step is enough to refuse
jobs "$T/r8.json" "$(job a failure 'infra: apt-get install:failure')" "$(job b failure 'pr-scoped-test-lint:failure')"
expect R8 "$T/r8.json" deterministic

# R9 already re-run
JOB_ATT=2 jobs "$T/r9.json" "$(JOB_ATT=2 job unit failure 'Set up job:failure')"
expect R9 "$T/r9.json" once

# R10 unreadable shapes and another head
printf '{"total_count":3,"jobs":[%s]}' "$(job unit failure 'Set up job:failure')" > "$T/r10a.json"
expect R10a "$T/r10a.json" unknown
printf 'not json' > "$T/r10b.json"
expect R10b "$T/r10b.json" unknown
jobs "$T/r10c.json" "$(JOB_HEAD=$OTHER job unit failure 'Set up job:failure')"
expect R10c "$T/r10c.json" other-head

# ---------------------------------------------------------------------------
# R11 crg_check end to end, through the real gh_rest and a PATH gh stub.
# The stub answers `gh api -i -X GET repos/<slug>/actions/runs/<id>/jobs...`
# from $T/runs/<id>.json, a 403 for run 403, and logs every POST.
# ---------------------------------------------------------------------------
mkdir -p "$T/fakebin" "$T/runs" "$T/h/logs" "$T/h/state"
cp "$T/r4.json" "$T/runs/41.json"; cp "$T/r1.json" "$T/runs/42.json"
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
case "\$*" in
  *"-X POST "*) printf '%s\n' "\$*" >> "$T/posts.txt"
    [ -f "$T/post-fail" ] && { printf 'HTTP/1.1 403 Forbidden\r\n\r\n{"message":"no"}'; exit 1; }
    printf 'HTTP/1.1 201 Created\r\n\r\n{}'; exit 0 ;;
  *"actions/runs/403/jobs"*) printf 'HTTP/1.1 403 Forbidden\r\n\r\n{"message":"nope"}'; exit 1 ;;
  *"-X GET repos/"*"/actions/runs/"*"/jobs"*)
    id=\$(printf '%s' "\$*" | sed -n 's|.*/actions/runs/\([0-9]*\)/jobs.*|\1|p')
    printf 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n'; cat "$T/runs/\$id.json"; exit 0 ;;
  *"actions/runs?head_sha="*) printf 'HTTP/1.1 200 OK\r\n\r\n'; cat "$T/runlist.json"; exit 0 ;;
esac
exit 1
EOF
chmod +x "$T/fakebin/gh"
# shellcheck source=bin/lib/gh-rest.sh
. "$DIR/bin/lib/gh-rest.sh" || { echo "FAIL: gh-rest.sh did not source"; exit 1; }
export PATH="$T/fakebin:$PATH" GH_ETAG=0
HARNESS="$T/h"

crg_check example-org/demo-os 41 "$HEAD" suite && ok || bad "R11: an infra-only run must be allowed ($CRG_CLASS: $CRG_WHY)"
crg_check example-org/demo-os 41 "$HEAD" suite && bad "R11: the second ask for the same (run, head) must be refused" \
  || { [ "$CRG_CLASS" = once ] && ok || bad "R11: the second ask must be class once, got $CRG_CLASS"; }
crg_check example-org/demo-os 42 "$HEAD" suite && bad "R11: a lint red must be refused" \
  || { [ "$CRG_CLASS" = deterministic ] && ok || bad "R11: a lint red must be class deterministic, got $CRG_CLASS"; }
grep -q "refused repo=example-org/demo-os run=42 head=aafe51ff0000 caller=suite class=deterministic attempt=1: .*fast always-lints" "$T/h/logs/ci-rerun-gate.log" \
  && ok || bad "R17: the record must carry repo, run, head, caller, class, attempt and reason (log: $(cat "$T/h/logs/ci-rerun-gate.log"))"
# R14 a jobs read that does not answer is unknown: one re-run, then stop.
crg_check example-org/demo-os 403 "$HEAD" suite && { [ "$CRG_CLASS" = unknown ] && ok || bad "R14: a 403 jobs read must be class unknown, got $CRG_CLASS"; } \
  || bad "R14: an unreadable jobs read is unknown and gets one re-run ($CRG_CLASS: $CRG_WHY)"
crg_check example-org/demo-os 403 "$HEAD" suite && bad "R14: unknown gets ONE re-run, not two" || ok
jobs "$T/runs/44.json" "$(job deploy failure 'Run ./scripts/publish.sh:failure')"
expect R14 "$T/runs/44.json" unknown
crg_check example-org/demo-os 44 "$HEAD" suite && ok || bad "R14: an unclassified step gets one re-run ($CRG_CLASS: $CRG_WHY)"
# R15 not immediate: a run that ended 10 s ago waits; nothing is claimed.
NOW=$(date -u +%s); ENDED=$(date -u -d "@$((NOW - 10))" +%FT%TZ 2>/dev/null || date -u -r "$((NOW - 10))" +%FT%TZ)
jq -c --arg e "$ENDED" '.jobs[0].completed_at = $e' "$T/r5.json" > "$T/runs/45.json"
crg_check example-org/demo-os 45 "$HEAD" suite; rc=$?
[ "$rc" = 2 ] && [ "$CRG_CLASS" = wait ] && ok || bad "R15: a fresh infra red must wait (rc 2, class wait), got rc $rc class $CRG_CLASS"
grep -qxF "example-org/demo-os#45@$HEAD" "$T/h/state/ci-rerun-gate/once.txt" 2>/dev/null && bad "R15: a wait must claim nothing" || ok
CRG_RERUN_DELAY_S=0 CRG_RERUN_SPREAD_S=0 crg_check example-org/demo-os 45 "$HEAD" suite && ok \
  || bad "R15: once due, the infra red is re-run ($CRG_CLASS: $CRG_WHY)"
crg_classify "$T/runs/45.json" "$HEAD" "$((NOW + 400))" 45 | cut -f1 | grep -qx infra && ok \
  || bad "R15: after delay + spread (max 60+119 s) the class is infra again"
# R16 known flakes: only with the explicit permission, and visible.
jobs "$T/runs/46.json" "$(job unit failure 'Run unit tests:failure')"
crg_check example-org/demo-os 46 "$HEAD" suite && bad "R16: a test red with no flake permission must be refused" || ok
crg_check example-org/demo-os 46 "$HEAD" flake "known-flake:queue > drains under load" && ok \
  || bad "R16: a test red the flake ledger names gets one re-run ($CRG_CLASS: $CRG_WHY)"
grep -q "allowed repo=example-org/demo-os run=46 .*class=known-flake .*queue > drains under load" "$T/h/logs/ci-rerun-gate.log" \
  && ok || bad "R16: the known-flake permission must be visible in the record"
# R18 one layer: another layer re-ran run 47 already (attempt 2).
JOB_ATT=2 jobs "$T/runs/47.json" "$(JOB_ATT=2 job unit failure 'Set up job:failure')"
crg_check example-org/demo-os 47 "$HEAD" suite && bad "R18: a run at attempt 2 must not be re-run by any gated lane" \
  || { [ "$CRG_CLASS" = once ] && ok || bad "R18: attempt 2 must be class once, got $CRG_CLASS"; }
crg_check example-org/demo-os 41 "short" suite && bad "R11: a bad head must be refused" || ok

# extract <file> <function> — one top-level function definition, verbatim.
extract() { awk -v f="$2" '$0 ~ "^"f"\\(\\) *\\{" {p=1} p {print} p && /^}/ {exit}' "$1"; }

# ---------------------------------------------------------------------------
# R12 blocked-resolver's rung-1 re-run.
# ---------------------------------------------------------------------------
BR_DEFS=$(extract "$DIR/bin/blocked-resolver.sh" br_failed_runs; extract "$DIR/bin/blocked-resolver.sh" br_rerun_ci)
[ -n "$BR_DEFS" ] && ok || bad "R12: br_rerun_ci not found in bin/blocked-resolver.sh"
eval "$BR_DEFS"
H="$T/h"; mkdir -p "$H/bin/lib/mc"; cp "$GATE" "$H/bin/lib/mc/"
# shellcheck source=bin/blocked-resolver.d/bh-10008-rerun-gate.sh
. "$DIR/bin/blocked-resolver.d/bh-10008-rerun-gate.sh" || bad "R12: the resolver fragment did not source"
say() { printf '%s\n' "$*" >> "$T/br-say.txt"; }
br_failed_runs() { printf '%s\n' $BR_RUNS; }   # the run list read is not under test
: > "$T/posts.txt"; : > "$T/br-say.txt"; BR_RUNS=42; cp "$T/r1.json" "$T/runs/42.json"
br_rerun_ci example-org/demo-os "$HEAD"; rc=$?
[ "$rc" = 1 ] && ok || bad "R12: a deterministic red must be rc 1 (nothing to re-run), got $rc"
[ -s "$T/posts.txt" ] && bad "R12: a deterministic red must send no POST: $(cat "$T/posts.txt")" || ok
grep -q 'run 42 .*not re-run.*fast always-lints' "$T/br-say.txt" && ok || bad "R12: the resolver must say why run 42 was not re-run (said: $(cat "$T/br-say.txt"))"
: > "$T/posts.txt"; BR_RUNS=51; cp "$T/r6.json" "$T/runs/51.json"
br_rerun_ci example-org/demo-os "$HEAD"; rc=$?
[ "$rc" = 0 ] && ok || bad "R12: an infra red must be re-run (rc 0), got $rc"
[ "$(grep -c 'actions/runs/51/rerun-failed-jobs' "$T/posts.txt")" = 1 ] && ok || bad "R12: an infra red must send one POST: $(cat "$T/posts.txt")"
: > "$T/posts.txt"
br_rerun_ci example-org/demo-os "$HEAD"
[ -s "$T/posts.txt" ] && bad "R12: the same (run, head) must never be re-run twice by the resolver" || ok
: > "$T/posts.txt"; BR_RUNS=52; jq -c --arg e "$ENDED" '.jobs[0].completed_at = $e' "$T/r6.json" > "$T/runs/52.json"
br_rerun_ci example-org/demo-os "$HEAD"; rc=$?
[ "$rc" = 2 ] && ok || bad "R15: a re-run not yet due spends nothing in the resolver (rc 2), got $rc"
[ -s "$T/posts.txt" ] && bad "R15: a re-run not yet due sends no POST" || ok

# ---------------------------------------------------------------------------
# R13 the conductor's red ladder.
# ---------------------------------------------------------------------------
MC_DEFS=$(extract "$DIR/bin/lib/mc/classify.sh" mc_red_rung; extract "$DIR/bin/lib/mc/classify.sh" mc_red_rerun)
[ -n "$MC_DEFS" ] && ok || bad "R13: mc_red_rerun not found in bin/lib/mc/classify.sh"
eval "$MC_DEFS"
mc_now() { date -u +%s; }
mc_log() { printf '%s\n' "$*" >> "$T/mc-log.txt"; }
mc_attempt_put() { printf '%s\n' "$1" >> "$T/attempts.txt"; }
mc_rerun_mark() { awk -v k="$1" -v h="$2" '$1=="cirerun" && $2==k && $3==h {print $4; exit}' "$T/attempts.txt" 2>/dev/null; }
mc_rerun_record() { mc_attempt_put "cirerun $1 $2 $(mc_now)"; }
mc_head_still() { return 0; }
flaky_failed_runs() { printf '%s|.github/workflows/ci.yml|CI|%s\n' "$MC_RUN" "$HEAD"; }
gh() { [ "${1:-} ${2:-}" = "run rerun" ] && { printf '%s\n' "$*" >> "$T/mc-reruns.txt"; [ -f "$T/rerun-fail" ] && return 1; return 0; }; command gh "$@"; }
: > "$T/attempts.txt"; : > "$T/mc-reruns.txt"; : > "$T/mc-log.txt"; MC_RUN=61; cp "$T/r2.json" "$T/runs/61.json"
K='example-org/demo-os#11'
mc_red_rerun example-org/demo-os "$K" "$HEAD" && bad "R13: a deterministic red must not report a dispatched rerun" || ok
[ -s "$T/mc-reruns.txt" ] && bad "R13: a deterministic red must send no rerun: $(cat "$T/mc-reruns.txt")" || ok
[ "$(mc_red_rung "$K" "$HEAD")" = 2 ] && ok || bad "R13: a refused rerun must spend the rung at once (rung $(mc_red_rung "$K" "$HEAD"), want 2 = RED_TWICE)"
grep -q 'run 61 .*not re-run.*Run unit tests' "$T/mc-log.txt" && ok || bad "R13: the conductor must log why run 61 was not re-run (log: $(cat "$T/mc-log.txt"))"
: > "$T/attempts.txt"; : > "$T/mc-reruns.txt"; MC_RUN=62; cp "$T/r5.json" "$T/runs/62.json"
mc_red_rerun example-org/demo-os "$K" "$HEAD" && ok || bad "R13: an infra red must be re-run once"
[ "$(grep -c 'run rerun 62 --failed' "$T/mc-reruns.txt")" = 1 ] && ok || bad "R13: an infra red must send one rerun: $(cat "$T/mc-reruns.txt")"

# ---------------------------------------------------------------------------
# R19 a failed POST gives the claim back.
# ---------------------------------------------------------------------------
ONCE="$T/h/state/ci-rerun-gate/once.txt"
: > "$T/posts.txt"; : > "$T/br-say.txt"; BR_RUNS=71; cp "$T/r6.json" "$T/runs/71.json"; : > "$T/post-fail"
br_rerun_ci example-org/demo-os "$HEAD"; rc=$?
[ "$rc" = 2 ] && ok || bad "R19: a refused POST spends nothing in the resolver (rc 2), got $rc"
grep -q "example-org/demo-os#71@$HEAD" "$ONCE" 2>/dev/null && bad "R19: the claim must be given back after a failed POST" || ok
grep -q "released repo=example-org/demo-os run=71 " "$T/h/logs/ci-rerun-gate.log" && ok || bad "R19: the release must be in the record"
rm -f "$T/post-fail"; : > "$T/posts.txt"
br_rerun_ci example-org/demo-os "$HEAD"; rc=$?
[ "$rc" = 0 ] && [ "$(grep -c 'actions/runs/71/rerun-failed-jobs' "$T/posts.txt")" = 1 ] && ok \
  || bad "R19: after the failed POST the next tick re-runs the run once (rc $rc, posts: $(cat "$T/posts.txt"))"
: > "$T/attempts.txt"; : > "$T/mc-reruns.txt"; MC_RUN=72; cp "$T/r6.json" "$T/runs/72.json"; : > "$T/rerun-fail"
mc_red_rerun example-org/demo-os "$K" "$HEAD"
grep -q "example-org/demo-os#72@$HEAD" "$ONCE" 2>/dev/null && bad "R19: the ladder must give the claim back when gh refuses the rerun" || ok
rm -f "$T/rerun-fail"

# R20 one shared fallback across the resolver and the conductor.
: > "$T/posts.txt"; BR_RUNS=73; cp "$T/r6.json" "$T/runs/73.json"
br_rerun_ci example-org/demo-os "$HEAD" >/dev/null
: > "$T/attempts.txt"; : > "$T/mc-reruns.txt"; MC_RUN=73
mc_red_rerun example-org/demo-os "$K" "$HEAD"
[ -s "$T/mc-reruns.txt" ] && bad "R20: a run the resolver re-ran must not be re-run by the conductor: $(cat "$T/mc-reruns.txt")" || ok
: > "$T/attempts.txt"; : > "$T/mc-reruns.txt"; MC_RUN=74; cp "$T/r6.json" "$T/runs/74.json"
mc_red_rerun example-org/demo-os "$K" "$HEAD" >/dev/null
: > "$T/posts.txt"; BR_RUNS=74
br_rerun_ci example-org/demo-os "$HEAD" >/dev/null
[ -s "$T/posts.txt" ] && bad "R20: a run the conductor re-ran must not be re-run by the resolver: $(cat "$T/posts.txt")" || ok

# R29 the driver keeps one call line per run: br_rerun_ci asks the fragment's
# br_rerun_one, and its rc 2 marks the rung retried-next-tick (u=1).
R29_BODY=$(extract "$DIR/bin/blocked-resolver.sh" br_rerun_ci)
grep -q '^    br_rerun_one "$slug" "$id" "$head"$' <<<"$R29_BODY" && ok \
  || bad "R29: br_rerun_ci in bin/blocked-resolver.sh must call br_rerun_one once per run"
grep -q 'gh_rest\|br_rerun_gate\|crg_release' <<<"$R29_BODY" \
  && bad "R29: the per-run gate and dispatch belong in bin/blocked-resolver.d/bh-10008-rerun-gate.sh, not the driver" || ok
br_rerun_one() { printf '%s\n' "$2" >> "$T/one.txt"; return "$R29_RC"; }
: > "$T/one.txt"; BR_RUNS="91 92"
R29_RC=2; br_rerun_ci example-org/demo-os "$HEAD"; rc=$?
[ "$rc" = 2 ] && [ "$(tr '\n' ' ' < "$T/one.txt")" = "91 92 " ] && ok \
  || bad "R29: br_rerun_one rc 2 on every run must make br_rerun_ci rc 2 (u=1), got rc $rc, runs $(cat "$T/one.txt")"
R29_RC=1; br_rerun_ci example-org/demo-os "$HEAD"; rc=$?
[ "$rc" = 1 ] && ok || bad "R29: br_rerun_one rc 1 on every run must make br_rerun_ci rc 1, got $rc"
R29_RC=0; br_rerun_ci example-org/demo-os "$HEAD"; rc=$?
[ "$rc" = 0 ] && ok || bad "R29: br_rerun_one rc 0 must make br_rerun_ci rc 0, got $rc"
# shellcheck source=bin/blocked-resolver.d/bh-10008-rerun-gate.sh
. "$DIR/bin/blocked-resolver.d/bh-10008-rerun-gate.sh" || bad "R29: the resolver fragment did not source again"

# R21 mc_flake_kick, the call site.
eval "$(extract "$DIR/bin/lib/mc/classify.sh" mc_flake_kick)"
command -v mc_flake_kick >/dev/null && ok || bad "R21: mc_flake_kick not found in bin/lib/mc/classify.sh"
: > "$T/attempts.txt"; : > "$T/mc-reruns.txt"; cp "$T/r6.json" "$T/runs/81.json"
mc_flake_kick example-org/demo-os "$K" "$HEAD" "81|CI|$HEAD" && ok || bad "R21: a cancelled run must be re-run in full once"
grep -qx "run rerun 81 -R example-org/demo-os" "$T/mc-reruns.txt" && ok || bad "R21: the kick must be a full rerun of run 81: $(cat "$T/mc-reruns.txt")"
: > "$T/attempts.txt"; : > "$T/mc-reruns.txt"; JOB_ATT=2 jobs "$T/runs/82.json" "$(JOB_ATT=2 job unit cancelled)"
mc_flake_kick example-org/demo-os "$K" "$HEAD" "82|CI|$HEAD" && bad "R21: a run another layer re-ran must not be kicked again" || ok
[ -s "$T/mc-reruns.txt" ] && bad "R21: no rerun of run 82: $(cat "$T/mc-reruns.txt")" || ok
[ -n "$(mc_rerun_mark "$K" "$HEAD")" ] && ok || bad "R21: a refused kick still moves the rung (the cirerun mark)"

# R22 mc_flake_rerun, the call site, with the explicit flake list.
eval "$(extract "$DIR/bin/lib/mc/classify.sh" mc_flake_rerun)"
command -v mc_flake_rerun >/dev/null && ok || bad "R22: mc_flake_rerun not found in bin/lib/mc/classify.sh"
mc_attempt_has() { grep -qxF "$1" "$T/attempts.txt" 2>/dev/null; }
flaky_run_tests() { echo "queue > drains under load"; }
flaky_all_known() { [ "${FLAKE_KNOWN:-0}" = 1 ]; }
: > "$T/attempts.txt"; : > "$T/mc-reruns.txt"; : > "$T/mc-log.txt"; MC_RUN=83; cp "$T/runs/46.json" "$T/runs/83.json"
FLAKE_KNOWN=1 mc_flake_rerun example-org/demo-os "$K" "$HEAD" && ok || bad "R22: a known-flake test red must be re-run once"
[ "$(grep -c 'run rerun 83 --failed' "$T/mc-reruns.txt")" = 1 ] && ok || bad "R22: one rerun of run 83: $(cat "$T/mc-reruns.txt")"
grep -q "allowed repo=example-org/demo-os run=83 .*caller=flake-rerun class=known-flake" "$T/h/logs/ci-rerun-gate.log" && ok \
  || bad "R22: the known-flake permission must be in the record"
: > "$T/attempts.txt"; : > "$T/mc-reruns.txt"; MC_RUN=84; cp "$T/runs/46.json" "$T/runs/84.json"
FLAKE_KNOWN=0 mc_flake_rerun example-org/demo-os "$K" "$HEAD" && bad "R22: a test red not on the flake list must not be forgiven" || ok
[ -s "$T/mc-reruns.txt" ] && bad "R22: no rerun without the flake list: $(cat "$T/mc-reruns.txt")" || ok

# R23 stranded: re-run once, red again on infra -> one alert.
mc_alert() { printf '%s\n' "$*" >> "$T/mc-alerts.txt"; }
: > "$T/attempts.txt"; : > "$T/mc-reruns.txt"; : > "$T/mc-alerts.txt"; MC_RUN=85
JOB_ATT=2 jobs "$T/runs/85.json" "$(JOB_ATT=2 job unit failure 'Set up job:failure')"
mc_red_rerun example-org/demo-os "$K" "$HEAD"
grep -q 'failed on infra again after its one re-run' "$T/mc-alerts.txt" && ok || bad "R23: a stranded infra red must alert: $(cat "$T/mc-alerts.txt")"
crg_check example-org/demo-os 47 "$HEAD" suite; [ "$CRG_STRANDED" = 1 ] && ok || bad "R23: attempt 2 that failed on infra again must set CRG_STRANDED"
crg_check example-org/demo-os 46 "$HEAD" suite; [ "$CRG_STRANDED" = 0 ] && ok || bad "R23: a deterministic red is not stranded"

# R24 the emergency switch, per repo.
setting_get() { case "$1" in ci_rerun_gate.mode.example-org/off-os) echo off ;; *) return 1 ;; esac; }
jobs "$T/runs/86.json" "$(job unit failure 'Run unit tests:failure')"
crg_check example-org/off-os 86 "$HEAD" suite && [ "$CRG_CLASS" = gate-off ] && ok || bad "R24: mode off must allow a deterministic red once (got $CRG_CLASS)"
crg_check example-org/off-os 86 "$HEAD" suite && bad "R24: mode off still allows only ONE re-run" || ok
crg_check example-org/demo-os 86 "$HEAD" suite && bad "R24: another repo keeps the gate on" || ok
unset -f setting_get

# R25 retention of the once file.
printf '%s old/repo#1@%s\n' "$(( $(date -u +%s) - 20 * 86400 ))" "$HEAD" >> "$ONCE"
jobs "$T/runs/87.json" "$(job unit failure 'Set up job:failure')"
crg_check example-org/demo-os 87 "$HEAD" suite >/dev/null
grep -q "old/repo#1@" "$ONCE" && bad "R25: a line older than CRG_ONCE_KEEP_DAYS (14) must be dropped" || ok
grep -q "example-org/demo-os#87@" "$ONCE" && ok || bad "R25: the new claim must be kept"

# R26 startup_failure: 0 jobs.
printf '{"total_count":0,"jobs":[]}' > "$T/runs/91.json"
expect R26 "$T/runs/91.json" infra
why_of "$T/runs/91.json" | grep -q 'no job failed' && ok || bad "R26: a 0-job run must say no job failed"
crg_check example-org/demo-os 91 "$HEAD" suite && ok || bad "R26: a startup_failure run gets one re-run ($CRG_CLASS: $CRG_WHY)"
crg_check example-org/demo-os 91 "$HEAD" suite && bad "R26: the re-run attempt of a 0-job run must not get a second re-run" \
  || { [ "$CRG_CLASS" = once ] && ok || bad "R26: the second ask must be class once, got $CRG_CLASS"; }

# R27 an expired artifact.
jobs "$T/runs/92.json" "$(job deploy failure 'Set up job:success' 'Unpack the build:failure')"
expect R27 "$T/runs/92.json" artifact
crg_check example-org/demo-os 92 "$HEAD" suite && bad "R27: an artifact failure must get zero re-runs" \
  || { [ "$CRG_CLASS" = artifact ] && ok || bad "R27: class must be artifact, got $CRG_CLASS"; }
case "$CRG_WHY" in *"Unpack the build"*"artifact"*"gone"*) ok ;; *) bad "R27: the reason must name the step and say the artifact is gone: $CRG_WHY" ;; esac
jobs "$T/r27b.json" "$(job e2e failure 'Run actions/download-artifact@v4:failure')"
expect R27b "$T/r27b.json" artifact
jobs "$T/r27c.json" "$(job unit failure 'Restore cache:failure')"
expect R27c "$T/r27c.json" infra

# R28 parallel workers. merge-conductor runs one background worker per PR, and
# every subshell has the parent's $$: a claim built on "$once.tmp.$$" with no
# lock lost lines and refused runs (batch 45671231881: ci-timeout-rekick R3,
# run 942 was never re-run). Distinct runs claimed at once must ALL land; one
# run claimed at once by many workers must be won exactly once.
R28F="$T/r28/once.txt"; : > "$T/r28.rc"; : > "$T/r28s.rc"
for i in $(seq 1 24); do
  ( unset -f job_ledger_claim 2>/dev/null; CRG_ONCE_FILE="$R28F" _crg_claim example-org/demo-os "$((2800 + i))" "$HEAD"
    echo "$i $?" >> "$T/r28.rc" ) &
done
wait
[ "$(grep -c "^[0-9]* example-org/demo-os#28[0-9]*@$HEAD\$" "$R28F" 2>/dev/null)" = 24 ] && ok \
  || bad "R28: 24 parallel claims of distinct runs must all land in the once file (lines: $(grep -c . "$R28F" 2>/dev/null))"
[ "$(grep -c ' 0$' "$T/r28.rc")" = 24 ] && ok || bad "R28: every distinct claim must win (rcs: $(sort -n "$T/r28.rc" | tr '\n' ' '))"
for i in $(seq 1 24); do
  ( unset -f job_ledger_claim 2>/dev/null; CRG_ONCE_FILE="$R28F" _crg_claim example-org/demo-os 2899 "$HEAD"
    echo "$i $?" >> "$T/r28s.rc" ) &
done
wait
[ "$(grep -c ' 0$' "$T/r28s.rc")" = 1 ] && ok || bad "R28: one run claimed by 24 workers at once must be won exactly once (rcs: $(sort -n "$T/r28s.rc" | tr '\n' ' '))"
grep -q 'tmp' <<<"$(ls "$T/r28/")" && bad "R28: no temp file may be left beside the once file ($(ls "$T/r28/"))" || ok

echo "ci-rerun-gate.bh-10008-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
