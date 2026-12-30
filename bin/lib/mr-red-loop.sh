#!/bin/bash
# bin/lib/mr-red-loop.sh — Mr Red's lever order (BH-9541, BH-9532.2): may a
# lever try again on this head, does its fix loop over the heads, and which
# rows did a lost machine leave open. It defines functions only.
#
# AN APPROACH has a base and a retry: `<base>:r<k>` is retry k of <base>
# (mrr_approach_base cuts the suffix). Every comparison here is by base.
#
# THE WHY of a row is evidence.why, unless it is still the text of
# evidence.skipped: the tick writes the levers it skipped into both when it makes
# the row, and that text says nothing about how the row ended (the jq def `why`).
#
# A TRANSIENT row ended for a reason that says nothing about the fix (the jq
# def `transient`): state dispatch-failed; state failed with an act_rc and no
# why (the hub's own POST or enqueue failed); or state failed or declined with
# a why of MRR_TRANSIENT_WHYS or agent-refused:<rc> (nothing billed). Any other
# end is final. agent-rc:<rc> and agent-interrupted are final: money was spent.
#
# A BILLED row has a spend claim (approach spend:<first 12 of its action_key>)
# whose outcome is not refused. A claim with no outcome counts as billed. It
# gets a retry only when it ended for a transient reason and holds its fix
# (evidence.kept or evidence.branch, bin/staff/mr-red.d/30-codefix.sh): that retry
# pushes the kept commit, or opens the PR of the pushed branch, and makes no call.
# Without it (a fix too large to keep) a retry would buy the same fix again, so it
# is spent. A
# transient end says nothing about the fix, so it files no main ticket either.
#
#   mrr_history_load <item>       reads the item's rows (fingerprint and target,
#                    limit 100) once into MRR_HIST. Call it in the tick's own
#                    shell: a load inside $(...) is not kept. rc 1 = unread.
#   mrr_next_try <item> <lever> <approach>
#                    may this lever act on this head? For mechanical and
#                    codefix, from the newest row of that lever and base:
#                      no row                     the approach
#                      started, dispatched        that row's approach (a replay)
#                      transient                  <base>:r<k+1>; spent when more
#                                                 than staff.mr-red.transient_retry_max
#                                                 transient rows of that lever and
#                                                 base ended with a why other than
#                                                 held; spent at once when it is
#                                                 billed and does not hold its fix
#                      transient, why held        held while mrf_hold_verdict says
#                                                 so, hold-unread when it cannot be
#                                                 read, else as any transient row
#                      failed, declined, not-configured   spent
#                      done, cleared, returned    that row's approach (a replay);
#                                                 spent for a rerun when a failed
#                                                 job of the item is not one of
#                                                 the row's job_ids
#                    unread = the history could not be read. wait = a new
#                    main-ticket row, but the ticket lookup is unread or
#                    staff.mr-red.file_max_day is reached. Any other lever: the
#                    approach.
#   mrr_ticket_lookup <item>      the done main-ticket rows that filed an issue
#                    (a deduped row filed none). Sets MRR_TICKET_ISSUE, an
#                    earlier issue of the same repo for the same red check
#                    in staff.mr-red.main_ticket_dedupe_h hours (else empty),
#                    and MRR_TICKETS_TODAY, the issues of this UTC day in every
#                    repo (file_max_day is one number for lever 3). rc 1 =
#                    unread.
#   mrr_ticket_why <item>         one sentence for the ticket: "looped <n>
#                    times" or "one fix attempt ended <why>". rc 1 = no reason
#                    for a ticket.
#   mrr_loop_check <fingerprint> <target> <lever> <approach> [<item-json>]
#                    ok               a lever that does not push (anything but
#                                     mechanical and codefix), or fewer than
#                                     staff.mr-red.loop_same_fix_max (fallback 3)
#                                     earlier rows of the same fix.
#                    change-approach  that many rows.
#                    unread           no item JSON (no repo or no checks[0]), or
#                                     the read failed. A lever that pushes never
#                                     pushes without the loop history.
#   mrr_loop_count <lever> <approach> <item-json>
#                    prints the count: rows of OTHER heads (another
#                    fingerprint) with the same repo, target, lever, base
#                    approach and red_check (item.checks[0]), state done,
#                    cleared, returned (a done row after its outcome was
#                    measured), failed or dispatched, not transient; for base codefix also
#                    the same evidence.patch_id as the newest such row (a row
#                    with no patch_id counts by its approach alone). rc 1 =
#                    unread. The fingerprint holds the head sha, so every push
#                    makes a new one; the read is GET /api/mr-red/actions?repo=&
#                    target=&lever=&limit=100, one statement on
#                    ix_mr_red_actions_target. There is no push counter: 5
#                    pushes for 5 different red checks all proceed.
#   mrr_stale_sweep [<deadline-epoch>]
#                    once per tick, before the items: a mechanical or codefix
#                    row in state dispatched or started that nobody updated for
#                    staff.mr-red.dispatch_stale_min minutes and that is not
#                    queued goes to failed. Its why is agent-interrupted (final)
#                    when its spend claim row exists and the row does not hold
#                    its fix, else stale (transient). A row holds its fix when
#                    evidence.kept is an object or evidence.branch is a name:
#                    the paid call was answered, so the machine was lost later.
#                    A started claim goes to observed in both cases, also one
#                    that no open fix row owns. An unread list or claim lookup
#                    closes nothing.
#   mrr_transient_retry_max, mrr_dispatch_stale_min, mrr_main_ticket_dedupe_h
#                    print the settings row staff.mr-red.<the name after mrr_>,
#                    or its fallback when the row is absent or no number.
# Row times are worker times, so ages compare with the real clock.
# The caller loads bin/lib/mr-red.sh (mrr_actions_get, mrr_action_patch,
# mrr_setting) and bin/lib/staff-contract.sh (staff_knob) first.
# owner: BH-9532.2

MRR_TRANSIENT_WHYS='["push-failed","pr-unread-at-push","no-worktree","no-clone","logs-unread","unread","index-unread","head-unread","check-could-not-run","stale","resolver-claim","held","queued","base-moved","own-pr-unread"]'
MRR_LOOP_JQ='
  def base: sub(":r[0-9]+$"; "");
  def retry: (capture(":r(?<k>[0-9]+)$") | .k | tonumber) // 0;
  def why: .evidence | if .skipped != null and .why == .skipped then null else .why end;
  def transient: .state == "dispatch-failed"
    or ((.state | IN("failed", "declined")) and ((why // "") as $w
      | if $w == "" then .state == "failed" and .evidence.act_rc != null
        else ($w | startswith("agent-refused:")) or ('"$MRR_TRANSIENT_WHYS"' | index($w)) != null end));
'

# mrr_setting, not staff_knob: 0 (no retry) is a real value here.
mrr_transient_retry_max() {
  local v; v=$(mrr_setting transient_retry_max 2); [[ $v =~ ^[0-9]+$ ]] || v=2   # fallback 2; row staff.mr-red.transient_retry_max
  printf '%s\n' "$v"
}
mrr_dispatch_stale_min() { staff_knob mr-red dispatch_stale_min 240; }       # fallback 240; row staff.mr-red.dispatch_stale_min
mrr_main_ticket_dedupe_h() { staff_knob mr-red main_ticket_dedupe_h 24; }    # fallback 24; row staff.mr-red.main_ticket_dedupe_h

mrr_approach_base() { if [[ ${1:-} =~ ^(.+):r[0-9]+$ ]]; then printf '%s\n' "${BASH_REMATCH[1]}"; else printf '%s\n' "${1:-}"; fi; }

# _mrr_rows <query> <out> [<since>] — the rows of a list read, one JSON per line,
# newest first: pages of 100 until the last page or, with <since> (an ISO time),
# a page that ends before it. rc 1 = a page failed; 2 = more pages than
# staff.mr-red.gh_page_max.
_mrr_rows() {
  local q="$1" out="$2" since="${3:-}" t cur="" p=0 max oldest
  max=$(staff_knob mr-red gh_page_max 10)   # fallback 10; row staff.mr-red.gh_page_max
  t=$(mktemp "${TMPDIR:-/tmp}/mrr-rows.XXXXXX") || return 1
  : > "$out"
  while :; do
    [ "$p" -lt "$max" ] || { rm -f "$t"; return 2; }
    p=$((p + 1))
    mrr_actions_get "$q&limit=100${cur:+&cursor=$cur}" > "$t" 9>&- && jq -c 'if (.actions | type) == "array" then .actions[] else error("no actions") end' "$t" >> "$out" 2>/dev/null \
      || { rm -f "$t"; return 1; }
    cur=$(jq -r '.next_cursor // "" | @uri' "$t"); oldest=$(jq -r '.actions[-1].created_at // ""' "$t")
    [ -n "$cur" ] || break
    [ -z "$since" ] || [[ ! $oldest < $since ]] || break
  done
  rm -f "$t"
}

mrr_history_load() {
  local it="${1:-}" id q t
  id=$(jq -r '"\(.fingerprint // "")|\(.target // "")"' <<<"$it" 2>/dev/null)
  if [ -n "${MRR_HIST_ID:-}" ] && [ "$MRR_HIST_ID" = "$id" ]; then [ -n "$MRR_HIST" ]; return; fi
  MRR_HIST_ID=$id; MRR_HIST=""
  q=$(jq -r 'select((.fingerprint // "") != "" and (.target // "") != "") | "fingerprint=\(.fingerprint)&target=\(.target | @uri)&limit=100"' <<<"$it" 2>/dev/null)
  [ -n "$q" ] && command -v mrr_actions_get >/dev/null 2>&1 || return 1
  t=$(mktemp "${TMPDIR:-/tmp}/mrr-hist.XXXXXX") || return 1
  mrr_actions_get "$q" > "$t" 9>&- && MRR_HIST=$(jq -c 'if (.actions | type) != "array" then error("no actions") else . end
    | [.actions[] | {action_key, lever, approach, state, evidence: (.evidence | {why, skipped, act_rc, outcome, pushed_sha, recovered, fix_class, job_ids, kept: ((.kept | type) == "object" or ((.branch | type) == "string" and .branch != ""))})}]' "$t" 2>/dev/null) || MRR_HIST=""
  rm -f "$t"
  [ -n "$MRR_HIST" ]
}

mrr_next_try() {
  local it="${1:-}" lever="${2:-}" appr="${3:-}" max r
  case "$lever" in mechanical|codefix) ;; *) printf '%s\n' "$appr"; return 0 ;; esac
  mrr_history_load "$it" || { echo unread; return 0; }
  max=$(mrr_transient_retry_max)
  r=$(jq -r --argjson i "$it" --arg l "$lever" --arg b "$(mrr_approach_base "$appr")" --argjson max "$max" "$MRR_LOOP_JQ"'
    . as $h
    | def billed: . as $r | ((why // "") | startswith("agent-refused:") | not)
        and any($h[]; .approach == "spend:" + $r.action_key[0:12] and .evidence.outcome != "refused");
    [.[] | select(.lever == $l and (.approach | base) == $b)] | first as $n
    | if $n == null then "new \($b)"
      elif $n.state | IN("started", "dispatched") then "replay \($n.approach)"
      elif $n | transient and billed and (.evidence.kept != true) then "spent"
      elif $n | transient then
        if ([.[] | select(.lever == $l and (.approach | base) == $b and transient and why != "held")] | length) > $max then "spent"
        else (if ($n | why) == "held" then "held" else "new" end) + " \($b):r\(($n.approach | retry) + 1)" end
      elif $n.state | IN("done", "cleared", "returned") then
        if $n.evidence.fix_class == "rerun" and ($n.evidence.job_ids | type) == "array"
           and ([$i.failed_runs[]?.id | select(. != null)] - $n.evidence.job_ids | length) > 0 then "spent"
        else "replay \($n.approach)" end
      else "spent" end' <<<"$MRR_HIST" 2>/dev/null) || r=""
  if [[ $r == "held "* ]]; then
    # A held ticket waits with no new row: a row per tick would dispatch a lane run per tick.
    declare -F mrf_hold_verdict >/dev/null || { echo hold-unread; return 0; }
    mrf_hold_verdict "$it" >/dev/null
    case $? in 0) r="new ${r#* }" ;; 1) echo held; return 0 ;; *) echo hold-unread; return 0 ;; esac
  fi
  case "$r" in
    "new main-ticket"*)
      # Before the row exists: a row at the cap would end this head's ticket.
      if ! mrr_ticket_lookup "$it"; then echo wait
      elif [ -z "$MRR_TICKET_ISSUE" ] && [ "$MRR_TICKETS_TODAY" -ge "$(staff_knob mr-red file_max_day 10)" ]; then echo wait   # fallback 10; row staff.mr-red.file_max_day
      else printf '%s\n' "${r#* }"; fi ;;
    "new "*|"replay "*) printf '%s\n' "${r#* }" ;;
    spent) echo spent ;;
    *) echo unread ;;
  esac
}

mrr_ticket_lookup() {
  local it="${1:-}" q t now win day r
  MRR_TICKET_ISSUE=""; MRR_TICKETS_TODAY=0
  jq -e '(.repo // "") != ""' <<<"$it" >/dev/null 2>&1 || return 1
  q="lever=codefix&state=done"   # every repo: file_max_day is one number for the lever. The issue to link is of this repo only.
  now=$(date -u +%s)
  win=$(date -u -d "@$((now - $(mrr_main_ticket_dedupe_h) * 3600))" +%FT%TZ); day=$(date -u -d "@$((now - now % 86400))" +%FT%TZ)
  t=$(mktemp "${TMPDIR:-/tmp}/mrr-tk.XXXXXX") || return 1
  _mrr_rows "$q" "$t" "$([[ $win < $day ]] && echo "$win" || echo "$day")" || { rm -f "$t"; return 1; }
  r=$(jq -rs --argjson i "$it" --arg w "$win" --arg d "$day" "$MRR_LOOP_JQ"'
    [.[] | select((.approach | base) == "main-ticket" and .evidence.issue != null and .evidence.deduped != true)] as $f
    | "\([$f[] | select(.created_at >= $d)] | length) \([$f[] | select(.repo == $i.repo and .created_at >= $w and .red_check == $i.checks[0])] | first | .evidence.issue // "")"' "$t" 2>/dev/null) || r=""
  rm -f "$t"
  [[ $r =~ ^([0-9]+)\ ([0-9]*)$ ]] || return 1
  MRR_TICKETS_TODAY=${BASH_REMATCH[1]}; MRR_TICKET_ISSUE=${BASH_REMATCH[2]}
}

mrr_ticket_why() {
  local it="${1:-}" n max why
  max=$(staff_knob mr-red loop_same_fix_max 3)   # fallback 3; row staff.mr-red.loop_same_fix_max
  if n=$(mrr_loop_count codefix codefix "$it") && [ "$n" -ge "$max" ]; then printf 'looped %s times\n' "$n"; return 0; fi
  mrr_history_load "$it" || return 1
  why=$(jq -r "$MRR_LOOP_JQ"'[.[] | select(.lever == "codefix" and (.approach | base | IN("codefix", "merge-conflict")) and .state == "failed" and (transient | not))]
    | first | select(. != null) | why // "with no reason"' <<<"$MRR_HIST" 2>/dev/null)
  [ -n "$why" ] || return 1
  printf 'one fix attempt ended %s\n' "$why"
}

mrr_loop_count() {
  local lever="${1:-}" appr="${2:-}" it="${3:-}" repo tgt rc0 q t n
  repo=$(jq -r '.repo // ""' <<<"$it" 2>/dev/null); tgt=$(jq -r '.target // ""' <<<"$it" 2>/dev/null)
  rc0=$(jq -r '.checks[0] // ""' <<<"$it" 2>/dev/null)
  [ -n "$repo" ] && [ -n "$tgt" ] && [ -n "$rc0" ] || return 1
  command -v mrr_actions_get >/dev/null 2>&1 || return 1
  q=$(jq -nr --arg r "$repo" --arg t "$tgt" --arg l "$lever" '"repo=\($r|@uri)&target=\($t|@uri)&lever=\($l|@uri)&limit=100"')
  t=$(mktemp "${TMPDIR:-/tmp}/mrr-loop.XXXXXX") || return 1
  mrr_actions_get "$q" > "$t" 9>&- || { rm -f "$t"; return 1; }
  n=$(jq -r --arg c "$rc0" --arg f "$(jq -r '.fingerprint // ""' <<<"$it")" --arg a "$(mrr_approach_base "$appr")" "$MRR_LOOP_JQ"'
    if (.actions | type) != "array" then error("no actions") else . end
    | [.actions[] | select(.red_check == $c and .fingerprint != $f and (.approach | base) == $a
        and (.state | IN("done", "cleared", "returned", "failed", "dispatched")) and (transient | not))] as $same
    | if $a == "codefix" then
        ($same | map(.evidence.patch_id // null) | map(select(. != null)) | first) as $pid
        | [$same[] | select((.evidence.patch_id // null) == null or $pid == null or .evidence.patch_id == $pid)]
        | length
      else $same | length end' "$t" 2>/dev/null) || { rm -f "$t"; return 1; }
  rm -f "$t"
  [[ $n =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$n"
}

mrr_loop_check() {
  local lever="${3:-}" appr="${4:-}" it="${5:-}" n max
  case "$lever" in mechanical|codefix) ;; *) echo ok; return 0 ;; esac
  n=$(mrr_loop_count "$lever" "$appr" "$it") || { echo unread; return 0; }
  max=$(staff_knob mr-red loop_same_fix_max 3 2>/dev/null) || max=3   # fallback 3; row staff.mr-red.loop_same_fix_max
  [[ $max =~ ^[0-9]+$ ]] || max=3
  if [ "$n" -ge "$max" ]; then echo change-approach; else echo ok; fi
}

_mrr_loop_log() { if declare -F log >/dev/null; then log "$*"; fi; }
# _mrr_row_end <key> <state> <evidence-json> — PATCH one row; rc of the PATCH.
_mrr_row_end() { mrr_action_patch "$1" "$(jq -nc --arg s "$2" --argjson e "$3" '{state: $s, evidence_json: $e}')" >/dev/null 9>&-; }

mrr_stale_sweep() {
  local deadline="${1:-}" cut t st rc n=0 ns=0 ni=0 holds key fp tgt appr ck why
  cut=$(date -u -d "@$(( $(date -u +%s) - $(mrr_dispatch_stale_min) * 60 ))" +%FT%TZ)
  t=$(mktemp -d "${TMPDIR:-/tmp}/mrr-stale.XXXXXX") || return 1
  for st in dispatched started; do
    _mrr_rows "state=$st" "$t/$st"; rc=$?
    [ "$rc" != 1 ] || { rm -rf "$t"; _mrr_loop_log "stale rows not read (state=$st HTTP ${JOBS_HTTP:-none}); nothing closed"; return 1; }
    [ "$rc" != 2 ] || _mrr_loop_log "stale rows: state=$st has more pages than gh_page_max; the oldest rows are not read"
  done
  n=$(cat "$t/dispatched" "$t/started" | grep -c .)
  # The fix rows first, then the claim rows that no open fix row owns.
  jq -r --arg c "$cut" 'select((.lever | IN("mechanical", "codefix")) and .updated_at < $c and .evidence.queued != true)
    | [(if .approach | startswith("spend:") then 1 else 0 end),
       (if (.evidence.kept | type) == "object" or ((.evidence.branch | type) == "string" and .evidence.branch != "") then 1 else 0 end), .action_key, .fingerprint, (.target | @uri), .approach] | @tsv' \
    "$t/dispatched" "$t/started" 2>/dev/null | sort -n > "$t/old"
  while IFS=$'\t' read -r _ holds key fp tgt appr; do
    [ -z "$deadline" ] || [ "$(date +%s)" -lt "$deadline" ] || break
    if [[ $appr == spend:* ]]; then
      grep -qxF "$key" "$t/seen" 2>/dev/null || _mrr_row_end "$key" observed '{"outcome":"interrupted"}'
      continue
    fi
    mrr_actions_get "fingerprint=$fp&target=$tgt&lever=codefix&limit=100" > "$t/cl" 9>&- \
      && ck=$(jq -r --arg a "spend:${key:0:12}" 'if (.actions | type) != "array" then error("no actions") else . end
           | [.actions[] | select(.approach == $a)] | first // {} | "\(.action_key // "") \(.state // "")"' "$t/cl" 2>/dev/null) \
      || { _mrr_loop_log "stale row ${key:0:12}: its claim is not read; not closed"; continue; }
    why=stale; [ "$ck" = " " ] || [ "$holds" = 1 ] || why=agent-interrupted
    _mrr_row_end "$key" failed "{\"why\":\"$why\"}" || { _mrr_loop_log "stale row ${key:0:12} not patched (HTTP ${JOBS_HTTP:-none})"; continue; }
    if [ "$why" = stale ]; then ns=$((ns + 1)); else ni=$((ni + 1)); fi
    # No claim: ck is one space, so its state is empty.
    [ "${ck#* }" != started ] || { _mrr_row_end "${ck% *}" observed '{"outcome":"interrupted"}' && printf '%s\n' "${ck% *}" >> "$t/seen"; }
  done < "$t/old"
  [ $((ns + ni)) = 0 ] || _mrr_loop_log "stale rows: read=$n stale=$ns agent-interrupted=$ni"
  rm -rf "$t"
  return 0
}
