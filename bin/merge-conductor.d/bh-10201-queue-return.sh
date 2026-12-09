# shellcheck shell=bash
# bin/merge-conductor.d/bh-10201-queue-return.sh - A PR THAT LEFT THE MERGE
# QUEUE IS ON RECORD, AND ONE PERSON IS TOLD WHEN IT DOES NOT COME BACK
# (BH-10201). Sourced by bin/merge-conductor.sh (the BH-7453 fragment block);
# functions only, no side effect at source time. No LLM call anywhere here.
#
# WHY. #10134 was queued by a person at 21:28Z on 2026-11-25. A builder pushed
# its branch at 23:10Z, Mergify dequeued it, and the settle arm removed the
# merge-queue label. The lane approved the new head at 23:24Z. The READY arm
# then held it at the lead fence (BH-1606) with no row, no alert and no new
# comment (a hold comment is one per PR and kind, not per head). Nobody knew for
# 9.5 hours. No record keyed on the PR said "this PR was in the queue".
#
# WHAT THIS DOES NOT DO: it never puts a PR in the queue. The conductor has one
# door for that, and each door holds gates: the re-entry arm for the same head
# (the BH-6161 pre-queue gate, the CR hold, the culprit marks) and the READY
# arm for a new head (the lead fence, the block gate, the client approval gate,
# the migration, prod-red and e2e-red holds). A requeue from here would go
# round all of them. So this fragment keeps the RECORD and does the TELLING.
#
# THE RECORD. One jobs-ledger row, kind `queue_return`, key `<slug>#<num>`,
# written where the settle arm removes the label. Status:
#   owed      the PR left the queue and the pass below watches it
#   ladder    the cause is a red batch (checks, batch-red, timeout): the
#             existing ejection ladder owns it, the pass never reads it
#   released  a person took it out (their own `unlabeled merge-queue`, a
#             standing changes-requested review, a hold, a human dequeue)
#   done      it is back in the queue, merged or closed
#   gave-up   it left the queue past the bound (BH-10382, below)
# A row stays `owed` after a person was told: a LATER head of the same PR that
# the lead fence holds gets its own alert (the #10134 class, one more time).
# Detail (JSON): left_head, cause, left_at (epoch s), queued_by, told[] (the
# heads a person was told about; they survive a second leave of the same PR),
# stale (1 after the stale alert of this leave: one per leave), and since
# BH-10382 heads, leaves, gave_up, gave_up_at (see mc_qr_owe_detail).
#
# THE PASS. mc_qr_pass runs once per project tick, after the settle pass. It
# reads what the conductor's own arms left on the earlier ticks (the row and
# the ready-why note), so those arms always act first. One ledger list read
# per project, one cached PR read per owed row. mc_qr_decide (PURE) answers
# one word per row:
#   done         MERGED or CLOSED, a queue label is back, or the row is QUEUED
#   released     a hold label, a ticket or PR hold, or a culprit mark
#   told         this head was told already: nothing more, the row stays owed
#   wait         the PR could not be read, main is red, or it is not due yet
#   lead-alert   the conductor's ready-why note for the live head says
#                lead-held: ONE warn alert and ONE PR comment, at once
#   stale-alert  not back after MC_QUEUE_RETURN_ALERT_MIN minutes: ONE warn
#                alert and ONE PR comment with the conductor's state and reason
# The told head is written to the row BEFORE the alert: a crash costs the alert, never
# a second one. A ledger that does not take the write sends nothing this tick.
#
# THE BOUND (BH-10382). mc_qr_owe counts each leave with status owed, per head
# (detail.heads) and per PR in a rolling window (detail.leaves, pruned to the
# window on each write). Past the bound the row is `gave-up` and ONE critical
# alert QUEUE_RETURN_GAVE_UP names every recorded reason. A gave-up row leaves
# the pass's view. This still queues nothing: the arms above own the requeue,
# the rebase (eject_rebase_arm) and the re-review of a moved head.
#
# KNOBS (catalog/lanes.d/merge-conductor.knobs.d/, read through lane_knob):
#   MC_QUEUE_RETURN=1            0 = no row and no pass
#   MC_QUEUE_RETURN_ALERT_MIN=30 minutes out of the queue before the stale
#                                alert; 0 = no stale alert
#   MC_QUEUE_RETURN_MAX=3        owed leaves of one head before gave-up;
#                                0 = no head rule
#   MC_QUEUE_RETURN_DAY_MAX=9    owed leaves of one PR in the window before
#                                gave-up; 0 = no window rule
#   MC_QUEUE_RETURN_WINDOW_H=24  the window, in hours
# Log lines: QUEUE_RETURN_OWED <key> <h8> <status>, QUEUE_RETURN_CLOSED <key>
# <word>, QUEUE_RETURN_TOLD <key> <h8> <word>, QUEUE_RETURN_GAVE_UP <key> <h8>
# <gave-up-head|gave-up-day>.

# _mc_qr_knob <ENV> <fallback> — the settings row lane.merge-conductor.<env
#   lower> through lane_knob, else the env var, else <fallback>. A value that
#   is not a non-negative integer reads as <fallback>. Rows:
#   lane.merge-conductor.mc_queue_return (fallback 1) and
#   lane.merge-conductor.mc_queue_return_alert_min (fallback 30).
_mc_qr_knob() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob merge-conductor "$1" "${P:-}" 2>/dev/null); fi
  [ -n "$v" ] || v="${!1:-}"
  case "$v" in ''|*[!0-9]*) v="$2" ;; esac
  printf '%s' "$v"
}

# mc_qr_owe_status <cause> <person-removed 0|1> — PURE. The status of a new
#   row. <cause> is bin/lib/mc-eject-cause.sh's word.
mc_qr_owe_status() {
  [ "${2:-0}" != 1 ] || { printf 'released'; return 0; }
  case "${1:-}" in
    checks|batch-red|timeout) printf 'ladder' ;;
    review) printf 'released' ;;
    *) printf 'owed' ;;
  esac
}

# mc_qr_events_read <label> [max] — PURE. stdin: the PR's issue events (JSON
#   array, oldest first). Prints `<person-removed 0|1>\t<queued_by>`.
#   person-removed is 1 when the newest `unlabeled <label>` event is a person's
#   and no later `labeled <label>` event exists. queued_by is `person:<login>`,
#   `conductor` (a bot put the label on) or `unknown`. A body that is not an
#   array, or one that holds <max> events (default 300: the read was cut and
#   the newest events are not in it), is `0\tunknown`.
mc_qr_events_read() {
  local out max="${2:-300}"
  case "$max" in ''|*[!0-9]*) max=300 ;; esac
  out=$(jq -r --arg l "${1:-merge-queue}" --argjson max "$max" '
    def person: ((.actor.type // "") == "User") and ((.actor.login // "") | endswith("[bot]") | not);
    if type != "array" or length >= $max then "0\tunknown" else
      [ .[] | select(type == "object" and (.label.name // "") == $l and (.event == "labeled" or .event == "unlabeled")) ] as $e
      | ($e | map(select(.event == "unlabeled")) | last) as $u
      | ($e | map(select(.event == "labeled")) | last) as $q
      | [ (if $u != null and ($u | person) and ($q == null or ($u.created_at // "") >= ($q.created_at // "")) then "1" else "0" end),
          (if $q == null then "unknown" elif ($q | person) then "person:" + ($q.actor.login // "?") else "conductor" end) ]
      | join("\t")
    end' 2>/dev/null) || out=""
  [ -n "$out" ] || out=$'0\tunknown'
  printf '%s\n' "$out"
}

# mc_qr_decide <pr-state> <in-queue 0|1> <row-state> <hold 0|1> <main-red 0|1>
#              <ready-why-kind> <age-min> <alert-min> <told 0|1> <stale-sent 0|1>
#   PURE, see the header. The first rule that holds answers.
mc_qr_decide() {
  local ps="${1:-}" inq="${2:-0}" rst="${3:-}" hold="${4:-0}" red="${5:-0}" kind="${6:-}" age="${7:-0}" lim="${8:-30}" told="${9:-0}" stale="${10:-0}"
  case "$ps" in
    MERGED|CLOSED) printf 'done'; return 0 ;;
    OPEN) ;;
    *) printf 'wait'; return 0 ;;
  esac
  [ "$inq" != 1 ] && [ "$rst" != QUEUED ] || { printf 'done'; return 0; }
  [ "$hold" != 1 ] || { printf 'released'; return 0; }
  [ "$told" != 1 ] || { printf 'told'; return 0; }
  [ "$red" != 1 ] || { printf 'wait'; return 0; }
  [ "$kind" != lead-held ] || { printf 'lead-alert'; return 0; }
  case "$age" in ''|*[!0-9]*) age=0 ;; esac
  case "$lim" in ''|*[!0-9]*) lim=30 ;; esac
  [ "$stale" != 1 ] && [ "$lim" -gt 0 ] && [ "$age" -ge "$lim" ] && { printf 'stale-alert'; return 0; }
  printf 'wait'
}

# mc_qr_clears <row-state> <ready-why-kind> <head> — PURE. Prints
#   `<the hold>\t<the ONE action that clears it, and who can do it>`, so the
#   person who reads the alert does not have to investigate. A ready-why kind
#   names the gate; with none, the conductor's row state does.
mc_qr_clears() {
  local rst="${1:-}" kind="${2:-}" h="${3:-}"
  case "$kind" in
    lead-held)   printf 'the lead fence (BH-1606)\ta lead or human MERGE on head %s, then `@mergifyio queue` on the PR — a repo lead does both' "$h"; return 0 ;;
    lead-unread) printf 'the lead fence (BH-1606), which could not be read\tno action: the conductor reads it again on its next tick; if it stays, a harness operator checks the lead_pr_authors settings row'; return 0 ;;
    dep-hold)    printf 'the PR-dependency gate\tmerge or close the PR that this one names as its dependency — its author or a lead'; return 0 ;;
    main-red)    printf 'the main-red hold\tno action on this PR: it goes back when main is green'; return 0 ;;
    iron-law)    printf 'the iron-law scan\tremove the flagged lines (the author), or a lead MERGE on head %s' "$h"; return 0 ;;
    migration)   printf 'the migration hold\tapply the named migrations in production (a harness operator); the conductor then re-checks'; return 0 ;;
    provenance)  printf 'the provenance gate\tno action: a claude head-bound re-review of head %s clears it (the review lane)' "$h"; return 0 ;;
  esac
  case "$rst" in
    HEAD_MOVED|WAIT_CI|REBASING|NEEDS_REBASE)
      printf 'no gate yet (conductor state %s)\tno action: the review lane and CI must pass on head %s, then the conductor queues it; if this stays, a lead reads the row reason' "$rst" "$h" ;;
    BLOCKED_HUMAN|BLOCKED_AGENT)
      printf 'a conductor park (state %s)\tthe row reason below names the cause; bin/blocked-resolver.sh owns the fix round, and a lead MERGE or a new head clears it' "$rst" ;;
    STACKED_WAIT)
      printf 'the stacked-PR wait\tmerge the parent PR — its author or a lead' ;;
    READY)
      printf 'a READY-arm hold with no recorded kind\ta lead reads the row reason below and the merge-conductor log for this PR' ;;
    *)
      printf 'no conductor row for this PR (state %s)\ta harness operator checks that the conductor lists this repo' "${rst:-none}" ;;
  esac
}

# _mc_qr_events <slug> <num> — ONE events read (gh_rest_issue_events, at most
#   300 events), answered by mc_qr_events_read. A failed read is `0\tunknown`:
#   an unread thread never releases a row.
_mc_qr_events() {
  local raw=""
  mc_rest_var raw gh_rest_issue_events "$1" "$2" 300 || raw=""
  [ -n "$raw" ] || raw='{}'
  mc_qr_events_read "${MC_MERGIFY_LABEL:-merge-queue}" 300 <<<"$raw"
}

# mc_qr_bound <head-n> <window-n> <max> <day-max> <head-told 0|1>
#   <window-told 0|1> — PURE (BH-10382). One word:
#   gave-up-head  the leaves of this head pass <max>, and nobody was told
#   gave-up-day   the leaves of the PR in the window pass <day-max>, and
#                 nobody was told inside the window
#   ok            anything else. <max> 0 or <day-max> 0 switches its rule off.
#   A value that is not a non-negative integer reads as 0 (ok).
mc_qr_bound() {
  local hn="${1:-}" wn="${2:-}" mx="${3:-}" dm="${4:-}" ht="${5:-0}" wt="${6:-0}" v
  for v in hn wn mx dm; do case "${!v}" in ''|*[!0-9]*) printf -v "$v" 0 ;; esac; done
  if [ "$mx" -gt 0 ] && [ "$hn" -gt "$mx" ] && [ "$ht" != 1 ]; then printf 'gave-up-head'; return 0; fi
  if [ "$dm" -gt 0 ] && [ "$wn" -gt "$dm" ] && [ "$wt" != 1 ]; then printf 'gave-up-day'; return 0; fi
  printf 'ok'
}

# mc_qr_owe_detail <left> <cause> <by> <now> <counted 0|1> <window-s>
#   <reason-cap> <leave-cap> — PURE (BH-10382). stdin: the previous ledger row
#   (JSON, its .detail a JSON string) or anything else (read as no row). Prints
#   the next detail: the BH-10201 fields (left_head, cause, left_at, queued_by,
#   told; stale is dropped: a new leave resets it), plus
#     heads       {<sha>: {n, reasons[]}}: the counted leaves per head; reasons
#                 are `<cause>@<left_at>`, the newest <reason-cap> kept
#     leaves      [{h (12 chars), cause, at}]: the counted leaves of the PR
#     older       [at]: older counted leaves in the window that mc_qr_fit_detail
#                 kept as their epoch only, so the row fits (D21)
#                 inside the last <window-s> seconds, the newest <leave-cap>
#     gave_up     the heads a gave-up alert named (carried over)
#     gave_up_at  epoch s of the last gave-up-day alert (carried over)
#   A leave adds to heads and leaves only when <counted> is 1.
mc_qr_owe_detail() {
  local now="${4:-0}" cnt="${5:-0}" win="${6:-0}" rc="${7:-0}" lc="${8:-0}" v
  for v in now cnt win rc lc; do case "${!v}" in ''|*[!0-9]*) printf -v "$v" 0 ;; esac; done
  jq -Rsc --arg lh "${1:-}" --arg c "${2:-unknown}" --arg by "${3:-unknown}" \
    --argjson now "$now" --argjson cnt "$cnt" --argjson win "$win" --argjson rc "$rc" --argjson lc "$lc" '
    def obj: if type == "object" then . else {} end;
    def arr: if type == "array" then . else [] end;
    def num: if type == "number" then . else 0 end;
    def newest($k): if $k > 0 and length > $k then .[length - $k:] else . end;
    (fromjson? // {}) | obj | (.detail // {}) | (if type == "string" then (fromjson? // {}) else . end) | obj
    | . as $d
    | {left_head: $lh, cause: $c, left_at: $now, queued_by: $by, told: ($d.told | arr),
       heads: (($d.heads | obj) | if $cnt == 1 then
                 .[$lh] = ((.[$lh] | obj) as $o | {n: (($o.n | num) + 1), reasons: ((($o.reasons | arr) + ["\($c)@\($now)"]) | newest($rc))})
               else . end),
       leaves: ((($d.leaves | arr) + (if $cnt == 1 then [{h: $lh[0:12], cause: $c, at: $now}] else [] end))
                | map(select(type == "object" and ((.at | num) >= ($now - $win)))) | newest($lc)),
       older: ($d.older | arr | map(select(type == "number" and . >= ($now - $win)))),
       gave_up: ($d.gave_up | arr), gave_up_at: ($d.gave_up_at | num)}
    # The window holds at most <leave-cap> leaves, detailed or older.
    | (.leaves | length) as $nl
    | .older |= (if $lc > 0 then (($lc - $nl) as $room | if $room <= 0 then [] elif length > $room then .[length - $room:] else . end) else . end)
    # Bounded heads (BH-10382 D21): keep a head only while a leave in the
    # window, a gave-up mark or this leave names it.
    | . as $r
    | .heads |= with_entries(select(.key as $k | $k == $lh
        or any($r.leaves[]; .h == $k[0:12]) or any($r.gave_up[]; . == $k)))' 2>/dev/null
}

# mc_qr_detail_cap — the jobs worker keeps the first 4000 characters of a
#   ledger detail (PUT /api/ledger, worker/jobs/src/routes/ledger.js) and still
#   answers 200. A cut row is not JSON, and the next read takes it as empty:
#   told[], gave_up and every count would be lost. This is the worker's limit,
#   not a knob: change both together. A function, not a variable: a
#   fragment of bin/merge-conductor.d/ sets no variable (frags F1, BH-7453).
mc_qr_detail_cap() { printf '4000\n'; }

# mc_qr_fit_detail <cap> — PURE (BH-10382 D21). stdin: a detail (JSON). Prints
#   it unchanged when it has at most <cap> characters. Else it keeps only the
#   newest reason per head, then moves the oldest detailed leaves, one at a
#   time, to `older` (their epoch only: they still count in the window), and
#   drops a moved leave's head unless a kept leave, gave_up or left_head names
#   it. Last, it drops the oldest `older` epochs (the count is then short).
#   rc 1 (nothing printed) when it still does not fit or stdin is not JSON:
#   the caller writes no row, so the stored row stays valid JSON.
mc_qr_fit_detail() {
  local cap="${1:-}" out
  case "$cap" in ''|*[!0-9]*) return 1 ;; esac
  out=$(jq -c --argjson cap "$cap" '
    def len: tojson | length;
    if len <= $cap then . else
      (.heads |= map_values(if type == "object" and (.reasons | type) == "array" then .reasons |= .[-1:] else . end))
      | until(len <= $cap or ((.leaves // []) | length) == 0;
          .leaves[0] as $o | .leaves |= .[1:] | .older = ((.older // []) + [($o.at // 0)])
          | . as $r | .heads |= with_entries(select(.key as $k | $k[0:12] != ($o.h // "")
              or $k == ($r.left_head // "") or any($r.leaves[]; .h == $k[0:12]) or any(($r.gave_up // [])[]; . == $k))))
      | until(len <= $cap or ((.older // []) | length) == 0; .older |= .[1:])
    end' 2>/dev/null) || return 1
  [ -n "$out" ] && [ "${#out}" -le "$cap" ] || return 1
  printf '%s' "$out"
}

# mc_qr_owe <slug> <key> <left-head> <cause> — the settle arm calls it in merge
#   mode, after it removed the label and named the cause. One events read, one
#   ledger row read (the told heads and the counts), one ledger write. Always
#   rc 0.
#   THE BOUND (BH-10382). A leave with status owed is counted per head and per
#   PR inside MC_QUEUE_RETURN_WINDOW_H hours. A ladder or released leave is not
#   counted: the ejection ladder has its own caps, and a person's act is theirs.
#   Past MC_QUEUE_RETURN_MAX leaves on one head, or MC_QUEUE_RETURN_DAY_MAX
#   leaves of the PR in the window, the row is written `gave-up` FIRST, then
#   ONE critical alert QUEUE_RETURN_GAVE_UP names every recorded reason. A head
#   (or a window) already told stays `gave-up` with no second alert. A write
#   that fails sends no alert. The pass reads `owed` rows only, so a gave-up
#   row gets no lead or stale alert: the critical alert covers it.
mc_qr_owe() {
  local slug="${1:-}" key="${2:-}" left="${3:-}" cause="${4:-}" rm=0 by=unknown st prev detail now
  local mx dm wh win cnt=0 hn wn ht wt rule over=0 url text store
  [ "$(_mc_qr_knob MC_QUEUE_RETURN 1)" != 0 ] || return 0
  [ -n "$slug" ] && [ -n "$key" ] && [ -n "$left" ] || return 0
  command -v job_ledger_put >/dev/null 2>&1 || return 0
  [ -n "$cause" ] || cause=unknown
  IFS=$'\t' read -r rm by <<<"$(_mc_qr_events "$slug" "${key##*#}")"
  st=$(mc_qr_owe_status "$cause" "${rm:-0}")
  prev=$(job_ledger_row queue_return "$key" 2>/dev/null) || prev=""
  [ -n "$prev" ] || prev='{}'
  now=$(mc_now)
  # Rows: lane.merge-conductor.mc_queue_return_max (fallback 3),
  # lane.merge-conductor.mc_queue_return_day_max (fallback 9),
  # lane.merge-conductor.mc_queue_return_window_h (fallback 24).
  mx=$(_mc_qr_knob MC_QUEUE_RETURN_MAX 3)
  dm=$(_mc_qr_knob MC_QUEUE_RETURN_DAY_MAX 9)
  wh=$(_mc_qr_knob MC_QUEUE_RETURN_WINDOW_H 24)
  win=$((wh * 3600))
  [ "$st" != owed ] || cnt=1
  detail=$(mc_qr_owe_detail "$left" "$cause" "${by:-unknown}" "$now" "$cnt" "$win" "$((mx + 1))" "$((dm + 1))" <<<"$prev")
  [ -n "$detail" ] || return 0
  rule=ok
  if [ "$cnt" = 1 ]; then
    IFS=$'\t' read -r hn wn ht wt <<<"$(jq -r --arg h "$left" --argjson now "${now:-0}" --argjson win "$win" '
      [((.heads[$h].n // 0) | tostring), ((.leaves | length) + ((.older // []) | length) | tostring),
       (if (.gave_up | index($h)) != null then "1" else "0" end),
       (if .gave_up_at > 0 and .gave_up_at >= ($now - $win) then "1" else "0" end)] | @tsv' <<<"$detail" 2>/dev/null)"
    rule=$(mc_qr_bound "$hn" "$wn" "$mx" "$dm" "$ht" "$wt")
    { [ "$mx" -gt 0 ] && [ "${hn:-0}" -gt "$mx" ]; } || { [ "$dm" -gt 0 ] && [ "${wn:-0}" -gt "$dm" ]; } && over=1
  fi
  case "$rule" in
    # The head rule wins; a window that is over too is marked told with it, so
    # one leave never pages twice.
    gave-up-head) detail=$(jq -c --arg h "$left" --argjson now "${now:-0}" --argjson over "$([ "$dm" -gt 0 ] && [ "${wn:-0}" -gt "$dm" ] && echo 1 || echo 0)" \
                    '.gave_up = ((.gave_up + [$h]) | unique) | if $over == 1 then .gave_up_at = $now else . end' <<<"$detail" 2>/dev/null) || return 0 ;;
    gave-up-day)  detail=$(jq -c --argjson now "${now:-0}" '.gave_up_at = $now' <<<"$detail" 2>/dev/null) || return 0 ;;
  esac
  [ "$rule" = ok ] && [ "$over" != 1 ] || st=gave-up
  # The rule above read the whole detail; the row stores what fits (D21).
  if ! store=$(mc_qr_fit_detail "$(mc_qr_detail_cap)" <<<"$detail"); then
    mc_log "QUEUE_RETURN_OWED $key ${left:0:8} NOT recorded — the row detail does not fit in $(mc_qr_detail_cap) characters; the stored row is kept as it was (BH-10382)"
    [ "$rule" = ok ] || mc_log "QUEUE_RETURN_GAVE_UP $key NOT recorded — no alert this leave (BH-10382)"
    return 0
  fi
  if ! job_ledger_put queue_return "$key" "$st" "$store"; then
    mc_log "QUEUE_RETURN_OWED $key ${left:0:8} NOT recorded — the jobs ledger did not take the row; nothing watches this leave (BH-10201)"
    [ "$rule" = ok ] || mc_log "QUEUE_RETURN_GAVE_UP $key NOT recorded — no alert this leave (BH-10382)"
    return 0
  fi
  mc_log "QUEUE_RETURN_OWED $key ${left:0:8} $st — left the merge queue, cause $cause, queued by ${by:-unknown} (BH-10201)"
  [ "$rule" != ok ] || return 0
  url="https://github.com/$slug/pull/${key##*#}"
  if [ "$rule" = gave-up-head ]; then
    text="$url left the merge queue $hn times on head $left, limit $mx. Reasons: $(jq -r --arg h "$left" '.heads[$h].reasons | join("; ")' <<<"$detail" 2>/dev/null)."
  else
    text="$url left the merge queue $wn times in $wh h, limit $dm. Reasons: $(jq -r '(.leaves | map("\(.h) \(.cause)@\(.at)") | join("; ")) + (if ((.older // []) | length) > 0 then "; \(.older | length) older leaves (epochs only)" else "" end)' <<<"$detail" 2>/dev/null)."
  fi
  text="$text What to do: a lead reads the reasons; the conductor arms keep their own gates; set the hold label on the PR to stop it. (BH-10382, one alert per head and per window.)"
  mc_alert "$key" QUEUE_RETURN_GAVE_UP "$text" 1
  mc_log "QUEUE_RETURN_GAVE_UP $key ${left:0:8} $rule — $text"
  return 0
}

# _mc_qr_tell <slug> <key> <live-head> <word> <detail-json> <text> — the mark,
#   then the alert, then the PR comment. rc 0 always.
_mc_qr_tell() {
  local slug="$1" key="$2" live="$3" word="$4" detail="$5" text="$6" body
  detail=$(jq -c --arg h "$live" --arg w "$word" '.told = (((.told // []) + [$h]) | unique)
    | if $w == "stale-alert" then .stale = 1 else . end' <<<"$detail" 2>/dev/null) || return 0
  if ! job_ledger_put queue_return "$key" owed "$detail"; then
    mc_log "$key ${live:0:8} queue return: the told mark was not recorded — no alert this tick, asked again next tick (BH-10201)"
    return 0
  fi
  mc_alert "$key" QUEUE_RETURN "$text"
  mc_log "QUEUE_RETURN_TOLD $key ${live:0:8} $word — $text"
  body="The merge conductor: this PR ${text} The conductor does not put it back in the queue by itself while that hold stands. (BH-10201, one comment per head.)"
  # BH-11379 W4: one comment per (PR, queue-return-<word>, live head).
  if command -v mc_comment_once >/dev/null 2>&1; then
    mc_comment_once "$slug" "${key##*#}" "queue-return-$word" "$live" - mc_issue_comment "$slug" "${key##*#}" "$body" 2>/dev/null
  else
    mc_issue_comment "$slug" "${key##*#}" "$body" >/dev/null 2>&1
  fi \
    || mc_log "$key ${live:0:8} queue return: the PR comment could not be posted — the alert is the only notice this head gets (BH-10201)"
  return 0
}

# mc_qr_pass <project> <slug> — see the header. Reads the tick's $MAIN_RED (the
#   red flag in force, or empty), $ACTIONS and $KILL. A row whose leave this
#   tick made is not read until the next tick. Always rc 0.
mc_qr_pass() {
  local p="${1:-}" slug="${2:-}" resp rows row key n detail left cause at by j ps live labels inq hold kind rst rwhy told age lim word red=0 now url text gate fix stale
  [ "$(_mc_qr_knob MC_QUEUE_RETURN 1)" != 0 ] || return 0
  [ "${ACTIONS:-0}" = 1 ] && [ "${KILL:-0}" != 1 ] || return 0
  [ -n "$slug" ] && command -v _jobs_req >/dev/null 2>&1 || return 0
  # 200 is the route's default page; owed rows live for minutes, not days.
  resp=$(_jobs_req GET "/api/ledger?kind=queue_return&status=owed&limit=200" 2>/dev/null) || return 0
  rows=$(jq -c --arg p "$slug#" '.ledgers[]? | select((.key // "") | startswith($p))
    | {key, detail: ((.detail // "") | fromjson? // {})}' <<<"$resp" 2>/dev/null) || return 0
  [ -n "$rows" ] || return 0
  lim=$(_mc_qr_knob MC_QUEUE_RETURN_ALERT_MIN 30); now=$(mc_now)
  [ -z "${MAIN_RED:-}" ] || red=1
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    key=$(jq -r '.key' <<<"$row" 2>/dev/null); n="${key##*#}"
    case "$n" in ''|*[!0-9]*) continue ;; esac
    mc_only_has "$key" || continue
    detail=$(jq -c '.detail' <<<"$row" 2>/dev/null)
    IFS=$'\t' read -r left cause at by <<<"$(jq -r '[(.left_head // "-"), (.cause // "unknown"), ((.left_at // 0) | tostring), (.queued_by // "unknown")] | @tsv' <<<"$detail" 2>/dev/null)"
    # A leave this tick made gets one tick to stand (the BH-636 rule): the
    # tick's PR read can still carry the label the settle arm just removed.
    mc_tick_ejected_now "$p" "$key" "$left" 2>/dev/null && continue
    url="https://github.com/$slug/pull/$n"
    j=$(mc_pr_view "$url" '"\(.STATE) \(.head.sha) \(.LABELS)"' 2>/dev/null) || j=""
    ps=""; live=""; labels=""
    read -r ps live labels <<<"$j"
    inq=0; hold=0; told=0; stale=0; kind=""; rst=""; rwhy=""
    grep -qE "(^|,)(${MC_MERGIFY_LABEL:-merge-queue}|queued|checking)(,|\$)" <<<"$labels" && inq=1
    grep -qE '(^|,)hold(,|$)' <<<"$labels" && hold=1
    IFS=$'\t' read -r _ rst _ _ _ _ rwhy _ <<<"$(mc_row_get "$key")"
    if [ -n "$live" ]; then
      kind=$(mc_ready_why_kind "$key" "$live" 2>/dev/null)
      jq -e --arg h "$live" '(.told // []) | index($h) != null' <<<"$detail" >/dev/null 2>&1 && told=1
    fi
    jq -e '(.stale // 0) == 1' <<<"$detail" >/dev/null 2>&1 && stale=1
    case "$kind" in ticket-hold|pr-hold|hold-label) hold=1 ;; esac
    mc_attempt_has "dqwculprit $key $left" 2>/dev/null && hold=1
    case "$at" in ''|*[!0-9]*) at=$now ;; esac
    age=$(( (now - at) / 60 )); [ "$age" -ge 0 ] || age=0
    word=$(mc_qr_decide "$ps" "$inq" "$rst" "$hold" "$red" "$kind" "$age" "$lim" "$told" "$stale")
    case "$word" in
      done|released)
        job_ledger_put queue_return "$key" "$word" "$detail" \
          && mc_log "QUEUE_RETURN_CLOSED $key $word — it left the merge queue on ${left:0:8} (cause ${cause:-unknown}); PR ${ps:-unread}, conductor row ${rst:-none} (BH-10201)" ;;
      lead-alert|stale-alert)
        [ -n "$rwhy" ] || rwhy=$(mc_ready_why_last "$key" "$live" 2>/dev/null)
        IFS=$'\t' read -r gate fix <<<"$(mc_qr_clears "$rst" "$kind" "$live")"
        text="left the merge queue $age minutes ago on head ${left} (cause ${cause:-unknown}, queued by ${by:-unknown}) and is not back. Held on head ${live} by ${gate}${rwhy:+: $rwhy}. What clears it: ${fix}. $url"
        _mc_qr_tell "$slug" "$key" "$live" "$word" "$detail" "$text" ;;
    esac
  done <<<"$rows"
  return 0
}
