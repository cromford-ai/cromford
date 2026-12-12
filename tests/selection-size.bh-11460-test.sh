#!/bin/bash
# tests/selection-size.bh-11460-test.sh — BH-11460: a selection reports its
# size and its top cause, and one changed file that selects too many suites
# trips one alert a week.
#
# bin/lib/selection-size.sh reads the --why rows of bin/test-impact.sh
# (`<suite>\t<kind>\t<changed path>[#fn]`). bin/test-impact.sh prints the
# `impact-size:` line when TI_SIZE_LINE=1; bin/ci-plan.sh (PR mode) prints it as
# `ci-plan: selected ...`; bin/test-impact-gate.sh prints it, adds it to its
# --table, adds a `[NOTE] wide selection` line, and runs the tripwire.
#
#   S1  ss_counts: distinct suites per path, sorted by count then path
#   S2  an always row and a `#fn` row of one suite count once; `*` is skipped
#   S3  ss_line and ss_selected, and the empty-why line
#   S4  a tie sorts by path
#   S5  the ss_note decision table
#   S6  the tripwire: 301 fires once, 300 is silent, same week silent, new week fires
#   S7  a ledger outage or no ledger client: no alert, one `skipped` line
#   S8  every function answers rc 0 on an unreadable why file (ss_note aside)
#   S9  bin/ci-plan.sh PR mode prints `ci-plan: selected ...`, SUMMARY unchanged
#   S10 bin/test-impact.sh select without TI_SIZE_LINE prints no impact-size line
#   S11 the same with TI_SIZE_LINE=1: the line, its numbers, before `impact:`
#   S12 bin/test-impact-gate.sh: the Selection and NOTE table lines, the
#       tripwire through the gate, the knob defaults, the rc unchanged
#
# No network: the ledger and the alert writer are fakes in $T.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
LIB="$SRC/bin/lib/selection-size.sh"
# shellcheck source=/dev/null
. "$LIB" || { echo "FAIL: cannot source $LIB"; echo "selection-size.bh-11460: 0 passed, 1 failed"; exit 1; }
TAB=$'\t'

# A why file in the format bin/test-impact.sh writes (tab separated).
W="$T/why"
{
  printf 'tests/a-test.sh\talways\t*\n'
  printf 'tests/a-test.sh\tsource\tbin/lib/x.sh\n'
  printf 'tests/a-test.sh\tnamed\tbin/lib/x.sh#xfn\n'
  printf 'tests/b-test.sh\tsource\tbin/lib/x.sh\n'
  printf 'tests/c-test.sh\tclosure\tbin/lib/x.sh\n'
  printf 'tests/d-test.sh\treads\tbin/lib/x.sh\n'
  printf 'tests/e-test.sh\tsource\tbin/lib/x.sh\n'
  printf 'tests/e-test.sh\tself\ttests/e-test.sh\n'
  printf 'tests/f-test.sh\tsource\tbin/y.sh\n'
  printf 'tests/g-test.sh\tsource\tbin/y.sh\n'
  printf 'tests/h-test.sh\talways\t*\n'
} > "$W"

# ── S1/S2 ───────────────────────────────────────────────────────────────────
got=$(ss_counts "$W")
want=$(printf '5\tbin/lib/x.sh\n2\tbin/y.sh\n1\ttests/e-test.sh')
[ "$got" = "$want" ] && ok || bad "S1 ss_counts: got [$got] want [$want]"
grep -q '\*' <<<"$got" && bad "S2 a * path was counted: $got" || ok
grep -q '#' <<<"$got" && bad "S2 a #fn suffix was kept: $got" || ok

# ── S3 ──────────────────────────────────────────────────────────────────────
[ "$(ss_selected "$W")" = 7 ] && ok || bad "S3 ss_selected: got $(ss_selected "$W") want 7 (h-test is always only)"
[ "$(ss_line "$W" 40)" = "selected 7 of 40; top cause bin/lib/x.sh (5)" ] && ok || bad "S3 ss_line: $(ss_line "$W" 40)"
: > "$T/empty"
[ "$(ss_line "$T/empty" 40)" = "selected 0 of 40; top cause none (0)" ] && ok || bad "S3 empty why: $(ss_line "$T/empty" 40)"
printf 'tests/h-test.sh\talways\t*\n' > "$T/only-always"
printf 'tests/a-test.sh\tfull\tfull: the selection came back empty\ntests/b-test.sh\tfull\tfull: the selection came back empty\n' > "$T/full"
[ "$(ss_line "$T/full" 2)" = "selected 2 of 2; top cause none (0)" ] && ok || bad "S2 a full row is selected and never a cause: $(ss_line "$T/full" 2)"
[ "$(ss_line "$T/only-always" 9)" = "selected 0 of 9; top cause none (0)" ] && ok || bad "S3 always-only why: $(ss_line "$T/only-always" 9)"

# ── S4 ──────────────────────────────────────────────────────────────────────
printf 'tests/a-test.sh\tsource\tbin/z.sh\ntests/b-test.sh\tsource\tbin/b.sh\ntests/c-test.sh\tsource\tbin/m.sh\n' > "$T/tie"
[ "$(ss_counts "$T/tie" | cut -f2 | paste -sd' ' -)" = "bin/b.sh bin/m.sh bin/z.sh" ] && ok || bad "S4 a tie sorts by path: $(ss_counts "$T/tie")"
[ "$(ss_line "$T/tie" 3)" = "selected 3 of 3; top cause bin/b.sh (1)" ] && ok || bad "S4 the tie's top cause: $(ss_line "$T/tie" 3)"

# ── S5 ──────────────────────────────────────────────────────────────────────
for c in "101 9 yes" "100 9 no" "101 10 no" "500 1 yes" "0 0 no"; do
  set -- $c
  out=$(ss_note "$1" "$2" 100 10); rc=$?
  if [ "$3" = yes ]; then
    [ "$rc" = 0 ] && [ "$out" = "[NOTE] wide selection: $1 suites for $2 changed file(s) (over 100 suites for under 10 files)" ] && ok \
      || bad "S5 n=$1 files=$2 must note (rc $rc: $out)"
  else
    [ "$rc" = 1 ] && [ -z "$out" ] && ok || bad "S5 n=$1 files=$2 must not note (rc $rc: $out)"
  fi
done

# ── S6: the tripwire ────────────────────────────────────────────────────────
# A why file with one path at 301 suites, one at 300, one at 400.
mkwhy() { # mkwhy <file> <path> <count> — append <count> distinct suites
  local i; for ((i = 1; i <= $3; i++)); do printf 'tests/%s-%d-test.sh\tsource\t%s\n' "${2//\//_}" "$i" "$2"; done >> "$1"
}
TW="$T/trip.why"; : > "$TW"
mkwhy "$TW" bin/lib/hot.sh 301
mkwhy "$TW" bin/lib/edge.sh 300
printf 'tests/bin_lib_hot.sh-1-test.sh\talways\t*\n' >> "$TW"
printf 'tests/bin_lib_hot.sh-1-test.sh\tnamed\tbin/lib/hot.sh#f\n' >> "$TW"
LEDGER="$T/ledger.keys"; : > "$LEDGER"
LEDGER_RC=""
job_ledger_claim() { # fake: rc 0 the first time a key is seen, rc 3 after; LEDGER_RC forces a code
  printf '%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "${5:-}" >> "$T/ledger.calls"
  [ -z "$LEDGER_RC" ] || return "$LEDGER_RC"
  if grep -qxF -- "$1 $2" "$LEDGER"; then return 3; fi
  printf '%s %s\n' "$1" "$2" >> "$LEDGER"; return 0
}
ALERTS="$T/alerts.log"; : > "$ALERTS"
cat > "$T/fake-alert.sh" <<SH
#!/bin/bash
printf '%s\n' "\$*" >> "$ALERTS"
SH
chmod +x "$T/fake-alert.sh"
export SS_ALERT_BIN="$T/fake-alert.sh"
: > "$T/ledger.calls"
SS_WEEK=2026-W49 ss_tripwire "$TW" cromford 300 > "$T/s6a.out" 2>&1; rc=$?
[ "$rc" = 0 ] && ok || bad "S6 ss_tripwire rc is 0 (got $rc)"
[ "$(grep -c . "$ALERTS")" = 1 ] && ok || bad "S6 exactly one alert for 301 and none for 300: $(cat "$ALERTS")"
grep -qF -- "--severity warn --id selection-tripwire:bin/lib/hot.sh:2026-W49 --project cromford bin/lib/hot.sh selects 301 suites (over 300)." "$ALERTS" && ok \
  || bad "S6 the alert names the path, the count, the limit, the id: $(cat "$ALERTS")"
grep -q 'edge.sh' "$ALERTS" "$T/ledger.calls" && bad "S6 300 is not over 300: $(cat "$ALERTS" "$T/ledger.calls")" || ok
grep -qxF 'selection_tripwire|bin/lib/hot.sh 2026-W49|alerted|86400|alerted' "$T/ledger.calls" && ok \
  || bad "S6 the ledger claim kind, key, status, stale_s and terminal: $(cat "$T/ledger.calls")"
SS_WEEK=2026-W49 ss_tripwire "$TW" cromford 300 > "$T/s6b.out" 2>&1
[ "$(grep -c . "$ALERTS")" = 1 ] && ok || bad "S6 a second run in the same week is silent: $(cat "$ALERTS")"
SS_WEEK=2026-W50 ss_tripwire "$TW" cromford 300 > /dev/null 2>&1
[ "$(grep -c . "$ALERTS")" = 2 ] && grep -q 'hot.sh:2026-W50' "$ALERTS" && ok || bad "S6 a new week fires again: $(cat "$ALERTS")"
mkwhy "$TW" bin/lib/big.sh 400
: > "$ALERTS"
SS_WEEK=2026-W51 ss_tripwire "$TW" cromford 300 > /dev/null 2>&1
[ "$(grep -c . "$ALERTS")" = 2 ] && grep -q 'big.sh selects 400' "$ALERTS" && grep -q 'hot.sh selects 301' "$ALERTS" && ok \
  || bad "S6 two paths over the limit give two alerts: $(cat "$ALERTS")"
: > "$ALERTS"
SS_WEEK=2026-W49 ss_tripwire "$TW" cromford 299 > /dev/null 2>&1
grep -q 'edge.sh selects 300' "$ALERTS" && ok || bad "S6 300 over a limit of 299 fires: $(cat "$ALERTS")"

# ── S7: ledger outage, no client ────────────────────────────────────────────
: > "$ALERTS"
LEDGER_RC=1 SS_WEEK=2026-W52 ss_tripwire "$TW" cromford 300 > "$T/s7.out" 2>&1; rc=$?
[ "$rc" = 0 ] && [ ! -s "$ALERTS" ] && ok || bad "S7 a ledger outage sends nothing (rc $rc, alerts: $(cat "$ALERTS"))"
grep -qF 'selection-tripwire: skipped (ledger unreachable: bin/lib/hot.sh)' "$T/s7.out" && ok || bad "S7 the skipped line: $(cat "$T/s7.out")"
LEDGER_RC=2 SS_WEEK=2026-W52 ss_tripwire "$TW" cromford 300 > "$T/s7b.out" 2>&1
[ ! -s "$ALERTS" ] && grep -q 'skipped (ledger unreachable' "$T/s7b.out" && ok || bad "S7 rc 2 (route not deployed) is skipped too: $(cat "$T/s7b.out")"
unset -f job_ledger_claim
out=$(SS_JOBS_CLIENT="$T/no-such-client.sh" SS_WEEK=2026-W52 ss_tripwire "$TW" cromford 300 2>&1); rc=$?
[ "$rc" = 0 ] && [ ! -s "$ALERTS" ] && grep -q 'skipped (ledger unreachable: bin/lib/hot.sh)' <<<"$out" && ok \
  || bad "S7 no ledger client: skipped, no alert (rc $rc: $out)"
# The lazy client is loaded in a subshell: the caller's shell gains no function.
cat > "$T/fake-client.sh" <<SH
job_ledger_claim() { grep -qxF -- "\$1 \$2" "$T/lazy.keys" 2>/dev/null && return 3; printf '%s %s\\n' "\$1" "\$2" >> "$T/lazy.keys"; return 0; }
SH
SS_JOBS_CLIENT="$T/fake-client.sh" SS_WEEK=2026-W52 ss_tripwire "$TW" cromford 300 > "$T/s7c.out" 2>&1
grep -qxF 'selection_tripwire bin/lib/hot.sh 2026-W52' "$T/lazy.keys" && [ "$(grep -c . "$ALERTS")" = 2 ] && ok \
  || bad "S7 the lazy client claims and the alert goes (keys: $(cat "$T/lazy.keys" 2>/dev/null); alerts: $(cat "$ALERTS"))"
command -v job_ledger_claim >/dev/null 2>&1 && bad "S7 the lazy client leaked into the caller's shell" || ok
: > "$ALERTS"
SS_ALERT_BIN="$T/no-such-alert.sh" SS_JOBS_CLIENT="$T/fake-client.sh" SS_WEEK=2026-W53 ss_tripwire "$TW" cromford 300 > "$T/s7d.out" 2>&1; rc=$?
[ "$rc" = 0 ] && grep -q 'selection-tripwire: alert writer failed' "$T/s7d.out" && ok || bad "S7 a missing alert writer is one line, rc 0 (rc $rc: $(cat "$T/s7d.out"))"

# ── S8: unreadable input ────────────────────────────────────────────────────
ss_counts "$T/nope" > /dev/null 2>&1; r1=$?
ss_selected "$T/nope" > /dev/null 2>&1; r2=$?
ss_line "$T/nope" 5 > "$T/s8.line" 2>&1; r3=$?
ss_tripwire "$T/nope" cromford 1 > /dev/null 2>&1; r4=$?
[ "$r1$r2$r3$r4" = 0000 ] && ok || bad "S8 rc on an unreadable why: counts $r1 selected $r2 line $r3 tripwire $r4"
[ "$(cat "$T/s8.line")" = "selected 0 of 5; top cause none (0)" ] && ok || bad "S8 the line on an unreadable why: $(cat "$T/s8.line")"

# ── S9: ci-plan PR mode ─────────────────────────────────────────────────────
C="$T/cp"; mkdir -p "$C/bin/lib" "$C/tests"
scratch_install_closure bin/ci-plan.sh "$C" > /dev/null || bad "S9 setup: install bin/ci-plan.sh"
for s in a b c; do printf '#!/bin/bash\necho ok\n' > "$C/tests/$s-test.sh"; done
cat > "$T/impact-stub.sh" <<SH
#!/bin/bash
# a ci-select stub: the list on --out, the reason lines on stderr
echo "TI_SIZE_LINE=\${TI_SIZE_LINE:-unset}" >> "$T/stub.env"
out=""; while [ \$# -gt 0 ]; do [ "\$1" = --out ] && out="\$2"; shift; done
printf 'tests/a-test.sh\ntests/b-test.sh\n' > "\$out"
echo "impact-size: selected 7 of 40; top cause bin/lib/x.sh (5)" >&2
echo "impact: 2 of 3 suites (selected: 1 changed path(s))" >&2
SH
chmod +x "$T/impact-stub.sh"
: > "$T/stub.env"; : > "$T/gss"
out=$(cd "$C" && CI_PLAN_IMPACT="$T/impact-stub.sh" CI_EVENT=pull_request GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY="$T/gss" \
  TI_PR_HEAD_REF=ticket/x CI_BASE_REF=main bash bin/ci-plan.sh --out "$T/cp.list" 2>"$T/cp.err"); rc=$?
[ "$rc" = 0 ] && ok || bad "S9 ci-plan rc 0 (got $rc: $(tail -3 "$T/cp.err"))"
grep -qx 'ci-plan: selected 7 of 40; top cause bin/lib/x.sh (5)' <<<"$out" && ok || bad "S9 the ci-plan size line: $out"
grep -qx '::notice title=ci-plan size::selected 7 of 40; top cause bin/lib/x.sh (5)' <<<"$out" && ok || bad "S9 the notice line: $out"
grep -qx 'selection: selected 7 of 40; top cause bin/lib/x.sh (5)' "$T/gss" && ok || bad "S9 the step summary line: $(cat "$T/gss")"
sl=$(grep '^impact: ' <<<"$out")
[[ $sl =~ ^impact:\ [0-9]+\ of\ [0-9]+\ suites\ \(.*\)\ —\ [0-9]+\ shard\(s\),\ mode=[a-z-]+$ ]] && ok || bad "S9 SUMMARY still matches its anchored shape: [$sl]"
grep -qx 'TI_SIZE_LINE=1' "$T/stub.env" && ok || bad "S9 pr_select sets TI_SIZE_LINE=1: $(cat "$T/stub.env")"
# The size line comes right after SUMMARY.
[ "$(grep -A1 '^impact: ' <<<"$out" | tail -1)" = 'ci-plan: selected 7 of 40; top cause bin/lib/x.sh (5)' ] && ok \
  || bad "S9 the size line follows SUMMARY: $(grep -A1 '^impact: ' <<<"$out")"
# A selector that prints no size line: no ci-plan size line.
sed -i '/impact-size/d' "$T/impact-stub.sh"
out=$(cd "$C" && CI_PLAN_IMPACT="$T/impact-stub.sh" CI_EVENT=pull_request TI_PR_HEAD_REF=ticket/x CI_BASE_REF=main \
  bash bin/ci-plan.sh --out "$T/cp.list" 2>/dev/null)
grep -q '^ci-plan: selected' <<<"$out" && bad "S9 no size line without impact-size: $out" || ok

# ── S10/S11: the real selector on a scratch repo ────────────────────────────
R="$T/repo"; mkdir -p "$R/bin/lib" "$R/tests"
scratch_install_closure bin/test-impact.sh "$R" > /dev/null || bad "S10 setup: install bin/test-impact.sh"
# mkfix <tree> — two fixture libs: widget (3 suites source it), gadget (1).
mkfix() {
  local s
  printf '#!/bin/bash\nwidget() { echo 1; }\n' > "$1/bin/lib/widget.sh"
  printf '#!/bin/bash\ngadget() { echo 1; }\n' > "$1/bin/lib/gadget.sh"
  for s in w1 w2 w3; do printf '#!/bin/bash\nDIR=$(cd "$(dirname "$0")/.." && pwd)\n. "$DIR/bin/lib/widget.sh"\nwidget\n' > "$1/tests/$s-test.sh"; done
  printf '#!/bin/bash\nDIR=$(cd "$(dirname "$0")/.." && pwd)\n. "$DIR/bin/lib/gadget.sh"\ngadget\n' > "$1/tests/g1-test.sh"
}
mkfix "$R"
printf 'bin/lib/widget.sh\nbin/lib/gadget.sh\n' > "$T/changed"
( cd "$R" && bin/test-impact.sh select --why --changed "$T/changed" ) > "$T/s10.why" 2> "$T/s10.err"; rc=$?
[ "$rc" = 0 ] && ok || bad "S10 select rc 0 (got $rc: $(cat "$T/s10.err"))"
grep -q '^impact-size:' "$T/s10.err" && bad "S10 no impact-size line without TI_SIZE_LINE: $(cat "$T/s10.err")" || ok
[[ $(tail -1 "$T/s10.err") == impact:* ]] && ok || bad "S10 the impact line is the last line: $(tail -1 "$T/s10.err")"
( cd "$R" && TI_SIZE_LINE=1 bin/test-impact.sh select --why --changed "$T/changed" ) > "$T/s11.why" 2> "$T/s11.err"; rc=$?
total=$(sed -n 's/^impact: [0-9]* of \([0-9]*\) suites.*/\1/p' "$T/s11.err")
[ "$rc" = 0 ] && [ -n "$total" ] && ok || bad "S11 select rc 0 and an impact line (rc $rc: $(cat "$T/s11.err"))"
# The writer/reader round trip: the line is what ss_line says of the same rows.
want="impact-size: $(ss_line "$T/s11.why" "$total")"
grep -qxF -- "$want" "$T/s11.err" && ok || bad "S11 the size line [$want] in: $(cat "$T/s11.err")"
grep -qE "^impact-size: selected 4 of $total; top cause bin/lib/widget.sh \(3\)$" "$T/s11.err" && ok || bad "S11 the numbers (4 selected, widget 3): $(cat "$T/s11.err")"
[[ $(tail -1 "$T/s11.err") == impact:* ]] && ok || bad "S11 the impact line stays last: $(tail -1 "$T/s11.err")"
cmp -s "$T/s10.why" "$T/s11.why" && ok || bad "S11 the selection is the same with and without TI_SIZE_LINE"
# A lib that fails: no line, the same selection, rc 0.
printf 'return 1\n' > "$R/bin/lib/selection-size.sh"
( cd "$R" && TI_SIZE_LINE=1 bin/test-impact.sh select --why --changed "$T/changed" ) > "$T/s11b.why" 2> "$T/s11b.err"; rc=$?
[ "$rc" = 0 ] && cmp -s "$T/s10.why" "$T/s11b.why" && ! grep -q '^impact-size:' "$T/s11b.err" && ok \
  || bad "S11 a failed lib prints no line and changes nothing (rc $rc: $(cat "$T/s11b.err"))"

# ── S12: the builder gate ───────────────────────────────────────────────────
G="$T/gate"; mkdir -p "$G/bin/lib" "$G/tests"
for s in bin/test-impact-gate.sh bin/test-impact.sh bin/test-suite-run.sh; do
  scratch_install_closure "$s" "$G" > /dev/null || bad "S12 setup: install $s"
done
mkfix "$G"
gitc() { git -C "$G" -c user.email=t@example.com -c user.name=t "$@"; }
export GIT_AUTHOR_DATE="@1764950400 +0000" GIT_COMMITTER_DATE="@1764950400 +0000"
gitc init -q; gitc add -A; gitc commit -qm base
GBASE=$(git -C "$G" rev-parse HEAD)
sed -i 's/echo 1/echo 11/' "$G/bin/lib/widget.sh"; gitc commit -qam "change widget"
: > "$ALERTS"; rm -f "$T/lazy.keys"
# HARNESS points nowhere so no live registry answers a knob; the knobs come from env.
gate() { ( cd "$G" && env -u SELECTION_NOTE_SUITES -u SELECTION_NOTE_FILES -u SELECTION_TRIPWIRE_SUITES \
  HARNESS="$T/no-hub" TEST_IMPACT_DURATIONS_FILE="$T/dur.tsv" SUITE_REUSE=off \
  SS_ALERT_BIN="$T/fake-alert.sh" SS_JOBS_CLIENT="$T/fake-client.sh" SS_WEEK=2026-W49 "$@" ); }
gate bin/test-impact-gate.sh --base "$GBASE" --runner plan --table "$T/t0.md" > "$T/g0.out" 2>&1; R0=$?
grep -qx 'impact-gate: selection: selected 3 of [0-9]*; top cause bin/lib/widget.sh (3)' "$T/g0.out" && ok \
  || bad "S12 the gate prints its selection line: $(grep -i selection "$T/g0.out")"
grep -qx 'Selection: selected 3 of [0-9]*; top cause bin/lib/widget.sh (3).' "$T/t0.md" && ok || bad "S12 the table has the Selection line: $(head -4 "$T/t0.md")"
grep -q 'wide selection' "$T/g0.out" "$T/t0.md" && bad "S12 the defaults (100/10) do not note 3 suites" || ok
[ ! -s "$ALERTS" ] && ok || bad "S12 the default 300 does not trip on 3 suites: $(cat "$ALERTS")"
gate env SELECTION_NOTE_SUITES=2 bin/test-impact-gate.sh --base "$GBASE" --runner plan --table "$T/t1.md" > "$T/g1.out" 2>&1; R1=$?
want='[NOTE] wide selection: 3 suites for 1 changed file(s) (over 2 suites for under 10 files)'
grep -qxF -- "$want" "$T/t1.md" && ok || bad "S12 the table carries the NOTE: $(head -5 "$T/t1.md")"
grep -qxF -- "impact-gate: $want" "$T/g1.out" && ok || bad "S12 the gate log carries the NOTE: $(grep -i note "$T/g1.out")"
gate env SELECTION_TRIPWIRE_SUITES=2 bin/test-impact-gate.sh --base "$GBASE" --runner plan > "$T/g2.out" 2>&1; R2=$?
[ "$(grep -c . "$ALERTS")" = 1 ] && grep -q 'bin/lib/widget.sh selects 3 suites (over 2)' "$ALERTS" && ok \
  || bad "S12 the gate trips the alert once: $(cat "$ALERTS"; cat "$T/g2.out" | grep -i trip)"
gate env SELECTION_TRIPWIRE_SUITES=2 bin/test-impact-gate.sh --base "$GBASE" --runner plan > /dev/null 2>&1
[ "$(grep -c . "$ALERTS")" = 1 ] && ok || bad "S12 a second gate run in the same week is silent: $(cat "$ALERTS")"
# The feature never changes the rc: the same gate with the lib gone.
rm -f "$G/bin/lib/selection-size.sh"
gate env SELECTION_TRIPWIRE_SUITES=2 bin/test-impact-gate.sh --base "$GBASE" --runner plan --table "$T/t3.md" > "$T/g3.out" 2>&1; R3=$?
[ "$R0$R1$R2$R3" = 0000 ] && ok || bad "S12 the rc is unchanged by the feature: $R0 $R1 $R2 $R3"
grep -qx 'impact-gate: selection-size: off (lib failed)' "$T/g3.out" && ok || bad "S12 a missing lib prints the off line: $(grep -i selection "$T/g3.out")"
grep -q '^Selection:' "$T/t3.md" && bad "S12 no Selection line without the lib" || ok
grep -q 'running up to 3 of 3 selected suites' "$T/g3.out" && ok || bad "S12 the gate goes on without the lib: $(tail -3 "$T/g3.out")"

echo "selection-size.bh-11460: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
