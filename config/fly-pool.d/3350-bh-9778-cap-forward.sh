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
pool_cap_forward() {
  local rl="${1:-}" bf="${2:-}" sig stage cap tree prog after sf keep days on now cut dec act alert why n hrs csd csf cst swept
  PCF_DIRECTIVE=""; PCF_ACTION=offer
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
  # The row goes in before the decision is acted on: a crash after this line
  # still counts the round.
  printf '%s\t%s\t%s\t%s\t%s\t%s\t0\n' "$now" "$stage" "$cap" "$tree" "$prog" "$after" >> "$csf"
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
  say "CAP SIGNATURE $KEY: stage=$stage cap=${cap}s tree=${tree:0:12} progress=$prog — $act ($why)"
  return 0
}
# <<< pool cap forward
