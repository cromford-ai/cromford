# >>> after release (BH-5967)
# pool_after_loop_alert <key> <blocker> <stand-downs> <why> — ONE ALERTS line
# when a ticket has stood down on the same blocker DEFER_AFTER_LOOP_ALERT times
# (0 = never). The marker is per (key, blocker); a release removes it.
pool_after_loop_alert() {
  local key="$1" other="$2" n="$3" why="$4" lim mk
  command -v defer_after_loop_n >/dev/null 2>&1 || return 0
  lim=$(defer_after_loop_n)
  [ "$lim" -gt 0 ] && [ "$n" -ge "$lim" ] || return 0
  mkdir -p "$PDIR" 2>/dev/null
  mk="$PDIR/$key.after-loop"
  [ "$( { command -v psr_marker_read >/dev/null 2>&1 && psr_marker_read "$key" after-loop "$mk"; } || cat "$mk" 2>/dev/null)" = "$other" ] && return 0
  printf '%s\n' "$other" > "$mk" 2>/dev/null
  command -v psr_marker_put >/dev/null 2>&1 && { psr_marker_put "$P" "$key" after-loop "$other" || true; }
  HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" "[pool/$P] $key: AFTER LOOP — stood down $n times waiting for $other ($why). The row stays queued and is re-offered the tick $other has no open PR and nothing in flight; this line is said once per blocker (DEFER_AFTER_LOOP_ALERT=$lim). If $other is stuck, that is the thing to move."
}
# pool_after_churned <key> <blocker> — rc 0 when the gate has released <key>
# from <blocker> three or more times in the last 24 h (<key>.after-released).
pool_after_churned() {
  local ro rn rt v
  v=$( { command -v psr_marker_read >/dev/null 2>&1 && psr_marker_read "$1" after-released "$PDIR/$1.after-released"; } || cat "$PDIR/$1.after-released" 2>/dev/null) || return 1
  IFS=$'\t' read -r ro rn rt <<<"$v"
  [ "$ro" = "$2" ] || return 1
  case "$rn" in ''|*[!0-9]*) return 1 ;; esac
  case "$rt" in ''|*[!0-9]*) return 1 ;; esac
  [ "$rn" -ge 3 ] && [ $(( $(date -u +%s) - rt )) -lt 86400 ]
}
# pool_key_slice_merged <key> — rc 0 when a local build record for <key>
# (builds/pool-<P>-<key>-*/RESULT or builds/<P>-<key>-*/RESULT, the record
# names mc_record_for reads) has line 1 `PR_CREATED <url>` and that url is a line of
# state/merge-sweep-done.txt, which both merge lanes write on a merge. rc 1
# otherwise. Local files only, no network read.
pool_key_slice_merged() {
  local key="$1" f url done="$HARNESS/state/merge-sweep-done.txt"
  [ -n "$key" ] && [ -r "$done" ] || return 1
  for f in "$HARNESS/builds/pool-$P-$key-"*/RESULT "$HARNESS/builds/$P-$key-"*/RESULT; do
    [ -r "$f" ] || continue
    url=$(head -n 1 "$f" 2>/dev/null)
    case "$url" in "PR_CREATED https://"*) url="${url#PR_CREATED }"; url="${url%% *}" ;; *) continue ;; esac
    grep -qxF "$url" "$done" && return 0
  done
  return 1
}
# pool_after_open <blocker-key> — rc 0 when the blocker still holds: it is in
# flight in this pool (a pool json or a queue file names it, or its queue row is
# queued/claimed), or an open PR is on its branch, on a `-r<N>` re-run branch, or
# titled `<KEY>:` (BH-6671). rc 1 when it is done. rc 2 when a PR read did not
# answer: the row waits, it is not released on silence.
# A key this tick already handed to spawn_one is in flight too (TICK_KEYS):
# spawn_one runs in the background and moves the queue file away BEFORE it
# writes the pool json, so for that moment neither file names the key, and a
# later row in the same tick that waits on it would read it as done.
# A QUEUED BLOCKER WHOSE SLICE MERGED IS NOT IN FLIGHT (BH-7731). A multi-slice
# ticket stays open after a slice merges, and its next slice is queued but not
# built. A queue file or a `queued` row then held every sibling until the
# 360-min ceiling. When pool_key_slice_merged says the key's build PR merged,
# a queued (not claimed) blocker is judged by its PR reads alone.
# _PAO_WHY (BH-9440) names why rc 0 held: running (spawned this tick, a pool
# json, or a claimed row), queued (a queue file or a queued row, nothing
# built yet) or pr (an open PR). pool_after_gate releases at the ceiling onto
# a queued-only blocker, never onto a running one or an open PR.
pool_after_open() {
  local other="$1" st queued=0
  _PAO_WHY=""
  case "${TICK_KEYS:-}" in *" $other "*) _PAO_WHY=running; return 0 ;; esac
  grep -lsE "\"key\": *\"$other\"" "$POOL"/*.json >/dev/null 2>&1 && { _PAO_WHY=running; return 0; }
  [ -e "$QDIR/$other.json" ] && queued=1
  # BH-7706: the tick read the queued and claimed rows once (pdc_queue_prime).
  # From a complete listing a key that is absent is neither; any other listing
  # leaves the per-key read below.
  if [ "${_PDC_QOK:-0}" = 1 ]; then
    case "${_PDC_QSTATE[$other]:-}" in claimed) _PAO_WHY=running; return 0 ;; queued) queued=1 ;; esac
  elif command -v queue_status >/dev/null 2>&1; then
    st=$(queue_status "$P" "$other" 2>/dev/null) || st=""
    case "$st" in claimed) _PAO_WHY=running; return 0 ;; queued) queued=1 ;; esac
  fi
  [ "$queued" = 1 ] && ! pool_key_slice_merged "$other" && { _PAO_WHY=queued; return 0; }
  pr_exists_for_key_rest "$other"
  case $? in 0) _PAO_WHY=pr; return 0 ;; 1) ;; *) return 2 ;; esac
  pr_open_for_key_any_rest "$other"
  case $? in 0) _PAO_WHY=pr; return 0 ;; 1) return 1 ;; *) return 2 ;; esac
}
# pool_after_cycle <key> — rc 0 and the cycle's byte-smallest key when the
# `after` chain from <key> through this pool's queue files comes back to <key>
# (BH-A waits for BH-B, BH-B for BH-A; or longer). bin/plan-after.sh's MUTUAL
# rule, applied to the pool: the byte-smallest key of the cycle goes first, so
# a cycle can never hold every member for ever (review of 99682a0c6). The walk
# stops after 20 hops; rc 1 when there is no cycle back to <key>.
pool_after_cycle() {
  local key="$1" k="$1" n=0 seen=" " nxt
  while [ "$n" -lt 20 ]; do
    nxt=$(jq -r '.after // empty' "$QDIR/$k.json" 2>/dev/null)
    [ -n "$nxt" ] || return 1
    seen="$seen$k "
    [ "$nxt" = "$key" ] && { printf '%s\n' $seen | LC_ALL=C sort | head -n 1; return 0; }
    case "$seen" in *" $nxt "*) return 1 ;; esac
    k="$nxt"; n=$((n + 1))
  done
  return 1
}
# pool_cheap_list <key> <job-file> — BH-9440: a FIRST LIST for a queued row
# that has none. bin/sibling-serial.sh holds a part "on (no pre-plan list)" when
# its list or its sibling's is missing, and a plain queued pool row never got
# one: bin/planned-files-cheap.sh ran only for preplan-candidates rows. So,
# before the sibling-serial check, a key with no plans-dir list, no build list
# and no pre-plan index list gets the cheap list on its FREE tiers
# (PLANNED_FILES_FREE_ONLY=1: ticket body and codegraph, never the model).
# Once per key per POOL_CHEAP_LIST_TTL_S (fly-pool knob, default 21600 s): the
# marker state/pool-marks/<p>/<K>.cheap-at is written BEFORE the run, so a run
# that finds nothing is not retried every tick. Each write deletes the markers
# older than the TTL: they read as expired, so the directory does not grow. A queue row that carries `.body`
# hands it over (an in-app board has no issue to read).
pool_cheap_list() {
  local k="$1" jf="$2" mf ttl now at b d ev
  [ -x "$HARNESS/bin/planned-files-cheap.sh" ] || return 0
  [[ "$k" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || return 0
  [ -s "$HARNESS/plans/$P-$k/planned-files.txt" ] && return 0
  for d in "$HARNESS/builds/$P-$k-"* "$HARNESS/builds/pool-$P-$k-"*; do
    [ -s "$d/planned-files.txt" ] || [ -s "$d/touch-files.txt" ] && return 0
  done
  mf="$PMARKS/$k.cheap-at"; now=$(date -u +%s)
  # POOL_CHEAP_LIST_TTL_S: catalog/lanes.d/fly-pool.knobs.d; 21600 is its fallback.
  ttl="${POOL_CHEAP_LIST_TTL_S:-21600}"; case "$ttl" in ''|*[!0-9]*) ttl=21600 ;; esac
  at=$(cat "$mf" 2>/dev/null); case "$at" in ''|*[!0-9]*) at=0 ;; esac
  [ $(( now - at )) -lt "$ttl" ] && return 0
  if command -v preplan_planned_files >/dev/null 2>&1 \
     && [ -n "$(preplan_planned_files "$HARNESS" "$P" "$k" 2>/dev/null)" ]; then
    return 0
  fi
  mkdir -p "$PMARKS" 2>/dev/null
  find "$PMARKS" -maxdepth 1 -type f -name '*.cheap-at' -mmin "+$(( ttl / 60 + 1 ))" -delete 2>/dev/null
  printf '%s\n' "$now" > "$mf" 2>/dev/null
  b=""
  if [ -n "$(jq -r '.body // empty' "$jf" 2>/dev/null | head -c 1)" ]; then
    b="$PMARKS/.$k.cheap-body"; jq -r '.body' "$jf" > "$b" 2>/dev/null || b=""
  fi
  ev=(GH_TOKEN="${POOL_SLUG_TOK:-${GH_TOKEN:-}}" HARNESS="$HARNESS" PLANNED_FILES_FREE_ONLY=1)
  [ -n "$b" ] && ev+=(PLANNED_FILES_BODY_FILE="$b")
  env "${ev[@]}" "$HARNESS/bin/planned-files-cheap.sh" "$P" "$k" >/dev/null 2>&1 || :
  [ -n "$b" ] && rm -f "$b"
  if [ -s "$HARNESS/plans/$P-$k/planned-files.txt" ]; then
    say "$k: cheap first list written ($(head -n 1 "$HARNESS/plans/$P-$k/planned-files.txt"), $(( $(grep -c . "$HARNESS/plans/$P-$k/planned-files.txt") - 1 )) path(s))"
  else
    say "$k: cheap first list found no path — next try in ${ttl}s"
  fi
  return 0
}
# pool_after_stuck_alert <blocker> <key> <min> <max> — BH-9440: one alert line
# per blocker per UTC day while rows wait on it past POOL_AFTER_MAX_MIN. The
# day marker state/pool-marks/<p>/<blocker>.after-stuck holds the UTC date of
# the last line; one overwritten line per blocker, and each write deletes the
# markers older than 2 days, so it does not grow.
pool_after_stuck_alert() {
  local other="$1" key="$2" m="$3" max="$4" day mf
  day=$(date -u +%F); mf="$PMARKS/$other.after-stuck"
  [ "$(cat "$mf" 2>/dev/null)" = "$day" ] && return 0
  mkdir -p "$PMARKS" 2>/dev/null
  find "$PMARKS" -maxdepth 1 -type f -name '*.after-stuck' -mtime +2 -delete 2>/dev/null
  printf '%s\n' "$day" > "$mf" 2>/dev/null
  HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" --severity warn --id "pool-after-stuck-$P-$other-$day" --project "$P" \
    "[pool/$P] AFTER STUCK — $other holds $key past POOL_AFTER_MAX_MIN ($m min, ceiling $max); $other is still in flight or its PR is open, so the hold stays. $other is the thing to move." >/dev/null 2>&1 || true
}
# pool_after_gate <job-file> <key> <ticket-id> — rc 0 go on to the other gates,
# rc 1 skip this tick. A row with no `after` passes untouched. A row is
# RELEASED here, in this tick, when its blocker is done, when it is the
# byte-smallest key of a wait cycle, or when it has waited POOL_AFTER_MAX_MIN
# (default 360, the PLAN_AFTER_MAX_MIN ceiling; one alert) AND its blocker is
# only queued or its PR read did not answer. A blocker that is live (running,
# or its PR is open)
# is never released onto at the ceiling: the hold stays, and
# pool_after_stuck_alert names the blocker once per UTC day (BH-9440). A release is a fresh
# queue row with `after` dropped and the deferral count reset to 0, so the
# ticket is offered on the tick its blocker merges, not after a resolver pass.
# THE THIRD RELEASE FOR THE SAME BLOCKER IN 24 H KEEPS THE COUNT: a blocker this
# gate cannot see in flight would otherwise release the row every tick, the
# machine would stand down again, and the reset would keep it under
# JOBS_QUEUE_DEFER_MAX and DEFER_AFTER_LOOP_ALERT for ever (review of 99682a0c6).
pool_after_gate() {
  local JF="$1" KEY="$2" TICKET="$3" other rc att now sf so st age max why="" cyc rf ro rn rt keep d v prc sb="" on="" meta
  other=$(jq -r '.after // empty' "$JF" 2>/dev/null)
  [ -n "$other" ] || return 0
  # BH-9922: what the wait collides on (the reap's `after_on`), said at the end
  # of each skip line, so an operator sees why a row waits behind its blocker.
  on=$(jq -r '.after_on // empty' "$JF" 2>/dev/null | head -c 200)
  on="${on:+; collides on $on}"
  now=$(date -u +%s)
  # The wait's clock: <key>.after-since holds "<blocker>\t<epoch>", started on
  # the first held tick for that blocker.
  sf="$PDIR/$KEY.after-since"; so=""; st=""
  v=$( { command -v psr_marker_read >/dev/null 2>&1 && psr_marker_read "$KEY" after-since "$sf"; } || cat "$sf" 2>/dev/null) && IFS=$'\t' read -r so st <<<"$v"
  case "$st" in ''|*[!0-9]*) st="" ;; esac
  if [ "$so" != "$other" ] || [ -z "$st" ]; then
    mkdir -p "$PDIR" 2>/dev/null; printf '%s\t%s\n' "$other" "$now" > "$sf"; st="$now"
    command -v psr_marker_put >/dev/null 2>&1 && { psr_marker_put "$P" "$KEY" after-since "$other"$'\t'"$now" || true; }
  fi
  age=$(( now - st ))
  max="${POOL_AFTER_MAX_MIN:-360}"; case "$max" in ''|*[!0-9]*) max=360 ;; esac
  if cyc=$(pool_after_cycle "$KEY"); then
    if [ "$cyc" != "$KEY" ]; then
      say "skipping $KEY: waits for $other in a wait cycle; $cyc, the byte-smallest key, goes first — no machine"; return 1
    fi
    why="mutual: $KEY is the byte-smallest key of a wait cycle through $other"
  else
    pool_after_open "$other"; rc=$?
    case "$rc" in
      1) why="$other is done (no open PR, nothing in flight)" ;;
      0) # BH-9440: a LIVE blocker (running, or its PR is open) is never
         # released onto at the ceiling: 6 of 24 ceiling releases on
         # project-6 conflicted. Past the ceiling the hold stays and ONE alert
         # per blocker per UTC day names the blocker as the thing to move. A
         # blocker that is only queued (no build, no PR) releases as before.
         # BH-9922: a blocker PR that is open, green on every check run and in
         # the merge queue is stacked on (the BH-1174 stack_base path), so the
         # row builds on that PR's head now instead of waiting for the merge.
         if [ "${_PAO_WHY:-}" = pr ] && command -v pool_after_stack_ready >/dev/null 2>&1 \
            && pool_after_stack_ready "$JF" "$other"; then
           why="stack: $other's PR #$_PAS_PR is green and in the merge queue (stack_base $_PAS_REF)"; sb="$_PAS_REF"
         elif [ "$max" -gt 0 ] && [ "$age" -ge $(( max * 60 )) ]; then
           # A queued blocker may be a re-run whose PR is still open: read it.
           if [ "${_PAO_WHY:-}" = queued ]; then
             pr_exists_for_key_rest "$other"; prc=$?
             [ "$prc" = 1 ] && { pr_open_for_key_any_rest "$other"; prc=$?; }
             [ "$prc" = 0 ] && _PAO_WHY=pr
           fi
           if [ "${_PAO_WHY:-}" = queued ]; then
             why="ceiling: held $((age / 60)) min for $other (POOL_AFTER_MAX_MIN=$max)"
             HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" "[pool/$P] $KEY: AFTER CEILING — waited $((age / 60)) min for $other (POOL_AFTER_MAX_MIN=$max); $other is only queued (no build, no open PR), so the hold is released and the ticket is offered again; its machine re-checks the overlap. If $other is stuck, that is the thing to move."
           else
             pool_after_stuck_alert "$other" "$KEY" "$((age / 60))" "$max"
             say "skipping $KEY: waits for $other past the ceiling ($((age / 60)) min, POOL_AFTER_MAX_MIN=$max); $other is still in flight or its PR is open — no machine$on"; return 1
           fi
         else
           say "skipping $KEY: waits for $other (still in flight or its PR is open) — no machine$on"; return 1
         fi ;;
      *) if [ "$max" -gt 0 ] && [ "$age" -ge $(( max * 60 )) ]; then
           # The blocker's state is unknown (its PR read did not answer): the
           # ceiling releases as before, and the machine re-checks the overlap.
           why="ceiling: held $((age / 60)) min for $other (POOL_AFTER_MAX_MIN=$max)"
           HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" "[pool/$P] $KEY: AFTER CEILING — waited $((age / 60)) min for $other (POOL_AFTER_MAX_MIN=$max), and the PR read of $other did not answer, so the hold is released and the ticket is offered again; its machine re-checks the overlap. If $other is stuck, that is the thing to move."
         else
           say "skipping $KEY: waits for $other, and its PR read did not answer — retried next tick$on"; return 1
         fi ;;
    esac
  fi
  # The release count for this blocker in the last 24 h.
  rf="$PDIR/$KEY.after-released"; ro=""; rn=0; rt=0
  v=$( { command -v psr_marker_read >/dev/null 2>&1 && psr_marker_read "$KEY" after-released "$rf"; } || cat "$rf" 2>/dev/null) && IFS=$'\t' read -r ro rn rt <<<"$v"
  case "$rn" in ''|*[!0-9]*) rn=0 ;; esac; case "$rt" in ''|*[!0-9]*) rt=0 ;; esac
  # A new blocker, or a 24 h window that ran out, starts the count again, and
  # only then may the AFTER LOOP page speak again for this row. Within the
  # window the marker stays, so the page is said once however many release
  # cycles there are (review of 22e7719c5).
  # (A new blocker needs no removal: the marker names its blocker, and
  # pool_after_loop_alert speaks for any other one.)
  if [ "$ro" != "$other" ]; then
    rn=0; rt="$now"
  elif [ $(( now - rt )) -ge 86400 ]; then
    rn=0; rt="$now"; rm -f "$PDIR/$KEY.after-loop" 2>/dev/null
    command -v psr_marker_clear >/dev/null 2>&1 && { psr_marker_clear "$P" "$KEY" after-loop || true; }
  fi
  d=$(jq -r '.deferrals // 0' "$JF" 2>/dev/null); case "$d" in ''|*[!0-9]*) d=0 ;; esac
  keep=0; [ "$rn" -ge 2 ] && keep=1
  [ "$keep" = 1 ] || d=0
  att=$(jq -r '.attempt // 0' "$JF" 2>/dev/null); case "$att" in ''|*[!0-9]*) att=0 ;; esac
  # BH-9922: the board ticket is read before a release. An archived, done,
  # paused or deleted ticket ends the row here, with no machine.
  if command -v pool_ticket_live_gate >/dev/null 2>&1 && ! pool_ticket_live_gate "$JF" "$KEY" "$TICKET" release; then return 1; fi
  meta=$(jq -nc --argjson d "$d" --arg sb "$sb" '{deferrals:$d} + (if $sb == "" then {} else {stack_base:$sb} end)')
  if QROW requeue "$KEY" "released: $why" "$att" "$meta" "$TICKET"; then
    :
  else
    say "$KEY: released ($why), but the ticket was abandoned by an operator — not re-offered"
    rm -f "$JF"
    return 1
  fi
  jq -c --argjson d "$d" --arg sb "$sb" 'del(.after, .after_on) | .deferrals = $d | (if $sb == "" then . else .stack_base = $sb end)' "$JF" > "$JF.tmp" 2>/dev/null && mv -f "$JF.tmp" "$JF"
  rm -f "$JF.tmp" "$sf" 2>/dev/null
  # A stack release marks the key's newest record released, or dfs_stop_check
  # holds the row again on the same open PR (bin/lib/defer-after-stop.sh).
  [ -n "$sb" ] && command -v dfs_mark_released >/dev/null 2>&1 && { dfs_mark_released "$P" "$KEY" || true; }
  command -v psr_marker_clear >/dev/null 2>&1 && { psr_marker_clear "$P" "$KEY" after-since || true; }
  printf '%s\t%s\t%s\n' "$other" "$((rn + 1))" "$rt" > "$rf" 2>/dev/null
  command -v psr_marker_put >/dev/null 2>&1 && { psr_marker_put "$P" "$KEY" after-released "$other"$'\t'"$((rn + 1))"$'\t'"$rt" || true; }
  if [ "$keep" = 1 ]; then
    say "RELEASED $KEY: $why — re-offered this tick with a fresh row; release $((rn + 1)) for $other in 24 h, so deferrals stay at $d"
  else
    say "RELEASED $KEY: $why — re-offered this tick with a fresh row, deferrals reset to 0"
  fi
  return 0
}
# <<< after release (BH-5967)
