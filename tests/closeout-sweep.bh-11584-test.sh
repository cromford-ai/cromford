#!/bin/bash
# tests/closeout-sweep.bh-11584-test.sh — BH-11584: the triage tick finishes its
# close-out work.
#
# THE BUG (box-project-6-os-1, project-6-os, 2026-12-08). One triage tick took
# 24 minutes and closed nothing out:
#   1. `pr_state=858.4` in TICK-STEPS. The step read NO PR (state/<p>.prstates
#      was empty and the log has no `prstates refresh` line). The time was
#      _tsh_fp_builds (bin/lib/triage-shards-lib.sh): for each unit key it
#      resolved the key of EVERY build dir of the project with about 8 forks
#      per dir. 2,319 dirs = 29 s per key, per caller.
#   3. the prepare step had a fixed limit of 300 s per batch
#      (TRIAGE_SHARD_PREP_TIMEOUT_S). 16 workers that were all moving were
#      stopped on each tick, so `dispatched 0 shards` repeated for days.
#   4. one ticket had 44 un-commented result dirs and the sweep reads 30 dirs a
#      tick, one close-out per dir.
#   5. the `waited … for its board close-out` line came back every 6 hours per
#      key (the fleet reminder default): 60 lines a day for 15 keys.
#
# WHAT THIS SUITE PINS (the ticket's acceptance tests, on the real code path):
#   A  pr_state, nothing changed: 0 per-PR reads, 0 gh calls, and the build-dir
#      scan resolves only the dirs that can belong to a unit key.
#   B  pr_state, 3 PRs past their age limit: exactly 3 per-PR reads.
#   C  the stale lifecycle repair (bin/lifecycle-stale-close.sh, fixture mode).
#   D  prepare: 16 tickets of 30 fake seconds each, stall window 60 s: all 16
#      are prepared (480 s, over the old 300 s limit).
#   E  prepare: ticket 3 of 5 never ends: 1, 2, 4, 5 are prepared; ticket 3 is
#      named in 1 alert after its second stall and is then not started.
#   F  one key with 44 PLANNED dirs and 1 answer: after 1 sweep, 1 close-out and
#      0 un-commented dirs. Only a PLANNED or CAPPED dir is ever marked, and
#      the time of a file decides nothing.
#   G  the close-out alert of one key is written once in 24 fake hours across
#      48 ticks, through the real bin/lane-alert.sh state machine.
# 0 network calls: `gh` and `curl` are stubs that only record their arguments.
#
# Run from anywhere: tests/closeout-sweep.bh-11584-test.sh  (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "closeout-sweep: SKIPPED — jq is not installed"; exit 0; }

# ONE clock read for the whole file: each fixture age is derived from it.
NOW=$(date +%s)
P=acme-os
H="$T/h"
mkdir -p "$H/bin/lib" "$H/logs" "$H/state" "$H/env" "$H/builds" "$T/stub"
: > "$H/env/global.env"
export HARNESS="$H"
# every `gh` and `curl` call of this suite lands in a file; none reaches a network
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/gh.calls"\nexit 1\n' "$T" > "$T/stub/gh"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/curl.calls"\necho "{\\"ok\\":true}"\n' "$T" > "$T/stub/curl"
chmod +x "$T/stub/gh" "$T/stub/curl"
export PATH="$T/stub:$PATH"
nlines() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }
# a GitHub-Issues board (board_prefix `-`), so a unit key is the bare number
cat > "$H/bin/fleet-conf.sh" <<'STUB'
#!/bin/bash
case "${2:-}" in repo) echo acme/app ;; board_prefix) echo - ;; *) exit 1 ;; esac
STUB
chmod +x "$H/bin/fleet-conf.sh"

# shellcheck source=bin/lib/triage-shards-lib.sh
. "$DIR/bin/lib/triage-shards-lib.sh" || { echo "FAIL: cannot source the shard lib"; exit 1; }

# ══ A/B — the pr_state step ══════════════════════════════════════════════════
# 100 build dirs for 100 tickets (5001..5100), 16 unit keys (5001..5016), each
# with a queue line that names its own PR (#7001..#7016).
for i in $(seq 5001 5100); do
  d="$H/builds/$P-TK-$i-remote20261201090109"; mkdir -p "$d"; echo "PLANNED stage=plan TK-$i" > "$d/RESULT"
done
# a dir of another ticket whose number STARTS with a unit key, and a pool copy
mkdir -p "$H/builds/$P-TK-50010-remote20261201090109" "$H/builds/pool-$P-TK-5001-20261202T000000Z"
echo "CAPPED stage=review" > "$H/builds/$P-TK-50010-remote20261201090109/RESULT"
echo "CAPPED stage=review" > "$H/builds/pool-$P-TK-5001-20261202T000000Z/RESULT"
: > "$H/builds/pool-$P-TK-5001-20261202T000000Z/COMMENTED"
U="$T/units.tsv"; : > "$U"
for i in $(seq 1 16); do printf '%s\tqueue\tMK-%s waits on PR #%s [in_review/team]\n' "$((5000+i))" "$((5000+i))" "$((7000+i))" >> "$U"; done
ledger() { # ledger <fresh|stale-list>: each PR OPEN; the listed PR numbers are older than the age limit
  local n ts
  : > "$H/state/$P.prstates"
  for n in $(seq 7001 7016); do
    ts=$NOW; case " ${1:-} " in *" $n "*) ts=$((NOW - 3000)) ;; esac
    printf '%s\tOPEN\t%s\n' "$n" "$ts" >> "$H/state/$P.prstates"
  done
}
# The per-PR read seam (bin/lib/gh-rest.sh): triage_prstates_refresh uses the
# loaded function and sources nothing. It records the read and answers `open`.
gh_rest_pr_state_var() { printf '%s\n' "$3" >> "$T/pr.reads"; printf -v "$1" '%s' open; return 0; }
_tsh_gh_budget_low() { return 1; }   # a healthy API budget, with no rate_limit call
# count each build dir the scan hands to triage_shard_key
eval "_real_$(declare -f triage_shard_key)"
triage_shard_key() { [ "${1:-}" = result ] && echo x >> "$T/key.calls"; _real_triage_shard_key "$@"; }

# the scan still answers what it answered before the filter
GOT=$(_tsh_fp_builds "$H" "$P" 5001 1)
WANT="$P-TK-5001-remote20261201090109 R
pool-$P-TK-5001-20261202T000000Z RC"
[ "$GOT" = "$WANT" ] && ok || bad "A0 _tsh_fp_builds 5001 must list its 2 dirs and not TK-50010's: got [$GOT]"
[ -z "$(_tsh_fp_builds "$H" "$P" 6000 1)" ] && ok || bad "A0 a key with no dir must list nothing"
[ "$(_tsh_fp_builds "$H" "$P" 50010 1)" = "$P-TK-50010-remote20261201090109 R" ] && ok || bad "A0 TK-50010 keeps its own dir"

# A — nothing changed
ledger ""; rm -f "$T/pr.reads" "$T/gh.calls" "$T/key.calls"
triage_prstates_refresh "$H" "$P" "$U"; RC=$?
[ "$RC" = 0 ] && ok || bad "A1 triage_prstates_refresh must return 0 (got $RC)"
[ "$(nlines "$T/pr.reads")" = 0 ] && ok || bad "A2 nothing changed: 0 per-PR reads, got $(nlines "$T/pr.reads")"
[ "$(nlines "$T/gh.calls")" = 0 ] && ok || bad "A3 nothing changed: 0 gh calls (per-PR or list), got $(nlines "$T/gh.calls"): $(head -2 "$T/gh.calls" 2>/dev/null)"
# 16 keys x 102 dirs was 1,632 key resolutions; now only a dir whose name can
# belong to the key is resolved: 16 own dirs + 5001's pool copy + TK-50010 (it
# passes the name filter for 5001 and is then refused by the key function)
KC=$(nlines "$T/key.calls")
[ "$KC" -le 18 ] && [ "$KC" -ge 16 ] && ok || bad "A4 the build-dir scan must resolve only the dirs of the 16 unit keys (16..18), got $KC"

# B — 3 PRs are past the age limit: exactly those 3 are read
ledger "7003 7009 7016"; rm -f "$T/pr.reads" "$T/gh.calls"
triage_prstates_refresh "$H" "$P" "$U"
[ "$(nlines "$T/pr.reads")" = 3 ] && ok || bad "B1 3 PRs changed: exactly 3 per-PR reads, got $(nlines "$T/pr.reads")"
[ "$(sort -n "$T/pr.reads" 2>/dev/null | tr '\n' ' ')" = "7003 7009 7016 " ] && ok || bad "B2 the 3 reads are for the 3 old entries: $(tr '\n' ' ' < "$T/pr.reads" 2>/dev/null)"
[ "$(nlines "$T/gh.calls")" = 0 ] && ok || bad "B3 no raw gh call beside the 3 seam reads, got $(nlines "$T/gh.calls")"
rm -f "$T/pr.reads"; triage_prstates_refresh "$H" "$P" "$U"
[ "$(nlines "$T/pr.reads")" = 0 ] && ok || bad "B4 the next tick reads none of them again, got $(nlines "$T/pr.reads")"

# ══ C — the stale lifecycle repair ═══════════════════════════════════════════
# bin/lifecycle-stale-close.sh in fixture mode: 0 network calls, and the writes
# go to a stub that keeps the "worker" in $T/c/stuck.json.
C="$T/c"; mkdir -p "$C/bin"
cp "$H/bin/fleet-conf.sh" "$C/bin/fleet-conf.sh"
row() { jq -nc --arg k "$1" --arg ph "$2" --arg p "${3:-$P}" '{project:$p, ticket_key:$k, phase:$ph, phase_at:"2026-11-10T16:23:06Z", phase_actor:"pool", question:null, age_min:40333, threshold_min:1440}'; }
{ row TK-101 pr_open; row TK-102 in_queue; row TK-103 pr_open; row TK-104 in_queue; row TK-105 pr_open
  row TK-106 pr_open; row TK-107 pr_open; row TK-108 pr_open; row TK-109 pr_open; row TK-110 plan_blocked; row TK-111 pr_open other-os
} | jq -sc '{rows: ., truncated: false}' > "$C/stuck.json"
ev() { jq -nc --argjson id "$1" --argjson pr "$2" '{id:$id, from_phase:"building", to_phase:"pr_open", actor:"pool", reason:"x", pr:$pr, at:"2026-11-10T16:23:06Z"}'; }
jq -nc --argjson a "$(ev 1 901)" --argjson a0 "$(ev 2 null)" --argjson b "$(ev 3 902)" --argjson c "$(ev 4 903)" --argjson d "$(ev 5 904)" \
       --argjson e "$(ev 6 905)" --argjson f "$(ev 7 906)" --argjson g "$(ev 8 907)" --argjson h "$(ev 9 908)" '
  {"TK-101": {events: [$a0, $a]}, "TK-102": {events: [$b]}, "TK-103": {events: [$c]}, "TK-104": {events: [$d]},
   "TK-105": {events: [$e]}, "TK-106": {events: [$f]}, "TK-107": {events: [$g]}, "TK-108": {events: [$h]}, "TK-109": {events: []}}' > "$C/history.json"
pull() { jq -nc --arg s "$1" --arg m "$2" --arg h "$3" '{state:$s, merged_at:(if $m == "" then null else $m end), head:{ref:$h}}'; }
jq -nc --argjson a "$(pull closed 2026-11-11T00:00:00Z ticket/TK-101)" --argjson b "$(pull closed 2026-11-11T00:00:00Z ticket/TK-102-r2)" \
       --argjson c "$(pull closed "" ticket/TK-103)" --argjson d "$(pull closed "" ticket/TK-104)" --argjson e "$(pull open "" ticket/TK-105)" \
       --argjson f "$(pull closed 2026-11-11T00:00:00Z ticket/TK-106)" --argjson g "$(pull closed 2026-11-11T00:00:00Z ticket/TK-1070)" '
  {"901": $a, "902": $b, "903": $c, "904": $d, "905": $e, "906": $f, "907": $g}' > "$C/prs.json"
echo '{"101":"closed","102":"closed","103":"closed","104":"closed","105":"closed","106":"open","107":"closed","108":"closed"}' > "$C/issues.json"
cat > "$T/c-stubs.sh" <<STUB
pr_record_put() { printf 'pr_record_put %s\n' "\$*" >> "$T/c.writes"; }
lifecycle_transition() { # the worker: record the move and take the row off the stuck list
  printf 'transition %s\n' "\$*" >> "$T/c.writes"
  jq -c --arg k "\$2" '.rows |= map(select(.ticket_key != \$k))' "$C/stuck.json" > "$C/stuck.new" && mv -f "$C/stuck.new" "$C/stuck.json"
  echo '{"ok":true}'
}
STUB
sc() { HARNESS="$C" LIFECYCLE_STALE_CLOSE_NOW=1796688000 LIFECYCLE_STALE_CLOSE_STUBS="$T/c-stubs.sh" "$DIR/bin/lifecycle-stale-close.sh" "$@" --fixture "$C" 2>&1; }
stuck_has() { jq -e --arg k "$1" '.rows | any(.ticket_key == $k)' "$C/stuck.json" >/dev/null; }
tab() { printf '%s\t%s\t%s\t%s\t%s' "$@"; }
rm -f "$T/gh.calls" "$T/curl.calls"
OUT=$(sc "$P"); RC=$?
[ "$RC" = 0 ] && ok || bad "C1 the dry run must exit 0 (got $RC): $OUT"
[ ! -e "$T/c.writes" ] && stuck_has TK-101 && ok || bad "C2 the default is a dry run: no write, the row stays"
for want in "$(tab TK-101 pr_open would-close 'PR #901 merged' 901)" "$(tab TK-102 in_queue would-close 'PR #902 merged' 902)" \
            "$(tab TK-103 pr_open would-abandon 'PR #903 closed unmerged' 903)" "$(tab TK-104 in_queue keep in_queue_pr_closed 904)" \
            "$(tab TK-105 pr_open keep pr_still_open 905)" "$(tab TK-106 pr_open keep issue_open 906)" \
            "$(tab TK-107 pr_open keep pr_not_this_ticket 907)" "$(tab TK-108 pr_open keep pr_unreadable 908)" "$(tab TK-109 pr_open keep no_pr -)"; do
  case "$OUT" in *"$want"*) ok ;; *) bad "C3 dry run line missing: [$want] in: $OUT" ;; esac
done
case "$OUT" in *TK-110*|*TK-111*) bad "C4 a plan_blocked row and a row of another project are not this script's: $OUT" ;; *) ok ;; esac
SUM="lifecycle-stale-close $P mode=dry-run seen=9 close=2 abandon=1 keep=6 refused=0 failed=0 truncated=0"
case "$OUT" in *"$SUM"*"AUDIT lifecycle_stale_close $P 2026-12-08T00:00:00Z dry-run $SUM"*) ok ;; *) bad "C5 the summary and the audit row: $OUT" ;; esac
OUT=$(sc "$P" --apply)
stuck_has TK-101 && bad "C6 a pr_open row whose PR merged is in its end phase after one run: lifecycle-stuck no longer lists it" || ok
stuck_has TK-102 || stuck_has TK-103 && bad "C7 the in_queue row with a merged PR and the pr_open row with a closed PR moved too" || ok
[ "$(jq -r '[.rows[].ticket_key] | join(" ")' "$C/stuck.json")" = "TK-104 TK-105 TK-106 TK-107 TK-108 TK-109 TK-110 TK-111" ] && ok || bad "C8 each kept row stays: $(jq -c '[.rows[].ticket_key]' "$C/stuck.json")"
W=$(cat "$T/c.writes" 2>/dev/null)
WANTW="pr_record_put acme/app 901 github {\"state\":\"merged\",\"head_ref\":\"ticket/TK-101\",\"merged_at\":\"2026-11-11T00:00:00Z\"}
transition $P TK-101 closed reconcile stale-close: PR #901 merged 901
pr_record_put acme/app 902 github {\"state\":\"merged\",\"head_ref\":\"ticket/TK-102-r2\",\"merged_at\":\"2026-11-11T00:00:00Z\"}
transition $P TK-102 closed reconcile stale-close: PR #902 merged 902
transition $P TK-103 abandoned reconcile stale-close: PR #903 closed unmerged 903"
[ "$W" = "$WANTW" ] && ok || bad "C9 the writes: a merged PR record then closed; abandoned for a closed PR; nothing else. Got: $W"
case "$OUT" in *"mode=apply seen=9 close=2 abandon=1 keep=6 refused=0 failed=0 truncated=0"*"AUDIT lifecycle_stale_close $P 2026-12-08T00:00:00Z applied "*) ok ;; *) bad "C10 the apply summary and audit: $OUT" ;; esac
rm -f "$T/c.writes"; OUT=$(sc "$P" --apply)
[ ! -e "$T/c.writes" ] && ok || bad "C11 a second run moves nothing: $(cat "$T/c.writes" 2>/dev/null)"
[ "$(nlines "$T/gh.calls")" = 0 ] && [ "$(nlines "$T/curl.calls")" = 0 ] && ok || bad "C12 fixture mode makes 0 network calls"
OUT=$(HARNESS="$C" "$DIR/bin/lifecycle-stale-close.sh" "$P" --apply --fixture "$C" 2>&1); RC=$?
[ "$RC" = 3 ] && ok || bad "C13 --apply with --fixture and no stub file is refused (rc 3), got $RC"

# ══ D/E — the prepare pool on fake time ══════════════════════════════════════
# A unit of ticket K ends 30 fake seconds after its start; K in HANG never ends.
CLK="$T/clock"; echo 1000000 > "$CLK"
fnow()   { cat "$CLK"; }
fsleep() { echo $(( $(cat "$CLK") + 1 )) > "$CLK"; }
TPP_NOW_FN=fnow; TPP_SLEEP_FN=fsleep
STARTED=""; STOPPED=""; SH_FILE="$DIR/bin/lib/rt/shards.sh"
declare -A T0=()
pstart() { # the start seam, with the skip rule of bin/lib/rt/shards.sh (_rt_prep_start)
  if triage_prepare_stall_skip "$H" "$P" "$1"; then SKIPPED="$SKIPPED $1"; return 0; fi
  T0[$1]=$(fnow); STARTED="$STARTED $1"; TPP_HANDLE="$1"
}
HANG=""; FAST=""; NOANS=""   # FAST: ends after 1 s. NOANS: ends at once and leaves no prepare answer (the worker died)
palive() {
  case " $HANG " in *" $1 "*) return 0 ;; esac
  case " $NOANS " in *" $1 "*) return 1 ;; esac
  case " $FAST " in *" $1 "*) [ $(( $(fnow) - ${T0[$1]} )) -lt 1 ]; return ;; esac
  [ $(( $(fnow) - ${T0[$1]} )) -lt 30 ]
}
pstop()  { STOPPED="$STOPPED $2"; }
tick()   { # tick <conc> <stall_s> <key…>: one prepare step, then the blame rule as shards.sh calls it
  local conc="$1" stall="$2" k ans=0; shift 2
  STARTED=""; STOPPED=""; SKIPPED=""
  triage_prepare_pool "$conc" "$stall" pstart palive pstop "$@"
  for k in $STARTED; do   # a prepare answer = the unit ended on its own and did not die
    case " $TPP_STALLED $NOANS " in *" $k "*) ;; *) ans=$((ans+1)) ;; esac
  done
  # shellcheck disable=SC2086
  JUDGE=$(triage_prepare_stall_judge "$H" "$P" "$stall" "$#" "$ans" $TPP_STALLED)
}
recs() { local f n=0; for f in "$H/state/triage-shards/$P"/*.prepstall; do [ -f "$f" ] && n=$((n+1)); done; echo "$n"; }

# D — 16 tickets x 30 s, one at a time, stall window 60 s
S0=$(fnow); tick 1 60 $(seq 1 16); S1=$(fnow)
[ "$TPP_DONE" = 16 ] && ok || bad "D1 all 16 tickets must be prepared, got $TPP_DONE"
[ -z "$TPP_STALLED" ] && [ -z "$STOPPED" ] && ok || bad "D2 no ticket may be stopped while the step makes progress: stalled[$TPP_STALLED] stopped[$STOPPED]"
[ $((S1 - S0)) -ge 480 ] && ok || bad "D3 the step ran 480 fake seconds or more, past the old 300 s limit (ran $((S1 - S0)))"
# 4 at a time: 4 rounds of 30 s
S0=$(fnow); tick 4 60 $(seq 1 16); S1=$(fnow)
[ "$TPP_DONE" = 16 ] && [ -z "$TPP_STALLED" ] && [ $((S1 - S0)) -ge 120 ] && [ $((S1 - S0)) -lt 140 ] && ok \
  || bad "D4 4 at a time: 16 prepared in about 120 fake seconds (done $TPP_DONE, stalled[$TPP_STALLED], ran $((S1 - S0)))"
# a stall window of 0 never stops a unit: the hung one is the only one left, so
# the pool is given a clock that ends the hang after 2000 s
HANG="2"; S0=$(fnow)
palive_d5() { [ "$1" = 2 ] && { [ $(( $(fnow) - S0 )) -lt 2000 ]; return; }; palive "$1"; }
triage_prepare_pool 2 0 pstart palive_d5 pstop 1 2 3
[ "$TPP_DONE" = 3 ] && [ -z "$TPP_STALLED" ] && ok || bad "D5 stall window 0 = never stop (done $TPP_DONE, stalled[$TPP_STALLED])"
HANG=""

# E — ticket 3 of 5 never ends
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts"\n' "$T" > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
mkdir -p "$H/state/triage-shards/$P"
HANG="3"
S0=$(fnow); tick 2 60 1 2 3 4 5; S1=$(fnow)
[ "$TPP_DONE" = 4 ] && ok || bad "E1 tickets 1, 2, 4 and 5 are prepared, got done=$TPP_DONE"
[ "$TPP_STALLED" = " 3" ] && [ "$STOPPED" = " 3" ] && ok || bad "E2 only ticket 3 is stopped: stalled[$TPP_STALLED] stopped[$STOPPED]"
[ "$STARTED" = " 1 2 3 4 5" ] && ok || bad "E3 the hung ticket holds one slot only: the others start behind it [$STARTED]"
# 1 and 2 start at 0; 3 and 4 at 30; 5 at 60, ends at 90; the stop comes 60 s after that
[ $((S1 - S0)) -ge 150 ] && [ $((S1 - S0)) -lt 170 ] && ok || bad "E4 ticket 3 is stopped 60 s after the last progress, about 150 s in (ran $((S1 - S0)))"
[ "$(nlines "$T/alerts")" = 0 ] && ok || bad "E5 the first stall of a ticket is no alert, got $(nlines "$T/alerts")"
triage_prepare_stall_skip "$H" "$P" 3 && bad "E6 one stall must not skip the ticket" || ok
tick 2 60 1 2 3 4 5
[ "$TPP_DONE" = 4 ] && [ "$TPP_STALLED" = " 3" ] && ok || bad "E7 tick 2: the same 4 prepared, 3 stopped again (done $TPP_DONE, stalled[$TPP_STALLED])"
[ "$(nlines "$T/alerts")" = 1 ] && ok || bad "E8 the second stall names ticket 3 in 1 alert, got $(nlines "$T/alerts")"
A1=$(cat "$T/alerts" 2>/dev/null)
case "$A1" in "--id prepare-stall:$P:3 --severity warn run-triage $P 3: "*"no progress for 60s on 2 ticks"*) ok ;; *) bad "E9 the alert has the id, the lane, the ticket and the window: $A1" ;; esac
for i in 3 4 5; do tick 2 60 1 2 3 4 5; done
[ "$TPP_DONE" = 4 ] && [ -z "$TPP_STALLED" ] && [ "$SKIPPED" = " 3" ] && [ "$STARTED" = " 1 2 4 5" ] && ok \
  || bad "E10 after 2 stalls ticket 3 is not started and holds nobody (done $TPP_DONE, stalled[$TPP_STALLED], skipped[$SKIPPED], started[$STARTED])"
[ "$(nlines "$T/alerts")" = 1 ] && ok || bad "E11 ticket 3 is named in 1 alert over 5 ticks, got $(nlines "$T/alerts")"
# after the skip window the ticket is tried again, and a prepare that ends removes the record
echo $(( $(fnow) + 86400 )) > "$CLK"
triage_prepare_stall_skip "$H" "$P" 3 && bad "E12 after TRIAGE_PREPARE_STALL_SKIP_S the ticket is tried again" || ok
TRIAGE_PREPARE_STALL_SKIP_S=0 triage_prepare_stall_note "$H" "$P" 9 60; TRIAGE_PREPARE_STALL_SKIP_S=0 triage_prepare_stall_note "$H" "$P" 9 60
TRIAGE_PREPARE_STALL_SKIP_S=0 triage_prepare_stall_skip "$H" "$P" 9 && bad "E13 a skip window of 0 never skips" || ok
triage_prepare_stall_clear "$H" "$P" 3
[ ! -e "$(triage_prepare_stall_file "$H" "$P" 3)" ] && ok || bad "E14 triage_prepare_stall_clear removes the record"
# a tick in which NO ticket was prepared counts against no ticket (the box is slow, not one ticket)
rm -f "$H/state/triage-shards/$P"/*.prepstall
HANG="1 2 3"; rm -f "$T/alerts"; tick 3 60 1 2 3; tick 3 60 1 2 3; tick 3 60 1 2 3
[ "$TPP_DONE" = 0 ] && [ "$TPP_STALLED" = " 1 2 3" ] && [ "$(nlines "$T/alerts")" = 0 ] && [ -z "$SKIPPED" ] && [ "$(recs)" = 0 ] && ok \
  || bad "E15 3 ticks with nothing prepared: no stall record, no alert, no skip (done $TPP_DONE, alerts $(nlines "$T/alerts"), skipped[$SKIPPED], records $(recs))"
[ "$JUDGE" = "prepare stalled for 3 of 3 tickets (0 had a prepare answer; no progress for 60s): the box or a shared read is slow, no ticket is blamed" ] && ok || bad "E15b the tick has one line that says nobody is blamed: [$JUDGE]"
# scenario A — 1 worker dies with no prepare answer, the 15 others stall: a dead worker is not a healthy box
HANG="$(seq -s ' ' 2 16)"; NOANS="1"
tick 20 60 $(seq 1 16); tick 20 60 $(seq 1 16); tick 20 60 $(seq 1 16)
[ "$TPP_DONE" = 1 ] && [ "$(recs)" = 0 ] && [ "$(nlines "$T/alerts")" = 0 ] && [ -z "$SKIPPED" ] && ok \
  || bad "E21 A: 1 died with no answer, 15 stalled, 3 ticks: 0 records, 0 alerts, 0 skips (done $TPP_DONE, records $(recs), alerts $(nlines "$T/alerts"), skipped[$SKIPPED])"
case "$JUDGE" in "prepare stalled for 15 of 16 tickets (0 had a prepare answer;"*"no ticket is blamed") ok ;; *) bad "E22 A: the line names 15 of 16 and 0 answers: [$JUDGE]" ;; esac
# scenario B — 3 end in 1 s with an answer, 13 stall: 13 tickets that stall together are the box, not 13 bad tickets
HANG="$(seq -s ' ' 4 16)"; NOANS=""; FAST="1 2 3"
tick 20 60 $(seq 1 16); tick 20 60 $(seq 1 16); tick 20 60 $(seq 1 16)
[ "$TPP_DONE" = 3 ] && [ "$(recs)" = 0 ] && [ "$(nlines "$T/alerts")" = 0 ] && [ -z "$SKIPPED" ] && ok \
  || bad "E23 B: 3 answered, 13 stalled, 3 ticks: 0 records, 0 alerts, 0 skips (done $TPP_DONE, records $(recs), alerts $(nlines "$T/alerts"), skipped[$SKIPPED])"
case "$JUDGE" in "prepare stalled for 13 of 16 tickets (3 had a prepare answer;"*"no ticket is blamed") ok ;; *) bad "E24 B: the line names 13 of 16 and 3 answers: [$JUDGE]" ;; esac
# the edges of the rule: 2 of 5 stall with 3 answers = blamed; 2 of 4 with 2 answers = not (not fewer than the answered)
HANG="4 5"; FAST=""; tick 5 60 1 2 3 4 5
[ "$(recs)" = 2 ] && [ -z "$JUDGE" ] && ok || bad "E25 2 stalled, 3 answered: both get a record, no line (records $(recs), [$JUDGE])"
rm -f "$H/state/triage-shards/$P"/*.prepstall
HANG="3 4"; tick 4 60 1 2 3 4
[ "$(recs)" = 0 ] && ok || bad "E26 2 stalled, 2 answered: nobody is blamed (records $(recs))"
HANG="5"; TRIAGE_PREPARE_BLAME_MAX=0; tick 5 60 1 2 3 4 5; unset TRIAGE_PREPARE_BLAME_MAX
[ "$(recs)" = 0 ] && ok || bad "E27 TRIAGE_PREPARE_BLAME_MAX=0 never blames a ticket (records $(recs))"
[ "$(triage_prepare_blame_max "$H")" = 2 ] && [ "$(TRIAGE_PREPARE_BLAME_MAX=x triage_prepare_blame_max "$H")" = 2 ] && ok || bad "E28 TRIAGE_PREPARE_BLAME_MAX: fallback 2, junk 2"
HANG=""; FAST=""; NOANS=""
grep -q 'triage_prepare_stall_judge "\$HARNESS" "\$PROJECT" "\$SHARD_PTO"' "$SH_FILE" && ok || bad "E29 the tick must decide the blame through triage_prepare_stall_judge"
# the settings: fallbacks, bounds, and the tick uses them (no fixed 300 s limit left)
[ "$(triage_prepare_stall_s "$H")" = 300 ] && [ "$(TRIAGE_PREPARE_STALL_S=45 triage_prepare_stall_s "$H")" = 45 ] \
  && [ "$(TRIAGE_PREPARE_STALL_S=junk triage_prepare_stall_s "$H")" = 300 ] && [ "$(TRIAGE_PREPARE_STALL_S=99999 triage_prepare_stall_s "$H")" = 3600 ] \
  && ok || bad "E16 TRIAGE_PREPARE_STALL_S: fallback 300, junk 300, top 3600"
[ "$(triage_prepare_stall_skip_s "$H")" = 86400 ] && [ "$(TRIAGE_PREPARE_STALL_SKIP_S=x triage_prepare_stall_skip_s "$H")" = 86400 ] && ok \
  || bad "E17 TRIAGE_PREPARE_STALL_SKIP_S: fallback 86400, junk 86400"
SH="$DIR/bin/lib/rt/shards.sh"
grep -q 'triage_prepare_pool "\$SHARD_CONC" "\$SHARD_PTO" _rt_prep_start _rt_prep_alive _rt_prep_stop' "$SH" && ok || bad "E18 the tick must run its prepare workers through triage_prepare_pool"
{ declare -F triage_shard_prep_timeout >/dev/null || grep -q 'triage_shard_prep_timeout\|_rt_shard_reap' "$SH"; } \
  && bad "E19 the fixed prepare limit (triage_shard_prep_timeout, _rt_shard_reap) must be gone" || ok
for k in TRIAGE_PREPARE_STALL_S:300 TRIAGE_PREPARE_STALL_SKIP_S:86400 TRIAGE_PREPARE_BLAME_MAX:2 TRIAGE_SWEEP_SUPERSEDE:1; do
  [ "$(jq -r '.default' "$DIR/catalog/lanes.d/run-triage.knobs.d/${k%%:*}.json" 2>/dev/null)" = "${k##*:}" ] && ok || bad "E20 knob ${k%%:*} is registered with fallback ${k##*:}"
done

# ══ F — the results sweep: one close-out per ticket ══════════════════════════
# The two functions of bin/lib/rt/scope.sh, taken out of the file as they are.
sed -n '/^rt_unswept_dirs() {/,/^}/p; /^rt_supersede_older_results() {/,/^}/p' "$DIR/bin/lib/rt/scope.sh" > "$T/sweep-fns.sh"
# shellcheck source=/dev/null
. "$T/sweep-fns.sh"
declare -F rt_supersede_older_results >/dev/null && declare -F rt_unswept_dirs >/dev/null && ok || bad "F0 bin/lib/rt/scope.sh must define rt_supersede_older_results and rt_unswept_dirs"
PROJECT=$P; LOG="$H/logs/$P.log"
res() { # res <dir> <seconds-old> <RESULT line> [commented|relayed]
  local d="$H/builds/$1"; mkdir -p "$d"; printf '%s\n' "$3" > "$d/RESULT"; touch -d "@$((NOW - $2))" "$d/RESULT"
  case "${4:-}" in commented) : > "$d/COMMENTED" ;; relayed) : > "$d/RELAYED" ;; esac
}
unc() { local d n=0; for d in "$H/builds/$P"-*/ "$H/builds/pool-$P"-*/; do [ -f "$d/RESULT" ] && [ ! -f "$d/COMMENTED" ] && n=$((n+1)); done; echo "$n"; }
sweep() { # one sweep tick: the supersede step, then what the session does for each dir of the reading list
  local line d
  rt_supersede_older_results
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    d="${line%% :: *}"; printf '%s\n' "${d##*/}" >> "$T/closeouts"; : > "$d/COMMENTED"
  done < <(rt_unswept_dirs)
}
breset() { scratch_rm "$H/builds"; mkdir -p "$H/builds"; rm -f "$T/closeouts"; : > "$LOG"; }

# F1 — (iii) 44 PLANNED dirs and 1 answer. The answer is the OLDEST file: time decides nothing.
breset
for i in $(seq 1 44); do res "$P-TK-4098-remote202612$(printf '%02d' $((i % 28 + 1)))0$((i % 10))0000-$i" $((50000 - i * 100)) "PLANNED stage=plan TK-4098"; done
res "$P-TK-4098-remote20261201080000" 90000 "REVIEW_BLOCKED tier 2 verdict BLOCK"
[ "$(unc)" = 45 ] && ok || bad "F1 fixture: 45 un-commented dirs, got $(unc)"
sweep
[ "$(nlines "$T/closeouts")" = 1 ] && ok || bad "F2 44 PLANNED dirs and 1 answer: 1 close-out after 1 sweep, got $(nlines "$T/closeouts")"
[ "$(cat "$T/closeouts" 2>/dev/null)" = "$P-TK-4098-remote20261201080000" ] && ok || bad "F3 the close-out is for the answer (REVIEW_BLOCKED), also when its file is the oldest: $(cat "$T/closeouts" 2>/dev/null)"
[ "$(unc)" = 0 ] && ok || bad "F4 0 un-commented dirs after 1 sweep, got $(unc)"
grep -q "^superseded (BH-11584): PLANNED is a build step and owes no close-out; $P-TK-4098-remote20261201080000 stays on the sweep list for TK-4098" "$H/builds/$P-TK-4098-remote20261202010000-1/COMMENTED" && ok || bad "F5 a marked dir's COMMENTED says why and names the dir that stays: $(cat "$H/builds/$P-TK-4098-remote20261202010000-1/COMMENTED" 2>/dev/null)"
[ "$(grep -c "results sweep: TK-4098 has 44 PLANNED/CAPPED result dir(s)" "$LOG")" = 1 ] && ok || bad "F6 one log line names the key and the 44 dirs: $(cat "$LOG")"

has() { [ -f "$H/builds/$1/COMMENTED" ]; }
# F7 — (i) REVIEW_BLOCKED written first, CAPPED written second (the later file): the answer keeps its close-out
breset
res "$P-TK-30-remote20261205000000" 900 "REVIEW_BLOCKED tier 2 verdict BLOCK"; res "$P-TK-30-remote20261204000000" 100 "CAPPED stage=review after=7522s"
rt_supersede_older_results
! has "$P-TK-30-remote20261205000000" && has "$P-TK-30-remote20261204000000" && ok || bad "F7 (i) REVIEW_BLOCKED then CAPPED: REVIEW_BLOCKED keeps no COMMENTED, CAPPED gets it"
# F8 — (ii) REVIEW_BLOCKED then BUILD_REFUSED: neither word is PLANNED or CAPPED, neither is marked
breset
res "$P-TK-31-remote20261204000000" 900 "REVIEW_BLOCKED tier 2 verdict BLOCK"; res "$P-TK-31-remote20261205000000" 100 "BUILD_REFUSED no slot"
rt_supersede_older_results
! has "$P-TK-31-remote20261204000000" && ! has "$P-TK-31-remote20261205000000" && [ "$(unc)" = 2 ] && ok || bad "F8 (ii) REVIEW_BLOCKED then BUILD_REFUSED: neither is marked"
# F9 — (iv) a key with only PLANNED / CAPPED dirs keeps the one with the highest name stamp; its file is the OLDEST here
breset
res "$P-TK-32-remote20261203000000" 100 "PLANNED stage=plan TK-32"; res "$P-TK-32-remote20261207000000" 900 "CAPPED stage=review"
res "pool-$P-TK-32-20261205T000000Z" 500 "PLANNED stage=plan TK-32"
rt_supersede_older_results
has "$P-TK-32-remote20261203000000" && has "pool-$P-TK-32-20261205T000000Z" && ! has "$P-TK-32-remote20261207000000" && ok \
  || bad "F9 (iv) only PLANNED/CAPPED dirs: all but the highest name stamp (20261207…) are marked"
sweep
[ "$(cat "$T/closeouts" 2>/dev/null)" = "$P-TK-32-remote20261207000000" ] && [ "$(unc)" = 0 ] && ok || bad "F10 (iv) that ticket still gets 1 close-out, for the kept dir: $(cat "$T/closeouts" 2>/dev/null)"
# F11.. — what the step must not touch
breset
res "$P-TK-10-remote1" 900 "PLANNED stage=plan TK-10"                                       # the only dir of its ticket
res "$P-TK-10.1-remote1" 800 "REVIEW_BLOCKED tier 2"                                        # a child key: its own ticket
res "$P-TK-11-remote1" 900 "PR_OPENED https://github.invalid/pull/9"; res "$P-TK-11-remote2" 100 "CAPPED stage=review"
res "$P-TK-12-remote1" 900 "CAPPED stage=review";               res "$P-TK-12-20261208" 100 "QUEUED_FLY TK-12"
res "$P-TK-13-remote1" 900 "EXECUTE_EMPTY";                     res "$P-TK-13-remote2" 100 "BUILD_DEFERRED after TK-12"
res "$P-TK-14-remote1" 900 "CAPPED stage=review" relayed;       res "pool-$P-TK-14-20261208T000000Z" 100 "CAPPED stage=review"
res "$P-TK-15-remote1" 900 "REVIEW_BLOCKED" commented;          res "$P-TK-15-remote2" 100 "PLANNED stage=plan TK-15"
res "$P-odd_name" 900 "CAPPED stage=review"
rt_supersede_older_results
has "$P-TK-10-remote1" && bad "F11 a lone PLANNED dir is the ticket's only close-out: not marked (and TK-10.1 is another ticket)" || ok
has "$P-TK-10.1-remote1" && bad "F12 a child key's answer is never marked" || ok
! has "$P-TK-11-remote1" && has "$P-TK-11-remote2" && ok || bad "F13 PR_OPENED keeps its close-out; the CAPPED beside it is marked"
has "$P-TK-12-remote1" && ! has "$P-TK-12-20261208" && ok || bad "F14 a QUEUED_FLY stub is never marked; the CAPPED beside it is"
! has "$P-TK-13-remote1" && ! has "$P-TK-13-remote2" && ok || bad "F15 EXECUTE_EMPTY and BUILD_DEFERRED: neither is marked"
has "$P-TK-14-remote1" || has "pool-$P-TK-14-20261208T000000Z" && bad "F16 a RELAYED dir is not touched and is not 'another dir' for its pool copy" || ok
[ "$(cat "$H/builds/$P-TK-15-remote1/COMMENTED")" = "" ] && ! has "$P-TK-15-remote2" && ok || bad "F17 a dir that already has COMMENTED is not rewritten and is not 'another un-commented dir'"
has "$P-odd_name" && bad "F18 a dir whose name has no <KEY>-<stamp> is not touched" || ok
# the kill switch
breset
res "$P-TK-20-remote1" 900 "PLANNED stage=plan TK-20"; res "$P-TK-20-remote2" 100 "REVIEW_BLOCKED tier 2"
TRIAGE_SWEEP_SUPERSEDE=0 rt_supersede_older_results
[ "$(unc)" = 2 ] && ok || bad "F19 TRIAGE_SWEEP_SUPERSEDE=0 marks nothing, got $(unc) un-commented"
grep -q '^    rt_supersede_older_results ' "$DIR/bin/lib/rt/scope.sh" && ok || bad "F20 the results-sweep scope must call rt_supersede_older_results before it makes its reading list"

# ══ G — the close-out alert: once per key per day ════════════════════════════
# The real bin/lane-alert.sh and its state machine. 24 fake hours = 48 ticks of
# 30 minutes: before each tick the id's stored times move 1,800 s into the past.
G="$T/g"
mkdir -p "$G/bin/lib" "$G/logs" "$G/state" "$G/flags" "$G/env" "$G/builds"
for s in beat.sh lane-alert.sh alert-digest.sh alert_family.py; do ln -sf "$DIR/bin/$s" "$G/bin/$s"; done
ln -sf "$DIR/bin/lib/alert-state.sh" "$G/bin/lib/alert-state.sh"
touch "$G/flags/alert-quarantine-disabled" "$G/flags/remediation-disabled"
printf 'CONSOLE_URL=https://console.invalid\nHARNESS_SECRET=fixture-secret-11584\n' > "$G/env/global.env"
# shellcheck source=bin/lib/closeout-overdue.sh
. "$DIR/bin/lib/closeout-overdue.sh"
gd="$G/builds/$P-TK-4098-remote20261201090109"; mkdir -p "$gd"; echo "PLANNED stage=plan TK-4098" > "$gd/RESULT"
touch -d "@$((NOW - 10000))" "$gd/RESULT"
day() { # day [VAR=value]: 48 ticks, prints how many ALERTS.log lines the key has after them
  local i f
  scratch_rm "$G/state/alerts"; : > "$G/logs/ALERTS.log"
  for i in $(seq 1 48); do
    for f in "$G"/state/alerts/*.json; do
      [ -f "$f" ] || continue
      jq -c '.first_seen -= 1800 | .last_seen -= 1800 | .last_notified -= 1800' "$f" > "$f.new" && mv -f "$f.new" "$f"
    done
    ( export HARNESS="$G"; [ -z "${1:-}" ] || export "$1"; closeout_overdue_note "$G" "$P" TK-4098 )
  done
  grep -c "TK-4098 has waited" "$G/logs/ALERTS.log"
}
N=$(day)
[ "$N" = 1 ] && ok || bad "G1 48 ticks in 24 fake hours: the close-out line of one key is written once, got $N"
[ "$(ls "$G/state/alerts" 2>/dev/null | grep -c '^closeout-overdue.*TK-4098.json$')" = 1 ] && ok || bad "G2 the alert went through the id state machine (state/alerts/closeout-overdue…TK-4098.json)"
N=$(day CLOSEOUT_OVERDUE_REMIND_S=21600)
[ "$N" = 4 ] && ok || bad "G3 the interval is the setting: at 21600 s the same day writes 4 lines (the old cadence), got $N"
N=$(day CLOSEOUT_OVERDUE_REMIND_S=junk)
[ "$N" = 1 ] && ok || bad "G4 a value that is not a number reads as 86400, got $N lines"
[ "$(jq -r '"\(.default) \(.min)"' "$DIR/catalog/lanes.d/_lib.orphan-reconcile.knobs.d/CLOSEOUT_OVERDUE_REMIND_S.json" 2>/dev/null)" = "86400 3600" ] \
  && ok || bad "G5 knob CLOSEOUT_OVERDUE_REMIND_S is registered: fallback 86400, floor 3600"

echo "closeout-sweep.bh-11584: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
