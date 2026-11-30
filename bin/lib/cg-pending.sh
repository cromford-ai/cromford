# shellcheck shell=bash
# bin/lib/cg-pending.sh — SOURCED, never executed. Defines functions only;
# nothing runs on source. BH-10452 (BH-9555.2): a call-guard refusal with ready
# work pending is a failure, not a skip.
#
# THE DEFECT. A triage tick on gate `RUN queue-pending` handed bin/agent-call.sh
# no AGENT_CALL_FP, so the call-guard keyed the call on its fallback
# `-:<HEAD>:p<prompt sha>` (bin/lib/call-guard.sh call_guard_fp). An unchanged
# queue repeated that fingerprint, the third call in the window was refused rc
# 74, and bin/lib/rt/launch.sh logged it `rc=skip` with an rc 0 beat. Ready work
# waited and nothing said so.
#
# This lib gives the triage call and the shard call a fingerprint that carries
# the pending queue and the box health, and makes a refusal with pending work a
# counted, alerted failure:
#
#   cg_line_pending <line>              rc 0 when a queue line is pending work;
#       rc 1 when its text says the PR is merged (CG_MERGED_RE below).
#   cg_pending_keys <h> <p> [key]       the sorted unique keys of rq_lines <h> <p>
#       (the one scoped ready-queue reader, bin/lib/ready-queue.sh) whose line
#       is pending; with [key], only that key.
#   cg_pending_hash <h> <p>             8 hex: sha256 of `<keys joined by ,>|a<bucket>`.
#       bucket = floor(oldest_age_s / TRIAGE_CG_AGE_BUCKET_S). oldest_age_s is
#       now minus the smallest first-seen epoch of the current keys, read from
#       state/cg-pending/<p>.seen (`<KEY> <epoch>` lines), which this function
#       rewrites with only the current keys (mktemp + mv). The queue line BYTES
#       are never hashed: sessions restamp them (bin/triage-gate.sh).
#   cg_box_health_vec <h>               sorted `<cred_class>=<ok|failing>` joined
#       by `,` from GET /api/box-read-failures?box=<cnr_box>, cached in
#       state/box-health.json ({at, box, vec}) for CG_HEALTH_TTL_S. A failed
#       read prints the cached vec whatever its age, else `-`.
#   cg_fp_tag <h> <p>                   `q<qhash>:h<8 hex of sha256(health vec)>`.
#   cg_work_pending <h> <p> <gate>      rc 0 when the kill row is on, the gate is
#       `RUN queue-pending` or `RUN ts-deferred`, and a key is pending.
#   cg_key_pending <h> <p> <key>        rc 0 when the kill row is on and <key> has
#       a pending line.
#   cg_last_outcome <h> <p> <key>       `<action>\t<reason>` of the newest
#       `[<p>] ... <KEY> :: <action> :: <reason>` line in the last 5000 lines of
#       logs/decisions.log; nothing when there is none.
#   cg_pending_refused <h> <p> <key|-> <gate> <fp>
#       (a) POST /api/cg-pending-refusals {project, key, gate, fp, box}; a
#       failed POST appends `cg-pending: counter row not written (rc N)` to the
#       project log. (b) THEN one bin/alert-line.sh line, id
#       call-guard-pending:<p>, at most once per CALL_GUARD_PENDING_ALERT_S
#       (stamp state/cg-pending/<p>.alerted). The alert runs whatever the POST
#       answered.
#   cg_knobs_load <p>                   fills the four knobs below from their
#       lib.call-guard.* settings rows (lib_env_apply call-guard, in a
#       subshell) when the env does not set them. Fail-open: the code defaults.
#
# Knobs (catalog/lanes.d/_lib.call-guard.json, rows lib.call-guard.<name>):
#   CALL_GUARD_PENDING_FAIL     1   kill row; 0 = a refusal logs rc=skip as before
#   CALL_GUARD_PENDING_ALERT_S  3600 alert dedupe window per project
#   TRIAGE_CG_AGE_BUCKET_S      3600 age bucket of the queue fingerprint
#   CG_HEALTH_TTL_S             60   box health cache; 0 = read every call
# CG_NOW is a test seam for the clock. Every function returns 0 unless stated.
# Doc: docs/CALL-GUARD.md "A refusal with work pending", docs/STATE-STORES.md.

# A merged-PR line is not pending work. Whole words only: `unmerged`, `not
# merged`, `awaiting merge`, `merge queue` and `merge-ready` do not match.
CG_MERGED_RE='(\bPR ?#?[0-9]+ (is |was |got )?merged\b|\bmerged (as|in|via) (PR ?)?#[0-9]+|\bmerged PR\b)'

# _cgp_int <value> <default> <min> — a non-negative integer >= min, else default.
_cgp_int() {
  case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2"; return 0 ;; esac
  if [ "$1" -lt "$3" ]; then printf '%s' "$2"; else printf '%s' "$1"; fi
}
_cgp_now() { _cgp_int "${CG_NOW:-}" "$(date +%s)" 0; }
_cgp_safe() { printf '%s' "${1:-}" | tr -c 'A-Za-z0-9._-' '_'; }
_cgp_sha8() { sha256sum | cut -c1-8; }

# _cgp_libs <harness> — the two libs this one reads, sourced once.
_cgp_libs() {
  local h="${1:-}"
  [ -n "$h" ] || return 1
  # shellcheck source=bin/lib/ready-queue.sh
  command -v rq_lines >/dev/null 2>&1 || { [ -r "$h/bin/lib/ready-queue.sh" ] && HARNESS="$h" . "$h/bin/lib/ready-queue.sh"; }
  # shellcheck source=bin/lib/could-not-read.sh
  command -v cnr_box >/dev/null 2>&1 || { [ -r "$h/bin/lib/could-not-read.sh" ] && . "$h/bin/lib/could-not-read.sh"; }
  command -v rq_lines >/dev/null 2>&1
}

# _cgp_jobs <harness> — the jobs client, for _jobs_req.
_cgp_jobs() {
  command -v _jobs_req >/dev/null 2>&1 && return 0
  # shellcheck source=/dev/null
  [ -n "${1:-}" ] && [ -r "$1/bin/jobs-client.sh" ] && . "$1/bin/jobs-client.sh" 2>/dev/null
  command -v _jobs_req >/dev/null 2>&1
}

cg_knobs_load() {
  local p="${1:-}" v
  [ "${LANE_GATE_DISABLE:-0}" = 1 ] && return 0
  command -v lib_env_apply >/dev/null 2>&1 || return 0
  [ -n "${CALL_GUARD_PENDING_FAIL:-}" ] && [ -n "${CALL_GUARD_PENDING_ALERT_S:-}" ] \
    && [ -n "${TRIAGE_CG_AGE_BUCKET_S:-}" ] && [ -n "${CG_HEALTH_TTL_S:-}" ] && return 0
  v=$( lib_env_apply call-guard "$p" >/dev/null 2>&1
       printf '%s %s %s %s' "${CALL_GUARD_PENDING_FAIL:--}" "${CALL_GUARD_PENDING_ALERT_S:--}" \
         "${TRIAGE_CG_AGE_BUCKET_S:--}" "${CG_HEALTH_TTL_S:--}" ) || return 0
  # shellcheck disable=SC2086
  set -- $v
  [ -z "${CALL_GUARD_PENDING_FAIL:-}" ] && [ "${1:--}" != - ] && export CALL_GUARD_PENDING_FAIL="$1"
  [ -z "${CALL_GUARD_PENDING_ALERT_S:-}" ] && [ "${2:--}" != - ] && export CALL_GUARD_PENDING_ALERT_S="$2"
  [ -z "${TRIAGE_CG_AGE_BUCKET_S:-}" ] && [ "${3:--}" != - ] && export TRIAGE_CG_AGE_BUCKET_S="$3"
  [ -z "${CG_HEALTH_TTL_S:-}" ] && [ "${4:--}" != - ] && export CG_HEALTH_TTL_S="$4"
  return 0
}

cg_line_pending() {
  grep -qiE -- "$CG_MERGED_RE" <<<"${1:-}" && return 1
  return 0
}

cg_pending_keys() {
  local h="${1:-}" p="${2:-}" k="${3:-}" lines
  _cgp_libs "$h" || return 0
  lines=$(HARNESS="$h" rq_lines "$h" "$p" 2>/dev/null)
  [ -n "$lines" ] || return 0
  lines=$(grep -viE -- "$CG_MERGED_RE" <<<"$lines")
  [ -n "$lines" ] || return 0
  lines=$(awk 'match($0, /[A-Z]+-[0-9]+/) { print substr($0, RSTART, RLENGTH) }' <<<"$lines" | LC_ALL=C sort -u)
  if [ -n "$k" ]; then
    grep -xF -- "$k" <<<"$lines"
  else
    [ -n "$lines" ] && printf '%s\n' "$lines"
  fi
  return 0
}

cg_pending_hash() {
  local h="${1:-}" p="${2:-}" keys now b f d tmp oldest age
  [ -n "$h" ] && [ -n "$p" ] || { printf '%s\n' "$(printf '|a0' | _cgp_sha8)"; return 0; }
  keys=$(cg_pending_keys "$h" "$p")
  now=$(_cgp_now)
  b=$(_cgp_int "${TRIAGE_CG_AGE_BUCKET_S:-}" 3600 1)
  d="$h/state/cg-pending"; f="$d/$(_cgp_safe "$p").seen"
  oldest="$now"
  if [ -n "$keys" ]; then
    # first-seen epoch per current key: the stored one, else now.
    local seen
    if [ -r "$f" ]; then
      seen=$(awk -v now="$now" '
        NR == FNR { if ($2 ~ /^[0-9]+$/) e[$1] = $2; next }
        $1 != "" { print $1, (($1 in e) ? e[$1] : now) }' "$f" - <<<"$keys")
    else
      seen=$(awk -v now="$now" '$1 != "" { print $1, now }' <<<"$keys")
    fi
    oldest=$(awk -v m="$now" '$2 + 0 < m { m = $2 + 0 } END { print m }' <<<"$seen")
    if mkdir -p "$d" 2>/dev/null && tmp=$(mktemp "$d/.seen.XXXXXX" 2>/dev/null); then
      printf '%s\n' "$seen" > "$tmp" && mv -f "$tmp" "$f" 2>/dev/null || rm -f "$tmp"
    fi
  else
    rm -f "$f" 2>/dev/null
  fi
  age=$(( now - oldest )); [ "$age" -ge 0 ] || age=0
  printf '%s|a%s' "$(printf '%s' "$keys" | paste -sd, -)" "$(( age / b ))" | _cgp_sha8
  return 0
}

cg_box_health_vec() {
  local h="${1:-}" box ttl now c at cbox cvec out vec tmp
  [ -n "$h" ] || { echo -; return 0; }
  _cgp_libs "$h" >/dev/null 2>&1
  box=$(command -v cnr_box >/dev/null 2>&1 && HARNESS="$h" cnr_box 2>/dev/null | head -1)
  box=$(printf '%s' "$box" | tr -cd 'A-Za-z0-9_-')
  c="$h/state/box-health.json"
  cvec=""; cbox=""; at=0
  if [ -r "$c" ] && command -v jq >/dev/null 2>&1; then
    at=$(jq -r '.at // 0 | tostring' "$c" 2>/dev/null); case "$at" in ''|*[!0-9]*) at=0 ;; esac
    cbox=$(jq -r '.box // "" | tostring' "$c" 2>/dev/null)
    cvec=$(jq -r 'if has("vec") then (.vec | tostring) else "-" end' "$c" 2>/dev/null) || cvec="-"
  fi
  [ -n "$box" ] || { printf '%s\n' "${cvec:--}"; return 0; }
  ttl=$(_cgp_int "${CG_HEALTH_TTL_S:-}" 60 0)
  now=$(_cgp_now)
  if [ "$cbox" = "$box" ] && [ "$ttl" -gt 0 ] && [ $(( now - at )) -lt "$ttl" ] && [ "$cvec" != - ]; then
    printf '%s\n' "$cvec"; return 0
  fi
  if _cgp_jobs "$h" && out=$(_jobs_req GET "/api/box-read-failures?box=$box" 2>/dev/null) \
     && vec=$(jq -r 'if (.health | type) == "array" then
                   [.health[] | "\(.cred_class)=\(if ((.consecutive // 0) | tonumber) > 0 then "failing" else "ok" end)"]
                   | sort | join(",") else error("no health") end' <<<"$out" 2>/dev/null); then
    # No state/ dir: no cache, the next call reads again.
    if tmp=$(mktemp "$c.XXXXXX" 2>/dev/null); then
      jq -nc --argjson at "$now" --arg b "$box" --arg v "$vec" '{at:$at, box:$b, vec:$v}' > "$tmp" 2>/dev/null \
        && mv -f "$tmp" "$c" 2>/dev/null || rm -f "$tmp"
    fi
    printf '%s\n' "$vec"; return 0
  fi
  if [ "$cbox" = "$box" ] && [ -n "$cvec" ]; then printf '%s\n' "$cvec"; else echo -; fi
  return 0
}

cg_fp_tag() {
  local h="${1:-}" p="${2:-}" q v
  q=$(cg_pending_hash "$h" "$p")
  v=$(cg_box_health_vec "$h")
  printf 'q%s:h%s\n' "$q" "$(printf '%s' "$v" | _cgp_sha8)"
  return 0
}

cg_work_pending() {
  local h="${1:-}" p="${2:-}" g="${3:-}"
  [ "${CALL_GUARD_PENDING_FAIL:-1}" != 0 ] || return 1
  case "$g" in "RUN queue-pending"|"RUN ts-deferred") ;; *) return 1 ;; esac
  [ -n "$(cg_pending_keys "$h" "$p")" ]
}

cg_key_pending() {
  local h="${1:-}" p="${2:-}" k="${3:-}"
  [ "${CALL_GUARD_PENDING_FAIL:-1}" != 0 ] || return 1
  [ -n "$k" ] || return 1
  [ -n "$(cg_pending_keys "$h" "$p" "$k")" ]
}

cg_last_outcome() {
  local h="${1:-}" p="${2:-}" k="${3:-}" f
  [ -n "$h" ] && [ -n "$p" ] && [ -n "$k" ] || return 0
  f="$h/logs/decisions.log"
  [ -r "$f" ] || return 0
  tail -n 5000 "$f" 2>/dev/null | awk -v tag="[$p] " -v key="$k" '
    index($0, tag) == 0 { next }
    {
      i = index($0, " " key " :: "); if (i == 0) next
      rest = substr($0, i + length(key) + 5)
      j = index(rest, " :: ")
      if (j == 0) { a = rest; r = "" } else { a = substr(rest, 1, j - 1); r = substr(rest, j + 4) }
      gsub(/^ +| +$/, "", a)
      last = a "\t" r
    }
    END { if (last != "") print last }'
  return 0
}

cg_pending_refused() {
  local h="${1:-}" p="${2:-}" k="${3:--}" g="${4:-}" fp="${5:-}" box body rc keys n list now st last win
  [ -n "$h" ] && [ -n "$p" ] || return 0
  _cgp_libs "$h" >/dev/null 2>&1
  box=$(command -v cnr_box >/dev/null 2>&1 && HARNESS="$h" cnr_box 2>/dev/null | head -1)
  # (a) the counter row.
  rc=127
  if _cgp_jobs "$h" && command -v jq >/dev/null 2>&1; then
    body=$(jq -nc --arg p "$p" --arg k "$k" --arg g "${g#RUN }" --arg fp "$fp" --arg b "$box" \
      '{project:$p, gate:$g, fp:$fp} + (if $k == "-" or $k == "" then {} else {key:$k} end)
       + (if $b == "" then {} else {box:$b} end)' 2>/dev/null) || body=""
    if [ -n "$body" ]; then
      rc=0; _jobs_req POST /api/cg-pending-refusals "$body" >/dev/null 2>&1 </dev/null || rc=$?
    fi
  fi
  if [ "$rc" != 0 ]; then
    mkdir -p "$h/logs" 2>/dev/null
    echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') [$p] cg-pending: counter row not written (rc $rc)" >> "$h/logs/$p.log" 2>/dev/null
  fi
  # (b) one deduped alert, after the row, whatever the POST answered.
  now=$(_cgp_now)
  win=$(_cgp_int "${CALL_GUARD_PENDING_ALERT_S:-}" 3600 0)
  st="$h/state/cg-pending/$(_cgp_safe "$p").alerted"
  last=$(head -1 "$st" 2>/dev/null); case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $(( now - last )) -ge "$win" ] || return 0
  keys=$(cg_pending_keys "$h" "$p")
  n=$(grep -c . <<<"$keys")
  list=$(head -5 <<<"$keys" | paste -sd, - | sed 's/,/, /g')
  [ "$n" -gt 5 ] && list="$list, ..."
  # bin/alert-line.sh exits 0 on every path, so the stamp is written only for
  # an alert that ran.
  [ -x "$h/bin/alert-line.sh" ] || return 0
  HARNESS="$h" "$h/bin/alert-line.sh" --severity warn --id "call-guard-pending:$p" --project "$p" \
    "[call-guard] $p: refused a paid call with $n ready ticket(s) pending (${list:--}) — fp unchanged; check the queue" \
    >/dev/null 2>&1 </dev/null
  mkdir -p "${st%/*}" 2>/dev/null && printf '%s\n' "$now" > "$st" 2>/dev/null
  return 0
}
