# >>> pool cap forward (BH-9778)
# The hub half of bin/lib/pool-cap-forward.sh. pool_stage_reoffer's CAPPED arm
# calls pool_cap_forward once, before the requeue:
#
#   pool_cap_forward <RESULT line> <brief.md>
#     Reads the brief's `- cap-signature:` line (bin/lib/pool-stage.sh writes it
#     at the cap). No line, or a malformed one (an older machine): nothing is
#     written and PCF_ACTION stays `offer`, so the re-offer is today's.
#     Else: drops the key's rows older than POOL_CAP_SIG_RETAIN_DAYS, decides
#     with pcf_decide over the key's earlier rows, appends this round's row
#     to state/pool-cap-sigs/<p>/<KEY>.cap-sigs (box-local, its own dir: not a
#     pool row, catalog/state-paths.d/9778-pool-cap-sigs.json), and keeps the
#     newest POOL_CAP_SIG_KEEP.
#     The first repeat of a stage+cap+tree writes ONE alert line (the cap twin
#     of BH-9437's same-red rule) and marks the row alerted=1; the alert stops
#     nothing. A forward sets PCF_DIRECTIVE=`cap-forward: gate tree=<tree>`,
#     which the caller puts first in cap_brief, ahead of the byte cut; the next
#     machine then skips EXECUTE when its adopted head has that tree.
#     .cap-sigs files untouched for POOL_CAP_SIG_RETAIN_DAYS are deleted here,
#     with one say line that counts them.
#
# Knobs (catalog/lanes.d/fly-pool.knobs.d/): POOL_CAP_FORWARD (row
# lane.fly-pool.<p>.pool_cap_forward, 1 = on, 0 = offer as today and still
# record and alert), POOL_CAP_SIG_KEEP (8) and POOL_CAP_SIG_RETAIN_DAYS (14).
# The literals below are the documented fallbacks of those rows.
#
# BH-11583, slice 2b. A third argument names the round's milestone ledger
# (milestones.tsv in the hub build dir). A row gets a 10th field (the
# round's STRONG milestone count) and an 11th (the ledger's id) when the count
# is known; an unknown round keeps the 7-field row.
# POOL_NO_MILESTONE_ROUNDS_MAX capped rounds in a row with a count of 0 park
# the key the way the gate-retry park does (row
# lane.fly-pool.<p>.pool_no_milestone_rounds_max, fallback 2, 0 = off). A
# round with no ledger, an unreadable one or another round's is unknown and
# never counts as 0. A gate round is not counted here (the gate-retry rule owns
# it). Each park appends a marker row (pcf_park_row), so the round after a
# person's requeue is counted from 1 again.
pool_cap_forward() {
  local rl="${1:-}" bf="${2:-}" lf="${3:-}" nstrong=- nid=- nmax nact=offer nrun=0 sig stage cap tree prog after sf keep days on now cut dec act alert why n hrs csd csf cst swept
  local gl="" gstep=gate gcause=unknown gtree="" gwork=unknown gid="" gdone=0 gtot=unknown glens=none gmax gact="" gtry=1 gextra="" grec=""
  PCF_DIRECTIVE=""; PCF_ACTION=offer; PCF_PARK_WHY=""; PCF_PARK_KIND=gate-retry
  command -v pcf_parse >/dev/null 2>&1 || . "$HARNESS/bin/lib/pool-cap-forward.sh" 2>/dev/null || return 0
  sig=$(pcf_parse "$bf") || return 0
  read -r stage cap tree prog <<< "$sig"
  after=$(printf '%s' "$rl" | sed -nE 's/.* after=([0-9]+)s.*/\1/p' | head -1); [ -n "$after" ] || after=0
  keep="${POOL_CAP_SIG_KEEP:-8}"; [[ "$keep" =~ ^[0-9]+$ ]] && [ "$keep" -ge 1 ] || keep=8
  days="${POOL_CAP_SIG_RETAIN_DAYS:-14}"; [[ "$days" =~ ^[0-9]+$ ]] && [ "$days" -ge 1 ] || days=14
  on="${POOL_CAP_FORWARD:-1}"; [ "$on" = 0 ] || on=1
  # PCF_NOW is the suites' clock seam (tests/pool-cap-forward.bh-9778-test.sh), not a knob.
  now="${PCF_NOW-}"; [[ "$now" =~ ^[0-9]+$ ]] || now=$(date +%s)
  cut=$(( now - days * 86400 ))
  csd="$HARNESS/state/pool-cap-sigs/$P"
  mkdir -p "$csd" 2>/dev/null || return 0
  csf="$csd/$KEY.cap-sigs"
  # Retention, before the decision: an old round is not a repeat.
  swept=$(find "$csd" -maxdepth 1 -name '*.cap-sigs' ! -name "$KEY.cap-sigs" -mtime +"$days" -print -delete 2>/dev/null | grep -c .)
  [ "${swept:-0}" -gt 0 ] && say "cap-sigs retention: deleted $swept cap-sigs file(s) untouched for ${days} days"
  if [ -f "$csf" ]; then
    cst="$csf.tmp.$$"
    awk -F'\t' -v c="$cut" 'NF >= 7 && $1 + 0 >= c' "$csf" > "$cst" 2>/dev/null && mv -f "$cst" "$csf" || rm -f "$cst"
  fi
  dec=$(pcf_decide "$stage" "$cap" "$tree" "$prog" "$csf" "$on")
  read -r act alert why <<< "$dec"
  # BH-11583: a gate-only retry. The decision reads the rows BEFORE this
  # round's row. A gate-retry line for another tree than the signature is a
  # doubt: no lens is carried and the completed files count as 0.
  if [ "$stage" = gate ]; then
    alert=0
    if gl=$(pcf_gate_parse "$bf"); then
      read -r gstep gcause gtree gwork gdone gtot glens <<< "$gl"
      [ "$gtree" = "$tree" ] || { gwork=unknown; gdone=0; gtot=unknown; glens=none; }
    fi
    # What is compared between tries: the branch's own work (it does not
    # change when only the base moved), else the tree.
    gid="$gwork"; [ "$gid" != unknown ] || gid="$tree"
    gmax="${POOL_GATE_RETRY_MAX:-2}"; [[ "$gmax" =~ ^[0-9]+$ ]] && [ "$gmax" -ge 1 ] && [ "$gmax" -le 5 ] || gmax=2
    read -r gact gtry <<< "$(pcf_gate_decide "$gid" "$gdone" "$csf" "$gmax")"
    gextra=$'\t'"$gdone"$'\t'"$gid"$'\t-\t-'
  else
    read -r nstrong nid <<< "$(pcf_ledger_strong "$lf" "$csf")"
    nmax="${POOL_NO_MILESTONE_ROUNDS_MAX:-2}"; [[ "$nmax" =~ ^[0-9]+$ ]] && [ "$nmax" -le 10 ] || nmax=2
    # The file keeps $keep rows (POOL_CAP_SIG_KEEP), so a run is at most
    # keep + 1 rounds: a larger limit could never park.
    [ "$nmax" -le $(( keep + 1 )) ] || nmax=$(( keep + 1 ))
    read -r nact nrun <<< "$(pcf_nm_decide "$nstrong" "$csf" "$nmax")"
    # An unknown round keeps the 7-field row of BH-9778: pcf_nm_decide reads a
    # row with no 10th field as unknown.
    [ "${nstrong:--}" = - ] || gextra=$'\t-\t-\t'"$nstrong"$'\t'"${nid:--}"
  fi
  # The row goes in before the decision is acted on: a crash after this line
  # still counts the round.
  printf '%s\t%s\t%s\t%s\t%s\t%s\t0%s\n' "$now" "$stage" "$cap" "$tree" "$prog" "$after" "$gextra" >> "$csf"
  if [ "$alert" = 1 ]; then
    n=$(grep -c . "$csf"); hrs=$(awk -F'\t' '{ s += $6 } END { printf "%.1f", s / 3600 }' "$csf")
    HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" --id "pool-cap-repeat-$P-$KEY" --project "$P" \
      "[pool/$P] $KEY: the same soft cap twice — stage $stage, cap ${cap}s, tree ${tree:0:12}: $n capped round(s), $hrs runner hours. $([ "$act" = forward ] && echo "No third identical round is offered: the head goes to the gate stage." || echo "Re-offered as before ($why).") The ticket is not stopped (BH-9778)."
    # The alert is written before the mark, so a crash between them repeats the
    # line once and never loses it.
    cst="$csf.tmp.$$"
    awk -F'\t' -v OFS='\t' -v n="$(grep -c . "$csf")" 'NR == n { $7 = 1 } { print }' "$csf" > "$cst" 2>/dev/null && mv -f "$cst" "$csf" || rm -f "$cst"
  fi
  cst="$csf.tmp.$$"
  tail -n "$keep" "$csf" > "$cst" 2>/dev/null && mv -f "$cst" "$csf" || rm -f "$cst"
  PCF_ACTION="$act"
  [ "$act" = forward ] && PCF_DIRECTIVE="cap-forward: gate tree=$tree"
  if [ "$stage" = gate ]; then
    if [ "$gact" = park ]; then
      # A PARK IS NEVER A PASS and not a review finding: the queue row is
      # closed FAILED with this reason (pool_stage_reoffer), nothing is
      # requeued, and ONE alert names the cause so a host fault reads as one.
      PCF_ACTION=park; PCF_DIRECTIVE=""
      PCF_PARK_WHY="gate-retry park: the pre-PR gate could not run on $gtry gate-only tries in a row with no new progress (same work ${gid:0:16}, tree ${tree:0:12}, completed test files $gdone/$gtot) — step=$gstep cause=$gcause"
      HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" --id "pool-gate-retry-park-$P-$KEY" --project "$P" \
        "[pool/$P] $KEY: GATE-RETRY PARK — the pre-PR gate could not run on $gtry gate-only tries in a row with no new progress: step=$gstep cause=$gcause tree=${tree:0:12} work=${gid:0:16} files=$gdone/$gtot. This is a could-not-run of the gate, not a finding against the code, and not a pass. The branch is pushed and nothing is requeued: no further paid try starts until the cause is fixed (a host or environment fault needs a host fix) and a person requeues the ticket. Row lane.fly-pool.$P.pool_gate_retry_max (now $gmax)."
    elif [ "$act" = forward ]; then
      PCF_DIRECTIVE="cap-forward: gate tree=$tree lenses=$glens"
      # BH-11583 (slice 2c): the record that holds the lens artifacts, by the
      # machine and the build dir of THIS round's pool record. Only when the
      # reap read the result from that record; else no line and each lens runs.
      grec=$(pcf_record_line "$glens" "${RES_FROM_RECORD:-0}" "${MID:-}" "${RECINFO:-}")
      [ -z "$grec" ] || PCF_DIRECTIVE="$PCF_DIRECTIVE"$'\n'"$grec"
    fi
    [ "$PCF_ACTION" != park ] || pcf_park_row "$now" "$cap" "$tree" >> "$csf"
    say "GATE RETRY $KEY: try $gtry of $gmax with no new progress, tree=${tree:0:12} files=$gdone/$gtot cause=$gcause lenses=$glens — ${PCF_ACTION}"
  fi
  if [ "$nact" = park ]; then
    # The same park as the gate-retry one: never a pass, never a finding.
    PCF_ACTION=park; PCF_DIRECTIVE=""; PCF_PARK_KIND=no-milestone
    PCF_PARK_WHY="no-milestone park: $nrun capped rounds in a row with no strong milestone (no step commit, no completed test file, no plan, no review verdict) — last stage=$stage window=${cap}s tree=${tree:0:12}"
    HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" --id "pool-no-milestone-park-$P-$KEY" --project "$P" \
      "[pool/$P] $KEY: NO-MILESTONE PARK — $nrun capped rounds in a row ended with no strong milestone (no step commit, no completed test file, no plan, no review verdict): last stage=$stage window=${cap}s tree=${tree:0:12}. This is a record that the rounds made no progress, not a finding against the code, and not a pass. The branch is pushed and nothing is requeued: no further paid round starts until a person reads the build's brief and log and requeues the ticket. Row lane.fly-pool.$P.pool_no_milestone_rounds_max (now $nmax, 0 = off)."
    pcf_park_row "$now" "$cap" "$tree" >> "$csf"
  fi
  # Note 3 of the #11609 review: a round with a strong milestone has no run to print.
  [ "$stage" = gate ] || say "ROUND MILESTONES $KEY: stage=$stage strong=$nstrong — $(if [ "$nstrong" = - ]; then echo "unknown (no ledger of this round), not counted"; elif [ "$nstrong" != 0 ]; then echo "strong=$nstrong, count reset"; else echo "round $nrun of $nmax with none"; fi) — $nact"
  say "CAP SIGNATURE $KEY: stage=$stage cap=${cap}s tree=${tree:0:12} progress=$prog — $PCF_ACTION ($why)"
  return 0
}
# <<< pool cap forward
