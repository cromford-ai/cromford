#!/bin/bash
# bin/lib/ready-reoffer.sh — BH-10280: a ready ticket whose first launch never
# happened is offered to triage again. Sourced, never executed; defines
# functions only (no `set -e`, no exit, no output at source time).
# Doc: docs/TRIAGE-STATE.md, "Ready re-offer (BH-10280)".
#
# WHY. On project-3 (2026-11-26) TK-751, TK-752, TK-757 and TK-885 were todo +
# waitingOn team + triageVerdict ready for 2 to 7 days with no build. The
# triage state answered `skip unchanged:*` for each (their inputs did not move),
# the change gate answered SKIP, a shard that ended rc=1 and a rate-limit defer
# did not put the key back. Nothing asked "did this ready ticket ever get a
# build?".
#
# FLOW, one triage tick (in-app boards only, no model call):
#   rro_scan <harness> <project>       bin/lib/rt/gate.sh rt_gate, before the gate
#     reads the gate's stored board view (state/<p>.gate.pending, else
#     state/<p>.gate.json), keeps todo + waitingOn team + triageVerdict ready,
#     applies the eligibility and drop rules below and writes the eligible set
#     to state/ready-reoffer/<p>/keys.tsv (tmp + mv), or deletes it.
#   bin/triage-gate.sh step 1g         answers `RUN ready-unbuilt` on a fresh,
#     non-empty keys.tsv.
#   rro_take_lines <harness> <project> bin/lib/rt/scope.sh inapp_released_lines,
#     ONLY when GATE_REASON=ready-unbuilt: appends the epoch to offers/<id>
#     FIRST, then logs `READY_REOFFER <KEY> age=<min> last=<state>`, then prints
#     one `board gate: REOFFER <id> "<title>" (ready-unbuilt: ...)` line, and
#     deletes keys.tsv and the consumed <id>.shardfail markers.
#   rro_mark_shard_fail <h> <p> <KEY> <rc>   bin/triage-shard.sh, rc != 0.
#
# ELIGIBLE (local reads only): E2 first seen in the ready set at least
# TRIAGE_READY_REOFFER_MIN minutes ago (seen.tsv), E3 the newest offer is at
# least that old, E4 fewer than TRIAGE_READY_REOFFER_MAX offers in 24h (at the
# cap: no offer and ONE warn alert per cap episode). O1 a <id>.shardfail marker
# younger than 24h, and O2 a rate-limit defer (rows.json verdict queued, reason
# `DECISION defer:` matching rate.?limit) once TRIAGE_READY_REOFFER_RL_WAIT_MIN
# minutes passed since triaged_at, override E2/E3; O2 is also never earlier.
# DROPPED, cheapest first, one `READY_REOFFER_DROP <KEY> <why>` line each:
# a held build-key or triage-key lock; a running build in the jobs ledger (one
# census read); a queue row queued/claimed/ready/held or a phase plan_blocked/
# abandoned/ejected/in_queue; an open PR; the strict client-court guard; a HOLD
# (bin/lib/hold.sh over the in-app thread); a cross-harness lock 409. An
# unreadable read skips the key for this tick only. The remote reads cover at
# most TRIAGE_READY_REOFFER_PROBE_MAX keys per tick, oldest first.
#
# STATE (all under state/ready-reoffer/<p>/, every rewrite tmp + mv): seen.tsv
# holds only the current candidates; keys.tsv is one-shot; offers/<id> holds
# epochs, lines older than 24h are dropped on each scan and the file of a key
# that left the set with no line in 24h is deleted; <id>.shardfail older than
# 24h is deleted; <id>.alerted is deleted when the count drops under the cap or
# the key leaves the set.
#
# Knobs: catalog/lanes.d/_lib.ready-reoffer.json, through lib_env_apply
# ready-reoffer (settings row lib.ready-reoffer[.<p>].<knob> > env > the
# registry default the fallbacks below mirror). TRIAGE_READY_REOFFER=0 returns
# from every function before any read or write. Root: the caller's argument.
# shellcheck shell=bash

if [ -n "${READY_REOFFER_LIB:-}" ]; then return 0 2>/dev/null; fi
READY_REOFFER_LIB=1
_RRO_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# _rro_knobs <project> — sets RRO_ON RRO_MIN RRO_MAX RRO_RLW RRO_PROBE.
# lib_env_apply runs in a subshell so its fail-closed exit cannot end the tick.
_rro_knobs() {
  local kv k v
  kv=$(
    exec 3>&1
    command -v lib_env_apply >/dev/null 2>&1 || . "$_RRO_LIB/lane-gate.sh" >/dev/null 2>&1 || exit 0
    trap 'for k in TRIAGE_READY_REOFFER TRIAGE_READY_REOFFER_MIN TRIAGE_READY_REOFFER_MAX TRIAGE_READY_REOFFER_RL_WAIT_MIN TRIAGE_READY_REOFFER_PROBE_MAX; do printf "%s\t%s\n" "$k" "${!k:-}" >&3; done' EXIT
    lib_env_apply ready-reoffer "${1:-}" >/dev/null 2>&1) || true
  while IFS=$'\t' read -r k v; do
    [ -n "$k" ] && [ -n "$v" ] || continue
    printf -v "$k" '%s' "$v"
  done <<<"$kv"
  # row lib.ready-reoffer[.<p>].TRIAGE_READY_REOFFER — 1 on, 0 off
  RRO_ON="${TRIAGE_READY_REOFFER:-1}"
  # row lib.ready-reoffer[.<p>].TRIAGE_READY_REOFFER_MIN — minutes
  RRO_MIN="${TRIAGE_READY_REOFFER_MIN:-30}"
  # row lib.ready-reoffer[.<p>].TRIAGE_READY_REOFFER_MAX — offers per key per 24h
  RRO_MAX="${TRIAGE_READY_REOFFER_MAX:-4}"
  # row lib.ready-reoffer[.<p>].TRIAGE_READY_REOFFER_RL_WAIT_MIN — minutes
  RRO_RLW="${TRIAGE_READY_REOFFER_RL_WAIT_MIN:-60}"
  # row lib.ready-reoffer[.<p>].TRIAGE_READY_REOFFER_PROBE_MAX — keys per tick
  RRO_PROBE="${TRIAGE_READY_REOFFER_PROBE_MAX:-10}"
  case "$RRO_ON" in 0) ;; *) RRO_ON=1 ;; esac
  case "$RRO_MIN" in ''|*[!0-9]*|0) RRO_MIN=30 ;; esac
  case "$RRO_MAX" in ''|*[!0-9]*|0) RRO_MAX=4 ;; esac
  case "$RRO_RLW" in ''|*[!0-9]*) RRO_RLW=60 ;; esac
  case "$RRO_PROBE" in ''|*[!0-9]*|0) RRO_PROBE=10 ;; esac
  return 0
}

# rro_on <project> — rc 0 when the re-offer is on for <project>.
rro_on() { _rro_knobs "${1:-}"; [ "$RRO_ON" = 1 ]; }

# _rro_dir <harness> <project> — the state dir path.
# _rro_board_prefix <harness> <project> — fleet.conf column 4 through the
# tracker seam (tracker_board_prefix, bin/lib/tracker.sh, BH-7919), in a
# subshell so no tracker function leaks into the caller. rc 1 when unreadable.
_rro_board_prefix() {
  (
    HARNESS="$1"
    declare -F tracker_board_prefix >/dev/null 2>&1 \
      || . "$1/bin/lib/tracker.sh" 2>/dev/null \
      || . "$(dirname "${BASH_SOURCE[0]}")/tracker.sh" 2>/dev/null \
      || exit 1
    tracker_board_prefix "$2"
  )
}

_rro_dir() { printf '%s/state/ready-reoffer/%s' "$1" "$2"; }

# _rro_log <harness> <project> <message> — one line in logs/<p>.log.
_rro_log() {
  mkdir -p "$1/logs" 2>/dev/null
  printf '%s [%s] %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$2" "$3" >> "$1/logs/$2.log" 2>/dev/null
  return 0
}

# _rro_offers_24h <offers-file> <now> — prints `<count>\t<newest epoch|0>` of
# the epochs inside 24h and rewrites the file with only those (tmp + mv). A
# file left with no line is deleted.
_rro_offers_24h() {
  local f="$1" now="$2" keep
  [ -e "$f" ] || { printf '0\t0\n'; return 0; }
  keep=$(awk -v n="$now" '$1 ~ /^[0-9]+$/ && $1 + 86400 > n { print $1 }' "$f" 2>/dev/null)
  if [ -z "$keep" ]; then
    rm -f "$f"
    printf '0\t0\n'; return 0
  fi
  if [ "$keep" != "$(cat "$f" 2>/dev/null)" ]; then
    printf '%s\n' "$keep" > "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f"
  fi
  printf '%s\n' "$keep" | awk '{ c++; if ($1 > m) m = $1 } END { printf "%d\t%d\n", c, m }'
}

# _rro_last <harness> <project> <id> — the last triage state of <id>: the
# decisions.tsv reason of a skip (`unchanged:triaged`), else its decision,
# else `verdict:<v>` from rows.json, else `none`.
_rro_last() {
  local d="$1/state/triage-state/$2" out=""
  out=$(awk -F'\t' -v k="$3" '$1 == k { o = ($3 == "skip" ? $4 : $3) } END { if (o != "") print o }' "$d/decisions.tsv" 2>/dev/null)
  [ -n "$out" ] || out=$(jq -r --arg k "$3" '[.[]? | select((.ticket_key // "" | tostring) == $k) | .verdict // empty][0] // empty | "verdict:" + tostring' "$d/rows.json" 2>/dev/null)
  printf '%s' "${out:-none}" | tr -s ' \t\r\n' '_'
}

# _rro_hold <thread-json> — maps a `triage-gate.sh --thread` in-app doc onto
# hold_classify's REST shape and prints its verdict line. Our own comments
# (the wrapper's self_actors / self_identities) are Bot, everyone else is User.
# An in-app ticket has no ai-build label, so the classifier is handed one: the
# label-absent rule is a GitHub-Issues convention.
_rro_hold() {
  local th="$1" iss cj
  iss=$(jq -c '(.doc // {}) as $d | ($d.ticket // $d.data // $d) as $t
    | {state: "open", title: ($t.title // ""), body: ($t.description // $t.body // ""),
       labels: ([($t.labels // [])[]? | if type == "object" then (.name // "") else tostring end] + ["ai-build"])}' <<<"$th" 2>/dev/null) || iss=""
  cj=$(jq -c '(.doc // {}) as $d | ($d.ticket // $d.data // $d) as $t
    | ([((.self_actors // "") + "," + (.self_identities // "")) | split(",")[] | gsub("^\\s+|\\s+$"; "") | ascii_downcase | select(. != "")]) as $self
    | [(if ($t.comments | type) == "array" then $t.comments else ($d.comments // []) end)[]? | select(type == "object")
       | (.author) as $a
       | (if ($a | type) == "object" then ($a.name // $a.userId // "") else ($a // .authorName // "") end | tostring | ascii_downcase) as $who
       | {body: ((.body // .content // .text // "") | tostring),
          created_at: ((.createdAt // .created_at // "") | tostring),
          user: {login: $who, type: (if ($self | index($who)) != null then "Bot" else "User" end)}}
       | if .user.type == "User" then . + {trust: "tracker"} else . end]' <<<"$th" 2>/dev/null) || cj=""
  [ -n "$iss" ] && [ -n "$cj" ] || { printf 'unreadable\tthread did not map\n'; return 0; }
  hold_classify "$iss" "$cj" 2>/dev/null || true
  return 0
}

# _rro_alert_cap <harness> <project> <dir> <id> <KEY> <count>
_rro_alert_cap() {
  local h="$1" p="$2" dir="$3" id="$4" k="$5" n="$6" last
  [ -e "$dir/$id.alerted" ] && return 0
  last=$(jq -r --arg k "$id" '[.[]? | select((.ticket_key // "" | tostring) == $k) | .reason // empty][0] // empty' \
    "$h/state/triage-state/$p/rows.json" 2>/dev/null | tr -s '\t\r\n' ' ' | cut -c1-200)
  [ -n "$last" ] || last=$(_rro_last "$h" "$p" "$id")
  if "$h/bin/lane-alert.sh" --id "ready-reoffer-$p-$k" --severity warn triage \
      "[$p] READY_REOFFER cap: $k re-offered $n times in 24h and still has no build. Last decision: $last. Read its thread and the shard lines in logs/$p.log (grep READY_REOFFER); launch it by hand or set it back to the client." \
      >/dev/null 2>&1; then
    printf '%s\n' "$(date +%s)" > "$dir/$id.alerted" 2>/dev/null
  fi
  return 0
}

# rro_scan <harness> <project> — always rc 0. See the header.
rro_scan() {
  local h="${1:-}" p="${2:-}"
  [ -n "$h" ] && [ -n "$p" ] || return 0
  _rro_knobs "$p"
  [ "$RRO_ON" = 1 ] || return 0
  local bp; bp=$(_rro_board_prefix "$h" "$p") || bp=""
  case "$bp" in ''|-) return 0 ;; esac
  command -v jq >/dev/null 2>&1 || return 0
  local view="$h/state/$p.gate.pending"
  [ -s "$view" ] || view="$h/state/$p.gate.json"
  [ -s "$view" ] || return 0
  local km="$h/state/$p.keymap.json" keymap='{}'
  [ -s "$km" ] && keymap=$(jq -c 'if type == "object" then . else {} end' "$km" 2>/dev/null)
  [ -n "$keymap" ] || keymap='{}'
  local cands
  if ! cands=$(jq -r --argjson km "$keymap" '
      to_entries[] | .value | if type == "array" then .[] else empty end
      | select(type == "object")
      | select(((.status // "") | ascii_downcase) == "todo")
      | select(((.triageVerdict // "") | ascii_downcase) == "ready")
      | select(((.waitingOn // "") | ascii_downcase) == "team")
      | (.id | tostring) as $id
      | [$id, (.key // $km[$id] // ""), ((.title // "") | gsub("[\\t\\r\\n\"]"; " "))] | @tsv' "$view" 2>/dev/null); then
    _rro_log "$h" "$p" "READY_REOFFER the gate state ${view##*/} is unreadable — no re-offer this tick"
    return 0
  fi
  local dir now minS f
  dir=$(_rro_dir "$h" "$p")
  mkdir -p "$dir/offers" 2>/dev/null || return 0
  now="${RRO_NOW:-$(date +%s)}"
  minS=$((RRO_MIN * 60))
  # shardfail markers older than 24h are spent.
  for f in "$dir"/*.shardfail; do
    [ -e "$f" ] || continue
    [ $(( now - $(awk 'NR==1{print $1+0}' "$f" 2>/dev/null || echo 0) )) -lt 86400 ] || rm -f "$f"
  done

  local next="" elig="" id key title first cnt newest sf rl rlat rows="$h/state/triage-state/$p/rows.json" cur=" "
  while IFS=$'\t' read -r -u 3 id key title; do
    [ -n "$id" ] || continue
    case "$id" in *[!A-Za-z0-9._-]*) continue ;; esac
    cur="$cur$id "
    first=$(awk -F'\t' -v i="$id" '$1 == i { print $2; exit }' "$dir/seen.tsv" 2>/dev/null)
    case "$first" in ''|*[!0-9]*) first="$now" ;; esac
    next="$next$id"$'\t'"$first"$'\n'
    [ -n "$key" ] || continue
    IFS=$'\t' read -r cnt newest < <(_rro_offers_24h "$dir/offers/$id" "$now")
    if [ "${cnt:-0}" -ge "$RRO_MAX" ]; then
      _rro_alert_cap "$h" "$p" "$dir" "$id" "$key" "$cnt"
      continue
    fi
    rm -f "$dir/$id.alerted"
    # O2: a rate-limit defer is offered after its window, never before.
    rl=$(jq -r --arg k "$id" '[.[]? | select((.ticket_key // "" | tostring) == $k)
          | select(.verdict == "queued")
          | select((.reason // "") | (startswith("DECISION defer:") and test("rate.?limit"; "i")))
          | .triaged_at][0] // empty' "$rows" 2>/dev/null) || rl=""
    sf=0
    [ -e "$dir/$id.shardfail" ] && sf=1
    if [ -n "$rl" ]; then
      rlat=$(date -u -d "$rl" +%s 2>/dev/null) || rlat=""
      case "$rlat" in ''|*[!0-9]*) continue ;; esac
      [ "$now" -ge $(( rlat + RRO_RLW * 60 )) ] || [ "$sf" = 1 ] || continue
      # E3 spacing still holds past the window: the queued row stays until rewritten.
      [ "$sf" = 0 ] && [ "${newest:-0}" -gt 0 ] && [ $(( now - newest )) -lt "$minS" ] && continue
    elif [ "$sf" = 0 ]; then
      [ $(( now - first )) -ge "$minS" ] || continue
      [ "${newest:-0}" -gt 0 ] && [ $(( now - newest )) -lt "$minS" ] && continue
    fi
    elig="$elig$first"$'\t'"$id"$'\t'"$key"$'\t'"$title"$'\n'
  done 3<<<"$cands"
  printf '%s' "$next" > "$dir/seen.tsv.tmp" 2>/dev/null && mv -f "$dir/seen.tsv.tmp" "$dir/seen.tsv"
  # Retention: a key that left the set loses its alert marker, and its offers
  # file once no line is inside 24h.
  for f in "$dir"/*.alerted "$dir"/offers/*; do
    [ -e "$f" ] || continue
    id="${f##*/}"; id="${id%.alerted}"
    case "$cur" in *" $id "*) continue ;; esac
    case "$f" in
      *.alerted) rm -f "$f" ;;
      *) _rro_offers_24h "$f" "$now" >/dev/null ;;
    esac
  done
  if [ -z "$elig" ]; then rm -f "$dir/keys.tsv"; return 0; fi
  elig=$(printf '%s' "$elig" | sort -t$'\t' -k1,1n)

  # Owner evidence. The census is ONE read, only now that a key is eligible.
  if ! declare -F job_builds_running >/dev/null 2>&1 || ! declare -F _jobs_req >/dev/null 2>&1; then
    # shellcheck source=bin/jobs-client.sh
    [ -r "$h/bin/jobs-client.sh" ] && . "$h/bin/jobs-client.sh" >/dev/null 2>&1
  fi
  # shellcheck source=bin/lib/shard-building.sh
  declare -F shard_building_why >/dev/null 2>&1 || . "$_RRO_LIB/shard-building.sh" 2>/dev/null
  # shellcheck source=bin/lib/open-pr-precheck.sh
  declare -F open_pr_for_key >/dev/null 2>&1 || . "$_RRO_LIB/open-pr-precheck.sh" 2>/dev/null
  # shellcheck source=bin/lib/hold.sh
  declare -F hold_classify >/dev/null 2>&1 || . "$_RRO_LIB/hold.sh" 2>/dev/null
  # shellcheck source=bin/lib/ticket-lock.sh
  declare -F tl_acquire >/dev/null 2>&1 || . "$_RRO_LIB/ticket-lock.sh" 2>/dev/null
  local census why
  census=$(mktemp "${TMPDIR:-/tmp}/rro-census.XXXXXX" 2>/dev/null) || return 0
  if declare -F shard_building_census >/dev/null 2>&1 && declare -F job_builds_running >/dev/null 2>&1; then
    shard_building_census "$h" "$p" "$census"
  else
    printf '#unreadable\n' > "$census"
  fi
  if grep -q '^#unreadable' "$census" 2>/dev/null; then
    rm -f "$census" "$dir/keys.tsv"
    _rro_log "$h" "$p" "READY_REOFFER the jobs ledger census is unreadable — no key offered this tick"
    return 0
  fi

  local out="" probes=0 left="" slug="" pu ku body rc st ph ans th hv tlf last drop
  slug=$("$h/bin/fleet-conf.sh" "$p" repo 2>/dev/null) || slug=""
  pu=$(jq -rn --arg v "$p" '$v|@uri' 2>/dev/null) || pu="$p"
  while IFS=$'\t' read -r -u 3 first id key title; do
    [ -n "$id" ] || continue
    drop=""
    # D1 local locks, D2 the census (both through shard_building_why), by key and by id.
    if command -v _sb_held >/dev/null 2>&1 && _sb_held "$h/locks/triage-key-$p-$id.lock"; then
      drop="building:triage-key lock held"
    elif why=$(shard_building_why "$h" "$p" 0 "$census" "$key" 2>/dev/null) || why=$(shard_building_why "$h" "$p" 0 "$census" "$id" 2>/dev/null); then
      drop="building:$why"
    fi
    if [ -z "$drop" ]; then
      if [ "$probes" -ge "$RRO_PROBE" ]; then left="$left $key"; continue; fi
      probes=$((probes + 1))
      # D3 the queue row and its lifecycle phase (one PK read).
      ku=$(jq -rn --arg v "$key" '$v|@uri' 2>/dev/null) || ku="$key"
      rc=0; body=$(_jobs_req GET "/api/queue?project=$pu&key=$ku&limit=1" 2>/dev/null) || rc=$?
      st=""; ph=""
      case "$rc" in
        0) if ! IFS=$'\t' read -r st ph < <(jq -er --arg p "$p" --arg k "$key" '
                 if (.queue | type) != "array" then error else
                 ([.queue[] | select(.project == $p and .ticket_key == $k)] | first
                  | if . == null then "-\t-" else [(.status // "-"), (.phase // "-")] | map(tostring) | join("\t") end) end' <<<"$body" 2>/dev/null); then
             drop="unreadable:queue"
           fi ;;
        2) st="-"; ph="-" ;;
        *) drop="unreadable:queue" ;;
      esac
      if [ -z "$drop" ]; then
        case "$st" in queued|claimed|ready|held) drop="queue-row:$st" ;; esac
      fi
      if [ -z "$drop" ]; then
        case "$ph" in plan_blocked|abandoned|ejected|in_queue) drop="phase:$ph" ;; esac
      fi
      # D4 an open PR names the key.
      if [ -z "$drop" ]; then
        rc=0; ans=""
        if [ -n "$slug" ] && declare -F open_pr_for_key >/dev/null 2>&1; then
          ans=$(open_pr_for_key "$slug" "$key" 2>/dev/null) || rc=$?
        else rc=2; fi
        case "$rc" in 0) drop="open-pr:${ans:-?}" ;; 1) ;; *) drop="unreadable:pr" ;; esac
      fi
      # D5 the client-court guard (BH-411), strict form.
      if [ -z "$drop" ]; then
        ans=$("$h/bin/triage-gate.sh" "$p" --buildable-strict "$id" 2>/dev/null) || ans=""
        [ "$ans" = OK ] || drop="client-court:${ans:-unreadable}"
      fi
      # D6 HOLD (comment or label) through bin/lib/hold.sh.
      if [ -z "$drop" ]; then
        if th=$("$h/bin/triage-gate.sh" "$p" --thread "$id" 2>/dev/null) && [ -n "$th" ] && declare -F hold_classify >/dev/null 2>&1; then
          hv=$(_rro_hold "$th")
          case "$hv" in
            held*) drop="held:${hv#*$'\t'}" ;;
            clear*) ;;
            *) drop="unreadable:hold" ;;
          esac
        else
          drop="unreadable:hold"
        fi
      fi
      # D7 the cross-harness lock: probe, and release at once on success.
      if [ -z "$drop" ] && declare -F tl_ns >/dev/null 2>&1 && tl_ns "$p" >/dev/null 2>&1 \
         && [ -n "${LOCKS_URL:-}" ] && [ -n "${LOCKS_TOKEN:-}" ] && declare -F tl_acquire >/dev/null 2>&1; then
        tlf="$dir/.tl-probe-$id"
        rc=0; ans=$(tl_acquire "$p" "$key" "$tlf" 2>/dev/null) || rc=$?
        case "$rc" in
          0) tl_release "$tlf" reoffer-probe ;;
          3) drop="lock:409 ${ans:-another harness}" ;;
        esac
        rm -f "$tlf" "$tlf.tmp"
      fi
    fi
    if [ -n "$drop" ]; then
      _rro_log "$h" "$p" "READY_REOFFER_DROP $key $drop"
      continue
    fi
    last=$(_rro_last "$h" "$p" "$id")
    out="$out$id"$'\t'"$key"$'\t'"$title"$'\t'"$(( (now - first) / 60 ))"$'\t'"$last"$'\n'
  done 3<<<"$elig"
  rm -f "$census"
  [ -n "$left" ] && _rro_log "$h" "$p" "READY_REOFFER probe cap $RRO_PROBE:$left left for the next tick"
  if [ -z "$out" ]; then rm -f "$dir/keys.tsv"; return 0; fi
  if ! { printf '%s' "$out" > "$dir/keys.tsv.tmp" && mv -f "$dir/keys.tsv.tmp" "$dir/keys.tsv"; } 2>/dev/null; then
    rm -f "$dir/keys.tsv.tmp"
    _rro_log "$h" "$p" "READY_REOFFER keys.tsv write failed — no re-offer this tick"
  fi
  return 0
}

# rro_keys_fresh <harness> <project> — the gate's read (bin/triage-gate.sh step
# 1g): rc 0 when keys.tsv is non-empty and younger than TRIAGE_READY_REOFFER_MIN;
# an older file is deleted unread. rc 1 otherwise, and always rc 1 when off.
rro_keys_fresh() {
  local h="${1:-}" p="${2:-}" f m
  [ -n "$h" ] && [ -n "$p" ] || return 1
  f="$(_rro_dir "$h" "$p")/keys.tsv"
  [ -e "$f" ] || return 1
  _rro_knobs "$p"
  [ "$RRO_ON" = 1 ] || return 1
  m=$(stat -c %Y "$f" 2>/dev/null || stat -f %m "$f" 2>/dev/null || echo 0)
  if [ $(( $(date +%s) - m )) -ge $((RRO_MIN * 60)) ]; then rm -f "$f"; return 1; fi
  [ -s "$f" ]
}

# rro_take_lines <harness> <project> — prints the tick's REOFFER lines. Acts
# only when GATE_REASON=ready-unbuilt; on any other tick keys.tsv stays.
rro_take_lines() {
  local h="${1:-}" p="${2:-}" dir f now id key title age last n
  [ "${GATE_REASON:-}" = ready-unbuilt ] || return 0
  [ -n "$h" ] && [ -n "$p" ] || return 0
  rro_keys_fresh "$h" "$p" || return 0
  dir=$(_rro_dir "$h" "$p"); f="$dir/keys.tsv"
  now="${RRO_NOW:-$(date +%s)}"
  while IFS=$'\t' read -r -u 3 id key title age last; do
    [ -n "$id" ] && [ -n "$key" ] || continue
    n=$(_rro_offers_24h "$dir/offers/$id" "$now" | cut -f1)
    n=$(( ${n:-0} + 1 ))
    # The spend ledger first: no line is printed without its offer row.
    if ! { mkdir -p "$dir/offers" && printf '%s\n' "$now" >> "$dir/offers/$id"; } 2>/dev/null; then
      _rro_log "$h" "$p" "READY_REOFFER_SKIP $key the offers ledger write failed — not offered"
      continue
    fi
    _rro_log "$h" "$p" "READY_REOFFER $key age=$age last=$last"
    rm -f "$dir/$id.shardfail"
    printf 'board gate: REOFFER %s "%s" (ready-unbuilt: %s is todo + triageVerdict ready + waitingOn team for %sm with no build, no queue row and no open PR; last triage state %s; re-offer %s of %s in 24h. Re-read the thread and launch per the queue rules if nothing blocks it. If you do not launch it this tick, write ONE line DECISION: %s :: defer :: <reason>)\n' \
      "$id" "$title" "$key" "$age" "$last" "$n" "$RRO_MAX" "$key"
  done 3< "$f"
  rm -f "$f"
  return 0
}

# rro_mark_shard_fail <harness> <project> <KEY> <rc> — bin/triage-shard.sh's
# rc != 0 branch: writes state/ready-reoffer/<p>/<KEY>.shardfail (epoch, rc),
# so the next scan offers the key again. Not for a pr-<n> shard.
rro_mark_shard_fail() {
  local h="${1:-}" p="${2:-}" k="${3:-}" rc="${4:-}" dir bp
  [ -n "$h" ] && [ -n "$p" ] && [ -n "$k" ] || return 0
  case "$k" in pr-*|*[!A-Za-z0-9._-]*) return 0 ;; esac
  _rro_knobs "$p"
  [ "$RRO_ON" = 1 ] || return 0
  bp=$(_rro_board_prefix "$h" "$p") || bp=""
  case "$bp" in ''|-) return 0 ;; esac
  dir=$(_rro_dir "$h" "$p")
  mkdir -p "$dir" 2>/dev/null || return 0
  printf '%s\t%s\n' "$(date +%s)" "$rc" > "$dir/$k.shardfail.tmp" 2>/dev/null && mv -f "$dir/$k.shardfail.tmp" "$dir/$k.shardfail"
  return 0
}
