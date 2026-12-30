#!/bin/bash
# bin/lib/hosted-board-intake.sh — one tick of the board-intake lane for one
# project (BH-8922): copy its connected tracker into the hosted board, and send
# the writes that people recorded on mirrored tickets. The lane is
# bin/hosted-board-intake.sh; the worker's half, and what each step answers, is
# worker/jobs/src/routes/hosted-board-intake.js. Doc: docs/HOSTED-BOARD.md.
#
# Sourced, never executed: no `exit`, no output at source time. hbi_run runs in
# a subshell of its caller, because the tracker context (TRK_*) of one project
# must not reach the next. The caller has sourced bin/jobs-client.sh,
# bin/lib/tracker.sh and bin/lib/board-relay.sh, and defines `logline <text>`.
#
# ONE CALL PER WRITE. A write leaves `pending` (the worker's compare and set)
# before its one adapter call, and nothing puts it back. A tick that dies in
# between leaves it `sending`: the next tick reads the ticket and ends the
# write, and never calls again.
#
# RETURN CODES of the helpers that read or store a ticket:
#   0  done    1  this ticket failed, the others can go on
#   5  the worker did not answer    9  the lease is lost    75  the tracker is
#   rate limited or gave no answer. 5, 9 and 75 stop the tick.
#
# Knobs (rows lane.board-intake.<name>, applied by lane_env_apply):
#   BOARD_INTAKE_READS_MAX        ticket reads per tick
#   BOARD_INTAKE_LIST_MAX         rows of a GitHub list
#   BOARD_INTAKE_APPLY_MAX_BYTES  size of one apply body
#   BOARD_INTAKE_ALERT_AFTER      failed ticks in a row before the alert
#   BOARD_INTAKE_GH_TIMEOUT_S     limit of one GitHub request

_hbi_dir() { dirname "${BASH_SOURCE[0]}"; }

# hbi_knob <value> <fallback> — the value when it is an integer >= 1.
hbi_knob() { if [[ "${1:-}" =~ ^[1-9][0-9]{0,8}$ ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }

# ── the status map ──────────────────────────────────────────────────────────
# hbi_map_load — HBI_MAP: the project's own map as [{b: board status, t: the
# tracker's name}], from the loaded adapter's context. Aliases that are not a
# board status are dropped.
hbi_map_load() {
  local keep='map(select(.b as $b | ["todo","in_progress","review","done","closed"] | index($b)) | select((.t | type) == "string" and .t != ""))'
  HBI_MAP='[]'
  case "${TRK_ADAPTER:-}" in
    jira) HBI_MAP=$(jq -cn --arg m "${TRK_JIRA_STATUS_MAP:-}" '$m | split(";") | map(select(contains("=")) | {b: .[:index("=")], t: .[index("=") + 1:]}) | '"$keep") ;;
    linear) [ -z "${TRK_LINEAR_STATES:-}" ] || HBI_MAP=$(jq -c 'to_entries | map({b: .key, t: .value}) | '"$keep" <<<"$TRK_LINEAR_STATES") ;;
  esac
  [ -n "$HBI_MAP" ] || HBI_MAP='[]'
}

# board_status: the project's map reversed (the first entry wins), then the
# usual names, then open = todo and closed = done. Any letter case.
# shellcheck disable=SC2016
_HBI_STATUS_JQ='
def low: (. // "") | tostring | ascii_downcase | gsub("^\\s+|\\s+$"; "");
def board_status($map):
  (.status | low) as $s
  | first($map[] | select((.t | low) == $s) | .b)
    // {"to do": "todo", "todo": "todo", "backlog": "todo", "open": "todo", "in progress": "in_progress",
        "in review": "review", "done": "done", "closed": "closed", "canceled": "closed", "cancelled": "closed"}[$s]
    // (if .state == "closed" then "done" else "todo" end);'

# hbi_board_status <tracker status> <open|closed>
hbi_board_status() {
  jq -rn --arg s "$1" --arg st "$2" --argjson map "$HBI_MAP" "$_HBI_STATUS_JQ"'{status: $s, state: $st} | board_status($map)'
}

# ── errors ──────────────────────────────────────────────────────────────────
# hbi_scrub <text> — one line with no credential: every value the context
# loaded, then every token-shaped word (the rule of bin/connection-probe.sh).
hbi_scrub() {
  local s="$1" n v
  for n in "${!TRK_@}" HARNESS_SECRET; do
    case "$n" in *_TOKEN|*_EMAIL|HARNESS_SECRET) ;; *) continue ;; esac
    v="${!n:-}"
    [ "${#v}" -ge 4 ] && s="${s//"$v"/<redacted>}"
  done
  printf '%s' "$s" | tr '\n\t' '  ' | tr -d '\000-\037\177' \
    | jq -Rrs 'gsub("(?<![A-Za-z0-9_])(sk-|lin_api_|lin_oauth_|ATATT|gh[posur]_|github_pat_)[^\\s\"'"'"',;)]*"; "<redacted>"; "i")'
}

# hbi_try <command…> — an adapter call: stdout to $HBI_D/out, stderr kept for
# HBI_WHY, which says why it failed. In this shell, so that GH_REST_* and
# TRK_LIST_CAPPED reach us.
hbi_try() {
  local rc=0 why
  : > "$HBI_D/err"
  "$@" > "$HBI_D/out" 2>>"$HBI_D/err" || rc=$?
  HBI_WHY=""
  [ "$rc" = 0 ] && return 0
  why=$(command grep -m1 . "$HBI_D/err")
  if [ -z "$why" ] && [ "$HBI_SRC" = github-issues ] && [ -n "${GH_REST_STATUS:-}" ]; then
    why="HTTP $GH_REST_STATUS${GH_REST_REASON:+ $GH_REST_REASON}${GH_REST_MESSAGE:+: $GH_REST_MESSAGE}"
  fi
  [ "$rc" = 75 ] && why="$HBI_SRC is rate limited or did not answer${why:+: $why}"
  HBI_WHY=$(hbi_scrub "${why:-$HBI_SRC refused it (rc $rc)}")
  return "$rc"
}

# hbi_step <step> <body json> — one step of the worker. HBI_OUT is the answer.
# rc 0; 1 refused (HBI_ERR, HBI_WHY); 5 no answer; 9 the lease is lost.
hbi_step() {
  local rc=0 st
  HBI_ERR=""; HBI_WHY=""
  HBI_OUT=$(JOBS_ALERT=0 JOBS_STATUS_FILE="$HBI_D/http" _jobs_req POST "/api/hosted-board-intake/$HBI_P/$1" "$2") || rc=$?
  [ "$rc" = 0 ] && return 0
  if [ "$rc" = 9 ]; then
    HBI_ERR=$(jq -r '.error // ""' <<<"$HBI_OUT" 2>/dev/null)
    HBI_WHY=$(jq -r '.reason // .error // ""' <<<"$HBI_OUT" 2>/dev/null)
    [ "$HBI_ERR" = lease_lost ] || return 1
    HBI_LOST=1; return 9
  fi
  st=$(cat "$HBI_D/http" 2>/dev/null)
  HBI_WHY="the jobs worker did not accept the $1 step (${st:-no answer})"
  case "$st" in http=4*) return 1 ;; esac
  return 5
}

# ── one ticket ──────────────────────────────────────────────────────────────
# hbi_copy <external id> [<updatedAt>] — read the ticket and store it, a long
# thread in several applies of at most BOARD_INTAKE_APPLY_MAX_BYTES (a single
# larger comment goes alone). updatedAt is the list's; a read has none. Leaves
# the stored ticket in $HBI_D/ticket.json.
hbi_copy() {
  local ext="$1" rc=0 body
  hbi_try tracker_read "$ext" || return $?
  # A moved issue answers with another id. That is another ticket.
  if ! jq -e --arg x "$ext" 'type == "object" and .id == $x and (.comments | type) == "array"' "$HBI_D/out" >/dev/null 2>&1; then
    HBI_WHY="$HBI_SRC did not answer with ticket $ext"; return 1
  fi
  jq -c --arg u "${2:-}" --argjson map "$HBI_MAP" "$_HBI_STATUS_JQ"'
    {externalId: .id, title, body, status: board_status($map), externalStatus: .status, waitingOn, triageVerdict, labels, url,
     updatedAt: (if $u == "" then null else $u end)}' "$HBI_D/out" > "$HBI_D/ticket.json" 2>/dev/null \
    && jq -c --slurpfile t "$HBI_D/ticket.json" --arg lease "$HBI_LEASE" --argjson max "$HBI_APPLY_MAX" '
      ($t[0] | tojson | utf8bytelength) as $tb
      | (reduce .comments[] as $c ({p: [[]], n: $tb}; ($c | tojson | utf8bytelength + 1) as $b
          | if (.p[-1] | length) > 0 and .n + $b > $max then .p += [[$c]] | .n = $tb + $b else .p[-1] += [$c] | .n += $b end) | .p) as $p
      | range($p | length) as $i
      | {lease: $lease, ticket: $t[0], comments: $p[$i], more: ($i + 1 < ($p | length))}' "$HBI_D/out" > "$HBI_D/pages" 2>/dev/null \
    || { HBI_WHY="the answer of $HBI_SRC for $ext could not be read"; return 1; }
  while IFS= read -r body <&3; do
    hbi_step apply "$body" || { rc=$?; break; }
    read -r HBI_TI HBI_TU HBI_CI HBI_CU < <(jq -r --argjson a "[$HBI_TI,$HBI_TU,$HBI_CI,$HBI_CU]" \
      '"\($a[0] + .ticketsInserted) \($a[1] + .ticketsUpdated) \($a[2] + .commentsInserted) \($a[3] + .commentsUpdated)"' <<<"$HBI_OUT")
  done 3< "$HBI_D/pages"
  return "$rc"
}

# ── the recorded writes ─────────────────────────────────────────────────────
# hbi_shows <verb> <target> — rc 0 when the ticket just copied has the target
# of a move or a turn. A comment has no such test.
hbi_shows() {
  jq -e --arg v "$1" --arg to "$2" --argjson map "$HBI_MAP" "$_HBI_STATUS_JQ"'
    if $v == "move" then .status == $to or ((.externalStatus | low) as $x | any($map[]; .b == $to and (.t | low) == $x))
    elif $v == "turn" then (if (.waitingOn | low) == "client" then "client" else "team" end) == $to
    else false end' "$HBI_D/ticket.json" >/dev/null 2>&1
}

# hbi_send <verb> <external id> <payload> <actor> — the one adapter call.
hbi_send() {
  local to
  to=$(jq -r '.to // ""' <<<"$3")
  case "$1" in
    comment)
      # As a person's login, hold.sh would obey a RESUME or ABANDON in the text.
      if [ "$HBI_SRC" = github-issues ] && [ "$HBI_APP" != 1 ]; then
        HBI_WHY="the harness App cannot post in this repository"; return 1
      fi
      # The tracker shows the harness account as the author.
      { board_relay_head "$4" && jq -j .body <<<"$3" | board_relay_text; } > "$HBI_D/comment" \
        || { HBI_WHY="the comment could not be written"; return 1; }
      hbi_try tracker_comment "$2" "$HBI_D/comment" ;;
    move)
      [ "$HBI_SRC" = github-issues ] && [ "$to" = todo ] && to=open
      hbi_try tracker_transition "$2" "$to" ;;
    turn) hbi_try tracker_turn "$2" "$to" ;;
    *) HBI_WHY="the lane cannot send a $1"; return 3 ;;
  esac
}

# hbi_end_write <id> <done|failed> [<reason>] — ends a write. rc as hbi_step.
hbi_end_write() {
  local rc=0
  hbi_step write "$(jq -nc --arg l "$HBI_LEASE" --arg i "$1" --arg to "$2" --arg e "${3:-}" \
    '{lease: $l, id: $i, to: $to} + (if $e == "" then {} else {error: $e} end)')" || rc=$?
  if [ "$rc" != 0 ]; then HBI_LEFT_OPEN=$((HBI_LEFT_OPEN + 1)); return "$rc"; fi
  if [ "$2" = done ]; then HBI_WD=$((HBI_WD + 1)); else HBI_WF=$((HBI_WF + 1)); logline "$HBI_P write $1 failed: $3"; fi
}

# hbi_write <write json> — takes one open write as far as it goes. rc 0, or
# 5 / 9 when the tick must stop.
hbi_write() {
  local w="$1" id ext verb payload actor status to rc=0 crc=0 why
  id=$(jq -r .id <<<"$w"); ext=$(jq -r .externalId <<<"$w"); verb=$(jq -r .verb <<<"$w")
  payload=$(jq -c .payload <<<"$w"); actor=$(jq -r '.actorName // ""' <<<"$w"); status=$(jq -r .status <<<"$w")
  to=$(jq -r '.to // ""' <<<"$payload")
  if [ "$status" = pending ]; then
    hbi_step write "$(jq -nc --arg l "$HBI_LEASE" --arg i "$id" '{lease: $l, id: $i, to: "sending"}')" || rc=$?
    # Refused: another run has it. No answer: it can be claimed, so no call.
    [ "$rc" = 0 ] || { [ "$rc" = 1 ] && return 0; return "$rc"; }
    hbi_send "$verb" "$ext" "$payload" "$actor" || rc=$?
    why="$HBI_WHY"
    if [ "$rc" = 0 ]; then
      # When this answer is lost the write is still `sending`, and can end.
      hbi_step write "$(jq -nc --arg l "$HBI_LEASE" --arg i "$id" '{lease: $l, id: $i, to: "sent"}')" || { rc=$?; [ "$rc" = 9 ] && return 9; }
      status=sent
    elif [ "$rc" = 3 ]; then
      hbi_end_write "$id" failed "not supported by $HBI_SRC: $why"; rc=$?
      [ "$rc" = 1 ] && rc=0; return "$rc"
    else
      # No answer can also mean that it was done. Only the ticket can say.
      [ "$rc" = 75 ] && why="$why. Check the ticket in $HBI_SRC before you send it again."
    fi
  else
    why="outcome unknown, check the ticket in $HBI_SRC"
  fi

  # A refused comment is not in the ticket: no read.
  if [ "$verb" != comment ] || [ "$status" != pending ]; then hbi_copy "$ext" || crc=$?; else crc=1; fi
  case "$crc" in 5|9) return "$crc" ;; esac
  if [ "$status" = sent ]; then
    # The call was good. With no re-read it stays `sent` for the next tick.
    if [ "$crc" = 0 ]; then hbi_end_write "$id" done; rc=$?
    else HBI_LEFT_OPEN=$((HBI_LEFT_OPEN + 1)); logline "$HBI_P write $id was sent, $ext was not read back: $HBI_WHY"; rc=0; fi
  elif [ "$crc" = 0 ] && hbi_shows "$verb" "$to"; then hbi_end_write "$id" done; rc=$?
  elif [ "$status" = sending ] && [ "$crc" = 75 ]; then HBI_LEFT_OPEN=$((HBI_LEFT_OPEN + 1)); rc=0
  else hbi_end_write "$id" failed "$why"; rc=$?; fi
  [ "$rc" = 1 ] && rc=0
  return "$rc"
}

# hbi_drain <begin answer> — every write in it that this run has not handled.
# HBI_NEW counts them.
hbi_drain() {
  local w id
  local -a ws
  HBI_NEW=0
  mapfile -t ws < <(jq -c '.writes[]' <<<"$1")
  for w in "${ws[@]}"; do
    id=$(jq -r .id <<<"$w")
    case " $HBI_SEEN " in *" $id "*) continue ;; esac
    HBI_SEEN="$HBI_SEEN $id"; HBI_NEW=$((HBI_NEW + 1))
    hbi_write "$w" || return $?
  done
}

# ── the list ────────────────────────────────────────────────────────────────
hbi_fail() { [ "$HBI_OK" = 1 ] && HBI_WHY_FAILED="$1"; HBI_OK=0; }

# hbi_mirror <watermark> <overlap seconds> — list, diff, read, apply. Sets
# HBI_MARK when the whole change set is stored.
hbi_mirror() {
  local wm="$1" overlap="$2" rc ext upd listed n=0 oldest
  local -a args=(--state open) names
  [ -z "$wm" ] || args=(--state all --since "$wm")
  TRK_LIST_MAX="$HBI_LIST_MAX" hbi_try tracker_list "${args[@]}" || { hbi_fail "the list failed: $HBI_WHY"; return; }
  cp "$HBI_D/out" "$HBI_D/list.json"
  HBI_LISTED=$(jq length "$HBI_D/list.json")
  hbi_step diff "$(jq -c --arg l "$HBI_LEASE" '{lease: $l, rows: map({externalId: .id, updatedAt, commentCount})}' "$HBI_D/list.json")" \
    || { hbi_fail "$HBI_WHY"; return; }
  mapfile -t names < <(jq -r --slurpfile l "$HBI_D/list.json" '($l[0] | map({(.id): .}) | add // {}) as $by
    | .read[] | [., ($by[.].updatedAt // "-"), (if $by[.] then "1" else "0" end)] | join(" ")' <<<"$HBI_OUT")
  oldest=$(jq -r '.oldestRead // ""' <<<"$HBI_OUT")
  HBI_LEFT=${#names[@]}
  for n in "${!names[@]}"; do
    [ "$n" -lt "$HBI_READS_MAX" ] || break
    read -r ext upd listed <<<"${names[$n]}"
    [ "$upd" = - ] && upd=""
    rc=0; hbi_copy "$ext" "$upd" || rc=$?
    case "$rc" in
      0) HBI_READ=$((HBI_READ + 1)); HBI_LEFT=$((HBI_LEFT - 1)) ;;
      1)
        HBI_LEFT=$((HBI_LEFT - 1))
        logline "$HBI_P $ext was not read: $HBI_WHY"
        # Not in the list: it lost its label, or it is gone. Its row stays.
        [ "$listed" = 0 ] || hbi_fail "$ext: $HBI_WHY" ;;
      *) hbi_fail "$ext: $HBI_WHY"; return ;;
    esac
  done
  [ "${TRK_LIST_CAPPED:-0}" != 1 ] || hbi_fail "the list stopped at $HBI_LISTED rows, so older tickets are not copied"
  if [ "$HBI_OK" = 1 ] && [ "$HBI_LEFT" = 0 ]; then
    # `oldest` is there in a first copy only: a ticket that closed after its read
    # is in the next list when the watermark is not newer than that read.
    HBI_MARK=$(jq -r --arg w "$wm" --arg r "$oldest" --argjson o "$overlap" 'def back: fromdateiso8601 - $o | todateiso8601;
      ([.[].updatedAt | select(. != null)] | max) as $new
      | [($new // empty | [back, $w] | max), ($r | select(. != "") | back)] | min // ""' "$HBI_D/list.json")
  fi
}

# ── the tick ────────────────────────────────────────────────────────────────
hbi_begin() { # hbi_begin [<key prefix>]
  hbi_step begin "$(jq -nc --arg s "$HBI_SRC" --arg b "$HBI_BOX" --arg k "${1:-}" \
    '{source: $s, box: $b, keyPrefix: (if $k == "" then null else $k end)}')" || return $?
  HBI_LEASE=$(jq -r .lease <<<"$HBI_OUT")
}

# hbi_prefix — the key prefix of a project with no board yet: the tracker's
# own, else ticket_key_prefix of the project registry.
hbi_prefix() {
  local f
  tracker_key_prefix "$HBI_P" 2>/dev/null && return 0
  f="$(_hbi_dir)/../fleet-conf.sh"
  "$f" "$HBI_P" ticket_key_prefix 2>/dev/null
}

hbi_end() { # hbi_end — HBI_OK, HBI_WHY_FAILED and HBI_MARK go to the board
  hbi_step end "$(jq -nc --arg l "$HBI_LEASE" --argjson ok "$([ "$HBI_OK" = 1 ] && echo true || echo false)" \
    --arg w "$HBI_MARK" --arg e "$HBI_WHY_FAILED" \
    '{lease: $l, ok: $ok, watermark: (if $w == "" then null else $w end)} + (if $ok then {} else {error: $e} end)')"
}

# hbi_alert <failed ticks before> <failed ticks now> — one alert when the count
# reaches the knob, and its end on the first good tick after that.
hbi_alert() {
  local a sev=warn text
  a="$(_hbi_dir)/../alert-line.sh"
  if [ "$2" = "$HBI_ALERT_AFTER" ]; then text="the copy of $HBI_P from $HBI_SRC failed $2 ticks in a row: $HBI_WHY_FAILED"
  elif [ "$2" = 0 ] && [ "$1" -ge "$HBI_ALERT_AFTER" ]; then sev=resolved; text="the copy of $HBI_P from $HBI_SRC works again."
  else return 0; fi
  bash "$a" --severity "$sev" --id "board-intake-$HBI_P" --project "$HBI_P" "[board-intake] $text" >/dev/null 2>&1 || true
}

# hbi_github_ready — the App's token (HBI_APP) and the budget, before the first
# GitHub call. rc 1 when the budget is low: no tick.
hbi_github_ready() {
  # Without the App's token reads and moves still work.
  # shellcheck source=bin/lib/gh-app-auth.sh
  . "$(_hbi_dir)/gh-app-auth.sh" 2>/dev/null || true
  if command -v gh_default_auth_for_slug >/dev/null 2>&1 && gh_default_auth_for_slug "$TRK_SLUG" \
     && [ "$(gh_limit_identity_label)" = app ]; then HBI_APP=1; fi
  # shellcheck source=bin/lib/gh-budget.sh
  . "$(_hbi_dir)/gh-budget.sh" 2>/dev/null || true
  if command -v gh_budget_low >/dev/null 2>&1 && gh_budget_low board-intake; then
    logline "$HBI_P budget low: no tick, the writes wait"
    return 1
  fi
  return 0
}

# hbi_tick — steps 2 to 9 of the lane header, for HBI_P. Always rc 0.
hbi_tick() {
  local begun ctx="" wm overlap before now open k
  HBI_LEASE=""; HBI_LOST=0; HBI_OK=1; HBI_WHY_FAILED=""; HBI_MARK=""; HBI_SEEN=""; HBI_LEFT_OPEN=0
  HBI_LISTED=0; HBI_READ=0; HBI_LEFT=0; HBI_TI=0; HBI_TU=0; HBI_CI=0; HBI_CU=0; HBI_WD=0; HBI_WF=0
  HBI_READS_MAX=$(hbi_knob "${BOARD_INTAKE_READS_MAX:-}" 60)             # row lane.board-intake.board_intake_reads_max
  HBI_LIST_MAX=$(hbi_knob "${BOARD_INTAKE_LIST_MAX:-}" 1000)             # row lane.board-intake.board_intake_list_max
  HBI_APPLY_MAX=$(hbi_knob "${BOARD_INTAKE_APPLY_MAX_BYTES:-}" 100000)   # row lane.board-intake.board_intake_apply_max_bytes
  HBI_ALERT_AFTER=$(hbi_knob "${BOARD_INTAKE_ALERT_AFTER:-}" 3)          # row lane.board-intake.board_intake_alert_after
  GH_REST_TIMEOUT_S=$(hbi_knob "${BOARD_INTAKE_GH_TIMEOUT_S:-}" 30)      # row lane.board-intake.board_intake_gh_timeout_s
  HBI_SRC=tracker; HBI_APP=0

  hbi_try tracker_kind "$HBI_P" || { logline "$HBI_P not started: no tracker adapter: $HBI_WHY"; return 0; }
  k=$(cat "$HBI_D/out")
  case "$k" in
    github-issues|jira|linear) HBI_SRC="$k" ;;
    *) logline "$HBI_P not started: its tracker is $k, there is nothing to copy"; return 0 ;;
  esac
  TRK_ERR="$HBI_D/err"
  hbi_try tracker_context "$HBI_P" board-intake || ctx="context: ${TRK_CTX_MISSING:-unknown}: $HBI_WHY"
  if [ "$HBI_SRC" = github-issues ] && [ -z "$ctx" ]; then hbi_github_ready || return 0; fi
  hbi_map_load

  if ! hbi_begin; then
    [ "$HBI_ERR" = no_key_prefix ] && k=$(hbi_prefix) && [ -n "$k" ] && hbi_begin "$k"
    if [ -z "$HBI_LEASE" ]; then logline "$HBI_P not started: ${HBI_ERR:+$HBI_ERR: }$HBI_WHY"; return 0; fi
  fi
  begun="$HBI_OUT"
  wm=$(jq -r '.watermark // ""' <<<"$begun"); overlap=$(jq -r .overlapS <<<"$begun"); before=$(jq -r '.failCount // 0' <<<"$begun")

  if [ -n "$ctx" ]; then hbi_fail "$ctx"
  elif ! hbi_drain "$begun"; then hbi_fail "$HBI_WHY"
  else hbi_mirror "$wm" "$overlap"; fi
  if ! hbi_end; then
    [ "$HBI_LOST" = 1 ] && hbi_fail "the lease was lost, another tick has it"
    hbi_fail "$HBI_WHY"
    hbi_log; return 0
  fi
  now=$(jq -r .failCount <<<"$HBI_OUT"); open=$(jq -r .open <<<"$HBI_OUT")
  hbi_alert "$before" "$now"

  # Writes that came in during the tick. Their wake found this run's lock. Each
  # is handled once, so this ends.
  HBI_MARK=""
  while [ "$HBI_OK" = 1 ] && [ "$open" -gt "$HBI_LEFT_OPEN" ]; do
    hbi_begin || break
    hbi_drain "$HBI_OUT" || hbi_fail "$HBI_WHY"
    hbi_end || break
    open=$(jq -r .open <<<"$HBI_OUT")
    [ "$HBI_NEW" -gt 0 ] || break
  done
  hbi_log
}

hbi_log() {
  logline "$HBI_P source=$HBI_SRC listed=$HBI_LISTED read=$HBI_READ tickets=+$HBI_TI/~$HBI_TU comments=+$HBI_CI/~$HBI_CU writes=$HBI_WD/$HBI_WF left=$HBI_LEFT ok=$HBI_OK${HBI_WHY_FAILED:+ error=$HBI_WHY_FAILED}"
}

# hbi_run <project> <box> — the switch, the lock and the tick. In a subshell.
hbi_run() {
  local sw rc=0 root="${HARNESS:-${H:-}}"
  HBI_P="$1"; HBI_BOX="$2"
  [ -n "$root" ] || return 0
  # Off is the normal state of a project: no line and no request to a tracker.
  sw=$(JOBS_ALERT=0 setting_get "tracker_mirror.$HBI_P" 2>/dev/null) || rc=$?
  case "$rc" in 0) ;; 2) return 0 ;; *) logline "$HBI_P not started: the row tracker_mirror.$HBI_P could not be read"; return 0 ;; esac
  [ "$sw" = 1 ] || return 0
  # Dedupe, never a queue: a run that finds the lock leaves.
  exec 8>"$root/locks/board-intake-$HBI_P.lock" || return 0
  flock -n 8 || return 0
  HBI_D=$(mktemp -d "${TMPDIR:-/tmp}/board-intake.XXXXXX") || { logline "$HBI_P not started: no temp dir"; return 0; }
  trap 'rm -rf "$HBI_D"' EXIT
  hbi_tick
}
