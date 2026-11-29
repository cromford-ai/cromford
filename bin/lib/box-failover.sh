# shellcheck shell=bash
# bin/lib/box-failover.sh — SOURCED, never executed. Defines functions only;
# nothing runs on source. BH-10454 (BH-9594.4): box failover on broken
# credentials.
#
# bin/box-for.sh maps a project to its fleet.conf box. A box whose credential
# is dead strands its projects. The BH-9594 contract counts could-not-read
# records per box and credential class (box_cred_health.consecutive). A
# project with 2+ rows in project_box_order skips a box whose counter reached
# BOX_FAILOVER_N for any class.
#
# TWO HALVES, so box-for.sh (43 callers, 139 suites with a fake curl) makes no
# request, reads no knob and writes no file:
#
#   bf_read <project> <static>
#       Called by bin/box-for.sh. A pure LOCAL read of state/box-failover.json.
#       It prints exactly ONE line and returns rc 0 on every path. <static> is
#       box-for.sh's own answer (a box name or `local`). It prints the cached
#       `pick` only when the project's entry has r1 == <static>, a non-empty
#       pick, and now < the file's `until`. Every other case prints <static>:
#       no jq, no file, a file that is not a JSON object, no entry, a stale
#       order (rank 1 is not the fleet.conf box), an expired file.
#
#   bf_refresh [--alert]
#       Called by bin/box-failover-refresh.sh (lane box-failover-refresh, every
#       box, each minute), after lib_env_apply box-failover. Steps:
#         1. kill row BOX_FAILOVER 0: write {at, until, projects:{}}; no GET.
#         2. the file's `at` younger than BOX_FAILOVER_CACHE_S: stop; no GET.
#         3. one GET /api/box-failover (list form). A failed GET or an answer
#            with no `projects` array writes {projects:{}, unreadable:true}, so
#            box-for.sh prints fleet.conf at once. `.alerted` is kept.
#         4. per project with 2+ rows: r1 = rank 1, pick = the first healthy box
#            by rank (healthy: every health row has consecutive < N; no rows =
#            healthy). Rank 1 healthy, or no box healthy: pick = r1. A box that
#            is the hub's registry name is written `local`.
#         5. --alert (the hub only): a switched project with no `.alerted` entry
#            runs bin/alert-line.sh --id box-failover:<project>:<class> FIRST,
#            then records `.alerted[p] = class` only when that call returned 0.
#            The class is the first one (gh-app gh-pat board-api jobs) at or
#            over N on rank 1. The text names the class and registry names,
#            never a host address. A project back on r1 (or gone) loses its
#            `.alerted` entry, so a later outage alerts again.
#         6. one write: jq to a temp file in state/, then mv, under a 2 s flock
#            on state/box-failover.lock. until = at + BOX_FAILOVER_MAX_AGE_S.
#       rc 0 on every path. No lock is held across the GET.
#
# Knobs (catalog/lanes.d/_lib.box-failover.json), read by the lane through
# lib_env_apply box-failover:
#   BOX_FAILOVER            lib.box-failover.box_failover            (1)
#   BOX_FAILOVER_N          lib.box-failover.box_failover_n          (3)
#   BOX_FAILOVER_CACHE_S    lib.box-failover.box_failover_cache_s    (60)
#   BOX_FAILOVER_MAX_AGE_S  lib.box-failover.box_failover_max_age_s  (180)
# BOX_FAILOVER_NOW (epoch) is the clock seam for the suites.
#
# Doc: docs/ACCOUNT-ROUTING.md (Box failover on broken credentials).

# Contract order of the credential classes (routes/box-read-failures.js
# CRED_CLASSES): the alert names the first one at or over N on rank 1.
_BF_CLASSES='["gh-app","gh-pat","board-api","jobs"]'

# _bf_root — the harness root: $HARNESS, else $H, else two levels above this
# file (the _cnr_root rule of bin/lib/could-not-read.sh, BH-2613).
_bf_root() {
  local h="${HARNESS:-${H:-}}"
  [ -n "$h" ] || h=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." 2>/dev/null && pwd)
  printf '%s' "$h"
}

# _bf_int <value> <min> <fallback> — <value> when it is an integer >= min.
_bf_int() {
  case "${1:-}" in ''|*[!0-9]*) printf '%s' "$3"; return 0 ;; esac
  if [ "$1" -ge "$2" ]; then printf '%s' "$1"; else printf '%s' "$3"; fi
}

# _bf_now — BOX_FAILOVER_NOW when it is an integer, else the clock.
_bf_now() {
  local n
  n=$(_bf_int "${BOX_FAILOVER_NOW:-}" 0 "")
  [ -n "$n" ] || n=$(date -u +%s)
  printf '%s' "$n"
}

# _bf_hub <root> — the hub's registry name: HUB_BOX_NAME, else HARNESS_HUB_BOX,
# else the default bin/lib/deployment.sh gives it.
_bf_hub() {
  if [ -n "${HUB_BOX_NAME:-}" ]; then printf '%s' "$HUB_BOX_NAME"; return 0; fi
  if [ -n "${HARNESS_HUB_BOX:-}" ]; then printf '%s' "$HARNESS_HUB_BOX"; return 0; fi
  # shellcheck source=bin/lib/deployment.sh
  ( . "${HARNESS_DEPLOYMENT_FILE-$1/bin/lib/deployment.sh}" >/dev/null 2>&1 && printf '%s' "${HARNESS_HUB_BOX:-}" )
}

bf_read() {
  local p="${1:-}" static="${2:-}" h f now pick
  if [ -z "$p" ] || [ -z "$static" ] || ! command -v jq >/dev/null 2>&1; then
    printf '%s\n' "$static"; return 0
  fi
  h=$(_bf_root)
  f="$h/state/box-failover.json"
  if [ -z "$h" ] || [ ! -f "$f" ] || [ ! -s "$f" ]; then printf '%s\n' "$static"; return 0; fi
  now=$(_bf_now)
  pick=$(jq -r --arg p "$p" --arg s "$static" --argjson now "$now" '
    if type != "object" then ""
    else (.projects // {} | if type == "object" then .[$p] else null end) as $e
      | if ($e | type) == "object" and $e.r1 == $s and (($e.pick // "") | type) == "string"
           and ($e.pick // "") != "" and ((.until // 0) | type) == "number" and $now < (.until // 0)
          then $e.pick else "" end
    end' "$f" 2>/dev/null) || pick=""
  case "$pick" in
    ''|*[!A-Za-z0-9_-]*) printf '%s\n' "$static" ;;
    *) printf '%s\n' "$pick" ;;
  esac
  return 0
}

# _bf_write <root> <jq program> [jq args...] — one write of
# state/box-failover.json: the program runs over the current file (or {}),
# to a temp file in state/, then mv, under a 2 s flock. rc 0 on every path.
_bf_write() {
  local h="$1" prog="$2" f
  shift 2
  f="$h/state/box-failover.json"
  # state/ exists on every box; without it (or when it is not a directory)
  # nothing is written and box-for.sh prints the fleet.conf box.
  [ -d "$h/state" ] || return 0
  (
    if command -v flock >/dev/null 2>&1; then flock -w 2 9 || exit 0; fi
    tmp=$(mktemp "$h/state/.box-failover.XXXXXX") || exit 0
    if [ -s "$f" ] && jq -e 'type == "object"' "$f" >/dev/null 2>&1; then cat "$f"; else echo '{}'; fi \
      | jq -c "$@" "$prog" > "$tmp" && mv "$tmp" "$f" || rm -f "$tmp"
  ) 2>/dev/null 9>>"$h/state/box-failover.lock"
  return 0
}

bf_refresh() {
  local alert=0 h now f kill n cs age at out res hub p r1 pick cls cnt rr1 rpick
  [ "${1:-}" = --alert ] && alert=1
  command -v jq >/dev/null 2>&1 || return 0
  h=$(_bf_root)
  [ -n "$h" ] || return 0
  now=$(_bf_now)
  f="$h/state/box-failover.json"
  # Fallbacks of the rows lib.box-failover.box_failover (1),
  # lib.box-failover.box_failover_n (3), lib.box-failover.box_failover_cache_s
  # (60) and lib.box-failover.box_failover_max_age_s (180).
  [ "${BOX_FAILOVER:-1}" = 0 ] && kill=0 || kill=1
  n=$(_bf_int "${BOX_FAILOVER_N:-}" 1 3)
  cs=$(_bf_int "${BOX_FAILOVER_CACHE_S:-}" 0 60)
  age=$(_bf_int "${BOX_FAILOVER_MAX_AGE_S:-}" 60 180)

  if [ "$kill" = 0 ]; then
    _bf_write "$h" '{at: $at, until: $u, projects: {}, alerted: (.alerted // {})}' \
      --argjson at "$now" --argjson u "$((now + age))"
    return 0
  fi

  if [ -s "$f" ] && [ "$cs" -gt 0 ]; then
    at=$(jq -r 'if type == "object" and ((.at // null) | type) == "number" then .at else "" end' "$f" 2>/dev/null) || at=""
    if [ -n "$at" ] && [ "$now" -ge "$at" ] 2>/dev/null && [ $((now - at)) -lt "$cs" ]; then
      return 0
    fi
  fi

  if ! command -v _jobs_req >/dev/null 2>&1; then
    # shellcheck source=bin/jobs-client.sh
    . "$h/bin/jobs-client.sh" >/dev/null 2>&1 || true
  fi
  out=""
  if command -v _jobs_req >/dev/null 2>&1 && command -v jobs_configured >/dev/null 2>&1 \
     && jobs_configured && [ -n "${HARNESS_SECRET:-}" ]; then
    out=$(_jobs_req GET "/api/box-failover" 2>/dev/null) || out=""
  fi
  if ! jq -e 'type == "object" and (.projects | type == "array")' >/dev/null 2>&1 <<<"$out"; then
    _bf_write "$h" '{at: $at, until: $u, projects: {}, unreadable: true, alerted: (.alerted // {})}' \
      --argjson at "$now" --argjson u "$((now + age))"
    return 0
  fi

  hub=$(_bf_hub "$h")
  # One TSV row per project with 2+ rows: project, r1, pick, class, count
  # (raw registry names; class and count are empty when not switched).
  res=$(jq -r --argjson n "$n" --argjson cls "$_BF_CLASSES" '
    def healthy: all((.health // [])[]; (.consecutive // 0) < $n);
    def name: type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$");
    .projects[]
    | select((.project | name) and ((.order // []) | type == "array"))
    | .project as $p
    | ([.order[] | select(.box | name)] | sort_by(.rank)) as $o
    | select(($o | length) >= 2)
    | $o[0] as $r1
    | ([$o[] | select(healthy)] | .[0]) as $pk
    | if $pk == null or $pk.rank == $r1.rank then [$p, $r1.box, $r1.box, "", ""]
      else ([ ($r1.health // [])[] | select((.consecutive // 0) >= $n) ]) as $bad
        | ([ $cls[] as $c | $bad[] | select(.cred_class == $c) ] + $bad | .[0]) as $b
        | [$p, $r1.box, $pk.box, ($b.cred_class // "unknown"), ($b.consecutive // 0 | tostring)]
      end
    | @tsv' <<<"$out" 2>/dev/null) || res=""

  # The projects object and the alerted object, built in the shell so the
  # alert call runs before its record.
  local projects='{}' alerted prev
  alerted=$(jq -c 'if type == "object" and ((.alerted // {}) | type) == "object" then (.alerted // {}) else {} end' "$f" 2>/dev/null) || alerted='{}'
  [ -n "$alerted" ] || alerted='{}'
  local keep='{}'
  while IFS=$'\t' read -r p r1 pick cls cnt; do
    [ -n "$p" ] || continue
    rr1="$r1"; rpick="$pick"
    [ -n "$hub" ] && [ "$r1" = "$hub" ] && rr1=local
    [ -n "$hub" ] && [ "$pick" = "$hub" ] && rpick=local
    if [ "$pick" != "$r1" ]; then
      projects=$(jq -c --arg p "$p" --arg r "$rr1" --arg k "$rpick" --arg c "$cls" \
        '. + {($p): {r1: $r, pick: $k, switched: true, cred_class: $c}}' <<<"$projects")
      prev=$(jq -r --arg p "$p" '.[$p] // ""' <<<"$alerted")
      if [ -n "$prev" ]; then
        keep=$(jq -c --arg p "$p" --arg c "$prev" '. + {($p): $c}' <<<"$keep")
      elif [ "$alert" = 1 ]; then
        if "$h/bin/alert-line.sh" --id "box-failover:$p:$cls" --project "$p" \
             "box-failover: $p moved from $r1 to $pick: $cls failed $cnt consecutive reads on $r1 (BOX_FAILOVER_N=$n)" >/dev/null 2>&1; then
          keep=$(jq -c --arg p "$p" --arg c "$cls" '. + {($p): $c}' <<<"$keep")
        fi
      fi
    else
      projects=$(jq -c --arg p "$p" --arg r "$rr1" \
        '. + {($p): {r1: $r, pick: $r, switched: false, cred_class: null}}' <<<"$projects")
    fi
  done <<<"$res"

  _bf_write "$h" '{at: $at, until: $u, projects: $pr, alerted: $al}' \
    --argjson at "$now" --argjson u "$((now + age))" --argjson pr "$projects" --argjson al "$keep"
  return 0
}
