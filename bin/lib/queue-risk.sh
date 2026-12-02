#!/bin/bash
# gh-identity: raw-by-design — its label writes (the scorer's add, the stale and batch-victim removes) run INSIDE mc_enqueue_mergify, on the identity the conductor already armed for this repo, the same identity that writes the merge-queue label right after them; a second mint here would override that choice.
# bin/lib/queue-risk.sh — THE BREAK-RISK SCORE IN THE MERGE QUEUE (BH-5430).
# Sourced, never executed.
#
#   qr_rules_load                       the weights, globs, size limits and
#                                       threshold from settings rows
#   qr_mode                             queue_risk.mode: off|shadow|enforce
#   qr_score <files> <lines> <nfiles> <slug> <num>
#                                       `<score>\t<threshold>\t<solo|batch>\t<reasons>`
#   qr_enqueue_step <slug> <num> <head> mc_enqueue_mergify's block; rc 0 always
#   qr_share_daily                      the daily QRISK_SHARE line (BH-10643)
#   qr_culprit_route <slug> <num> <head> the repeat-culprit quarantine (BH-11284)
#
# WHY. Mergify batches PRs in arrival order (batch_size 8) and stacks each batch
# on the ones ahead of it, so one risky PR fails its own batch and every stacked
# batch behind it, and Mergify then bisects for ~20 minutes a round. On
# 2026-10-08 that held every merge for more than 1.5 hours. A PR that is likely
# to break goes into the `solo` queue (batch_size 1, config/mergify/template.yml)
# instead: it costs its own CI run and takes nobody down with it.
#
# THE SCORE is a sum of cheap signals, each counted ONCE per PR (not per file),
# each with a weight row. The path signals read a glob row; the others read
# the PR object (lines, files), main's tree (new tests) and the conductor's
# attempt ledger (prior culprit verdicts, prior pre-queue reds):
#   shared_lib ci_config registry generated share_mirror schema  a path matches
#   new_tests        a test-shaped path that main ($HARNESS) does not have yet
#   size             lines >= size_lines; >= size_lines_big counts it twice
#   size_files       changed files >= size_files
#   ejected_before   per `bejculprit <slug>#<n>` ledger line, capped at 2x
#   prequeue_red     any `pqred <slug>#<n>` ledger line (BH-4545's park mark)
# score >= threshold is solo. Every row is a settings row (queue_risk.*); the
# QR_*_DEFAULT constants below are only the fallbacks, used on rc 2 (no row).
# An unreadable row (rc 1, or a non-integer weight) also uses the fallback and
# puts `rows-unreadable` in the reasons: the rows tune routing, they are not a
# safety gate, so an outage still routes.
#
# UNKNOWN RISK IS TODAY'S ROUTING, NEVER SOLO. A PR whose file list cannot be
# read is `batch` with the reason files-unavailable. That is the opposite of
# qp_impact's serial-on-unknown on purpose: a GitHub blip must not put every PR
# in a size-1 lane and cut merge throughput 8x, and `batch` is exactly what the
# queue did for every PR before this lib.
#
# The root is ${HARNESS:-${H:-}} and nothing else (D43): empty is a silent rc 0.
# Bash 4, jq; no awk.
[ -n "${_QR_LOADED:-}" ] && return 0
_QR_LOADED=1

QR_SIGNALS='shared_lib ci_config registry generated share_mirror schema new_tests size size_files ejected_before prequeue_red'
QR_PATH_SIGNALS='shared_lib ci_config registry generated share_mirror schema'
QR_W_DEFAULT_shared_lib=30
QR_W_DEFAULT_ci_config=40
QR_W_DEFAULT_registry=25
QR_W_DEFAULT_generated=20
QR_W_DEFAULT_share_mirror=30
QR_W_DEFAULT_schema=40
QR_W_DEFAULT_new_tests=10
QR_W_DEFAULT_size=15
QR_W_DEFAULT_size_files=10
QR_W_DEFAULT_ejected_before=25
QR_W_DEFAULT_prequeue_red=20
QR_GLOBS_DEFAULT_shared_lib='bin/lib/*'
QR_GLOBS_DEFAULT_ci_config='.github/* .mergify.yml config/mergify/* bin/test-impact* bin/ci-plan.sh'
QR_GLOBS_DEFAULT_registry='catalog/* cron/* worker/jobs/src/index.js'
# The committed members of the `## Generated files` table
# (docs/verification-map/index/tail.md). catalog/lanes.json and cron/*.cron are
# generated and git-ignored, so they never appear in a PR diff.
QR_GLOBS_DEFAULT_generated='rules/CLAUDE.md env-templates/*'
QR_GLOBS_DEFAULT_share_mirror='bin/share/*'
QR_GLOBS_DEFAULT_schema='worker/jobs/schema.sql worker/*/schema.d/* *migrations/* worker/jobs/src/lib/core.js'
# BH-10643. Paths that count as neither `registry` nor `shared_lib`: a fragment
# of a *.d/ registry is one ticket's own file, it cannot break a sibling.
# Row queue_risk.globs.fragment.
QR_GLOBS_DEFAULT_fragment='catalog/lanes.d/*.knobs.d/* catalog/*.d/* bin/*.d/* config/*.d/*'
# BH-10643. The operator rule's exception paths: a PR that touches one routes
# solo whatever its score, and a manual queue-solo on such a PR is not alerted.
# Row queue_risk.globs.solo_paths.
QR_GLOBS_DEFAULT_solo_paths='.github/* .mergify.yml config/mergify/* bin/merge-conductor.sh bin/merge-conductor.d/* config/merge-conductor.d/* bin/lib/mc/* bin/lib/merge-conductor-lib.sh bin/lib/queue-risk.sh bin/mergify-template.sh'
# BH-10643. A bin/lib/ path counts shared_lib only when this many top-level
# bin/*.sh lanes source it. Row queue_risk.shared_lib_min_lanes.
QR_SHARED_LIB_MIN_LANES_DEFAULT=3
# BH-10643. The daily QRISK_SHARE window in hours (row
# queue_risk.solo_share_hours), and the solo share in percent above which one
# warn alert goes out (row queue_risk.solo_share_max).
QR_SOLO_SHARE_HOURS_DEFAULT=24
QR_SOLO_SHARE_MAX_DEFAULT=40
# BH-10643. Rows of GET /api/queue-risk the daily share reads (newest first).
# 200 is the route's own maximum (LIST_MAX). Row queue_risk.share_read_limit.
QR_SHARE_READ_LIMIT_DEFAULT=200
# BH-10643. Rows of GET /api/queue-risk?repo=&pr= the label-source read takes
# (newest first) to find the PR's last tagged row. At most the route's 200.
# Row queue_risk.source_read_limit.
QR_SOURCE_READ_LIMIT_DEFAULT=20
QR_THRESHOLD_DEFAULT=50
QR_SIZE_LINES_DEFAULT=400
QR_SIZE_LINES_BIG_DEFAULT=1000
QR_SIZE_FILES_DEFAULT=15
# Not rows: the shape of a test file, and the culprit-verdict cap.
QR_NEW_TEST_GLOBS='tests/*-test.sh tests/mc/*-test.sh worker/jobs/test/*.test.js console-ui/tests/*.test.js'
QR_EJECT_CAP=2

_qr_root() { printf '%s' "${HARNESS:-${H:-}}"; }
_qr_log() { command -v mc_log >/dev/null 2>&1 && mc_log "$*"; return 0; }

# _qr_match <path> <glob> — `**` reads as `*`, and a bash `*` crosses `/`
# (risk-tier.sh's _rt_match).
_qr_match() {
  local p="$1" g="${2//\*\*/*}"
  # shellcheck disable=SC2053
  [[ $p == $g ]]
}

# _qr_first <files-file> <globs> — the first path matching any glob.
_qr_first() {
  local p g gs=()
  # read -a, never an unquoted expansion: `docs/*` would glob against the cwd.
  read -r -a gs <<<"$(printf '%s' "$2" | tr '\n\t' '  ')"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    for g in "${gs[@]}"; do _qr_match "$p" "$g" && { printf '%s' "$p"; return 0; }; done
  done < "$1"
  return 1
}

# _qr_lib_lanes <path> — how many top-level $root/bin/*.sh lanes source the
# bin/lib/ <path>, counted up to QR_SHARED_LIB_MIN_LANES (BH-10643). A source
# line is `.` or `source`, before any `#`, naming `/lib/<rel>` up to a quote,
# a space or the line end. A lib sourced only by other libs has 0 lanes. No
# root: prints the minimum, so an unknown tree keeps the old rule (any bin/lib/
# path counts). Local disk only, no model call.
_qr_lib_lanes() {
  local root rel re re2
  root=$(_qr_root)
  [ -n "$root" ] && [ -d "$root/bin" ] || { printf '%s' "$QR_SHARED_LIB_MIN_LANES"; return 0; }
  rel="${1#bin/lib/}"
  rel=$(printf '%s' "$rel" | sed 's/[][\.*^$()+?{}|]/\\&/g')
  re="^([^#]*[;&|[:space:]])?(\.|source)[[:space:]][^#]*/lib/${rel}([\"'[:space:]]|\$)"
  # re2: the guarded-source idioms, where the `.` line names a variable:
  # `for _P in "<dir>/lib/x.sh" ...; do . "$_P"` and `LIB="<dir>/lib/x.sh"`.
  re2="^[^#]*[\"'][^\"'#[:space:]]*/lib/${rel}[\"']"
  grep -lE -e "$re" -e "$re2" -- "$root"/bin/*.sh 2>/dev/null | head -n "$QR_SHARED_LIB_MIN_LANES" | grep -c . || true
}

# _qr_first_kept <files-file> <globs> <signal> — like _qr_first, for the
# registry and shared_lib signals: a path that matches a fragment glob does not
# count, and a shared_lib path counts only with QR_SHARED_LIB_MIN_LANES lanes.
_qr_first_kept() {
  local p g gs=() fs=() hit n
  read -r -a gs <<<"$(printf '%s' "$2" | tr '\n\t' '  ')"
  read -r -a fs <<<"$(printf '%s' "${QR_GLOBS_fragment-$QR_GLOBS_DEFAULT_fragment}" | tr '\n\t' '  ')"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    hit=0
    for g in "${gs[@]}"; do _qr_match "$p" "$g" && { hit=1; break; }; done
    [ "$hit" = 1 ] || continue
    for g in "${fs[@]}"; do _qr_match "$p" "$g" && { hit=0; break; }; done
    [ "$hit" = 1 ] || continue
    if [ "$3" = shared_lib ]; then
      n=$(_qr_lib_lanes "$p")
      [ "${n:-0}" -ge "$QR_SHARED_LIB_MIN_LANES" ] || continue
    fi
    printf '%s' "$p"; return 0
  done < "$1"
  return 1
}

# _qr_setting <key> <fallback> <int|globs> — prints the row, or the fallback on
# rc 2. rc 1 or a non-integer int prints the fallback and sets
# QR_RULES_UNREADABLE=1. Run in THIS shell (output to a file), never in $( ).
_qr_setting() {
  local v rc=0
  if ! command -v setting_get >/dev/null 2>&1; then printf '%s' "$2"; return 0; fi
  v=$(setting_get "$1" 2>/dev/null) || rc=$?
  case "$rc" in
    0) ;;
    2) printf '%s' "$2"; return 0 ;;
    *) QR_RULES_UNREADABLE=1; printf '%s' "$2"; return 0 ;;
  esac
  v=$(printf '%s' "$v" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  if [ "$3" = int ]; then
    case "$v" in ''|*[!0-9]*) QR_RULES_UNREADABLE=1; printf '%s' "$2"; return 0 ;; esac
    v=$((10#$v))
  fi
  printf '%s' "$v"
}

# THE ROWS ARE READ ONCE PER CONDUCTOR TICK (lead review of a74f4446). 21 rows
# and the mode are 22 serial worker GETs, each up to JOBS_TIMEOUT on a hung
# worker, so reading them per enqueue cost minutes. With MC_TICK_ID set, the
# first load of a tick writes the values to <MC_TICK_DIR>/<tick>.queue-risk
# (tmp + mv) and every later load in that tick, in any process of it (qr_score
# runs inside $( )), sources the file. A new tick reads the rows again, so a row
# edit routes on the next tick. Without MC_TICK_ID every call reads the rows.
_qr_tick_file() {
  [ -n "${MC_TICK_ID:-}" ] && [ -n "${MC_TICK_DIR:-}" ] || return 1
  printf '%s/%s.%s' "$MC_TICK_DIR" "$(printf '%s' "$MC_TICK_ID" | tr -c 'A-Za-z0-9._-' '_')" "$1"
}

qr_rules_load() {
  local f s d cache v
  # qr_enqueue_step loaded them for this step already (BH-10643).
  [ "${QR_RULES_READY:-}" = 1 ] && return 0
  # A cache an older lib wrote in this tick lacks the BH-10643 rows: read them.
  if cache=$(_qr_tick_file queue-risk-rules) && [ -r "$cache" ] && . "$cache" 2>/dev/null \
     && [ -n "${QR_SHARE_READ_LIMIT:-}" ] && [ -n "${QR_SOURCE_READ_LIMIT:-}" ] \
     && [ -n "${QR_SOLO_SHARE_MAX:-}" ]; then return 0; fi
  QR_RULES_UNREADABLE=""
  f=$(mktemp "${TMPDIR:-/tmp}/queue-risk.XXXXXX") || { QR_RULES_UNREADABLE=1; f=""; }
  # _rd <var> <key> <fallback> <kind>
  _rd() {
    if [ -n "$f" ]; then _qr_setting "$2" "$3" "$4" > "$f"; printf -v "$1" '%s' "$(cat "$f")"
    else printf -v "$1" '%s' "$3"; fi
  }
  for s in $QR_SIGNALS; do
    d="QR_W_DEFAULT_$s"; _rd "QR_W_$s" "queue_risk.weight.$s" "${!d}" int
  done
  for s in $QR_PATH_SIGNALS; do
    d="QR_GLOBS_DEFAULT_$s"; _rd "QR_GLOBS_$s" "queue_risk.globs.$s" "${!d}" globs
  done
  _rd QR_THRESHOLD queue_risk.threshold "$QR_THRESHOLD_DEFAULT" int
  _rd QR_SIZE_LINES queue_risk.size_lines "$QR_SIZE_LINES_DEFAULT" int
  _rd QR_SIZE_LINES_BIG queue_risk.size_lines_big "$QR_SIZE_LINES_BIG_DEFAULT" int
  _rd QR_SIZE_FILES queue_risk.size_files "$QR_SIZE_FILES_DEFAULT" int
  _rd QR_GLOBS_fragment queue_risk.globs.fragment "$QR_GLOBS_DEFAULT_fragment" globs
  _rd QR_GLOBS_solo_paths queue_risk.globs.solo_paths "$QR_GLOBS_DEFAULT_solo_paths" globs
  _rd QR_SHARED_LIB_MIN_LANES queue_risk.shared_lib_min_lanes "$QR_SHARED_LIB_MIN_LANES_DEFAULT" int
  _rd QR_SOLO_SHARE_MAX queue_risk.solo_share_max "$QR_SOLO_SHARE_MAX_DEFAULT" int
  _rd QR_SOLO_SHARE_HOURS queue_risk.solo_share_hours "$QR_SOLO_SHARE_HOURS_DEFAULT" int
  _rd QR_SHARE_READ_LIMIT queue_risk.share_read_limit "$QR_SHARE_READ_LIMIT_DEFAULT" int
  # The route answers 400 outside 1..200: a bad row is the fallback.
  if [ "$QR_SHARE_READ_LIMIT" -lt 1 ] || [ "$QR_SHARE_READ_LIMIT" -gt 200 ]; then
    QR_RULES_UNREADABLE=1; QR_SHARE_READ_LIMIT="$QR_SHARE_READ_LIMIT_DEFAULT"
  fi
  _rd QR_SOURCE_READ_LIMIT queue_risk.source_read_limit "$QR_SOURCE_READ_LIMIT_DEFAULT" int
  if [ "$QR_SOURCE_READ_LIMIT" -lt 1 ] || [ "$QR_SOURCE_READ_LIMIT" -gt 200 ]; then
    QR_RULES_UNREADABLE=1; QR_SOURCE_READ_LIMIT="$QR_SOURCE_READ_LIMIT_DEFAULT"
  fi
  unset -f _rd
  [ -n "$f" ] && rm -f "$f"
  if [ -n "$cache" ] && mkdir -p "${cache%/*}" 2>/dev/null; then
    { for v in QR_RULES_UNREADABLE QR_THRESHOLD QR_SIZE_LINES QR_SIZE_LINES_BIG QR_SIZE_FILES \
               QR_GLOBS_fragment QR_GLOBS_solo_paths QR_SHARED_LIB_MIN_LANES QR_SOLO_SHARE_MAX QR_SOLO_SHARE_HOURS \
               QR_SHARE_READ_LIMIT QR_SOURCE_READ_LIMIT; do
        printf '%s=%q\n' "$v" "${!v}"
      done
      for s in $QR_SIGNALS; do v="QR_W_$s"; printf '%s=%q\n' "$v" "${!v}"; done
      for s in $QR_PATH_SIGNALS; do v="QR_GLOBS_$s"; printf '%s=%q\n' "$v" "${!v}"; done
    } > "$cache.tmp.$$" 2>/dev/null && mv -f "$cache.tmp.$$" "$cache" 2>/dev/null || rm -f "$cache.tmp.$$" 2>/dev/null
  fi
  return 0
}

# qr_mode — queue_risk.mode. No settings reader, no row or an outage is shadow
# (log and record, write no label); an unknown value is off, with one log line.
# Read once per tick too (the tick file is <tick>.queue-risk-mode).
qr_mode() {
  local v rc=0 cache m
  if cache=$(_qr_tick_file queue-risk-mode) && [ -r "$cache" ]; then
    m=$(cat "$cache" 2>/dev/null)
    case "$m" in off|shadow|enforce) printf '%s' "$m"; return 0 ;; esac
  fi
  command -v setting_get >/dev/null 2>&1 || { printf shadow; return 0; }
  v=$(setting_get queue_risk.mode 2>/dev/null) || rc=$?
  if [ "$rc" = 0 ]; then
    v=$(printf '%s' "$v" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    case "$v" in
      off|shadow|enforce) m="$v" ;;
      *) _qr_log "queue_risk.mode '$(printf '%s' "$v" | tr -d '\n' | head -c 40)' is not off|shadow|enforce — risk routing is off"; m=off ;;
    esac
  else
    m=shadow
  fi
  if [ -n "$cache" ] && mkdir -p "${cache%/*}" 2>/dev/null; then
    printf '%s\n' "$m" > "$cache.tmp.$$" 2>/dev/null && mv -f "$cache.tmp.$$" "$cache" 2>/dev/null || rm -f "$cache.tmp.$$" 2>/dev/null
  fi
  printf '%s' "$m"
}

# qr_score <files-file> <lines> <nfiles> <slug> <num> — always rc 0. Reads the
# rows itself (qr_rules_load). <lines>/<nfiles> that are not integers count 0.
qr_score() {
  local files="${1:-}" lines="${2:-}" nf="${3:-}" slug="${4:-}" num="${5:-}"
  local score=0 reasons="" s w g hit root route n cap
  qr_rules_load
  if [ -z "$files" ] || [ ! -r "$files" ] || ! grep -q . "$files" 2>/dev/null; then
    printf -- '-\t%s\tbatch\tfiles-unavailable\n' "$QR_THRESHOLD"; return 0
  fi
  case "$lines" in ''|*[!0-9]*) lines=0 ;; esac
  case "$nf" in ''|*[!0-9]*) nf=0 ;; esac
  _add() { score=$((score + $2)); reasons="${reasons:+$reasons,}$1:+$2($3)"; }
  for s in $QR_PATH_SIGNALS; do
    w="QR_W_$s"; g="QR_GLOBS_$s"
    [ "${!w}" -gt 0 ] || continue
    case "$s" in
      registry|shared_lib) hit=$(_qr_first_kept "$files" "${!g}" "$s") && _add "$s" "${!w}" "$hit" ;;
      *) hit=$(_qr_first "$files" "${!g}") && _add "$s" "${!w}" "$hit" ;;
    esac
  done
  root=$(_qr_root)
  if [ "$QR_W_new_tests" -gt 0 ] && [ -n "$root" ]; then
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      _qr_first <(printf '%s\n' "$s") "$QR_NEW_TEST_GLOBS" >/dev/null || continue
      [ -e "$root/$s" ] && continue
      _add new_tests "$QR_W_new_tests" "$s"; break
    done < "$files"
  fi
  if [ "$QR_W_size" -gt 0 ] && [ "$lines" -ge "$QR_SIZE_LINES" ]; then
    w=$QR_W_size; [ "$lines" -ge "$QR_SIZE_LINES_BIG" ] && w=$((w * 2))
    _add size "$w" "$lines lines"
  fi
  [ "$QR_W_size_files" -gt 0 ] && [ "$nf" -ge "$QR_SIZE_FILES" ] && _add size_files "$QR_W_size_files" "$nf files"
  # The conductor's attempt ledger (bin/lib/mc/locks.sh), keyed `<slug>#<n>`.
  if command -v mc_attempt_count >/dev/null 2>&1 && [ -n "$slug" ] && [ -n "$num" ]; then
    n=$(mc_attempt_count bejculprit "$slug#$num" 2>/dev/null); case "$n" in ''|*[!0-9]*) n=0 ;; esac
    cap=$n; [ "$cap" -gt "$QR_EJECT_CAP" ] && cap=$QR_EJECT_CAP
    [ "$cap" -gt 0 ] && [ "$QR_W_ejected_before" -gt 0 ] \
      && _add ejected_before "$((QR_W_ejected_before * cap))" "$n culprit verdict$([ "$n" = 1 ] || echo s)"
    n=$(mc_attempt_count pqred "$slug#$num" 2>/dev/null); case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$n" -gt 0 ] && [ "$QR_W_prequeue_red" -gt 0 ] && _add prequeue_red "$QR_W_prequeue_red" "parked prequeue-red before"
  else
    reasons="${reasons:+$reasons,}history-unread"
  fi
  unset -f _add
  [ -n "$QR_RULES_UNREADABLE" ] && reasons="${reasons:+$reasons,}rows-unreadable"
  route=batch; [ "$score" -ge "$QR_THRESHOLD" ] && route=solo
  # The operator rule's exception paths route solo whatever the score (BH-10643).
  if hit=$(_qr_first "$files" "$QR_GLOBS_solo_paths"); then
    reasons="${reasons:+$reasons,}solo_paths:+0($hit)"; route=solo
  fi
  printf '%s\t%s\t%s\t%s\n' "$score" "$QR_THRESHOLD" "$route" "$reasons"
}

# _qr_record <slug> <num> <head> <score> <threshold> <route> <mode> <reasons>
# — POST /api/queue-risk (an upsert per repo+pr+head). A failure is one log line.
_qr_record() {
  local body sc="$4"
  command -v _jobs_req >/dev/null 2>&1 || { _qr_log "QRISK $1#$2: no jobs client, score not recorded"; return 0; }
  case "$sc" in ''|*[!0-9]*) sc=null ;; esac
  body=$(jq -nc --arg r "$1" --argjson p "$2" --arg h "$3" --arg pj "${1#*/}" --argjson s "$sc" \
    --argjson t "$5" --arg ro "$6" --arg m "$7" --arg why "${8:0:1000}" \
    '{repo:$r, pr:$p, head_sha:$h, project:$pj, score:$s, threshold:$t, route:$ro, mode:$m, reasons:$why}' 2>/dev/null) \
    || { _qr_log "QRISK $1#$2: record body could not be built"; return 0; }
  _jobs_req POST /api/queue-risk "$body" >/dev/null 2>&1 \
    || _qr_log "QRISK $1#$2@${3:0:12}: the score could not be recorded (POST /api/queue-risk failed${JOBS_HTTP:+, HTTP $JOBS_HTTP})"
  return 0
}

# THE REPEAT-CULPRIT QUARANTINE (BH-11284, knob MC_CULPRIT_SOLO_AFTER, default
# 2, 0 = off). One culprit PR took its whole batch down twice on 2026-11-30/12-01
# while queue_risk.mode stayed shadow, so the ejected_before score wrote no
# label. A PR named culprit in N distinct batches gets the solo label at its
# next enqueue, in shadow and enforce, until it passes one solo run (it merges);
# a new head clears it. A victim (bystander) has no bejculprit line: it never counts.
#
# _qr_cq_after — the knob: row lane.merge-conductor[.<project>].mc_culprit_solo_after
# through lane_knob, else the env var, else the fallback 2
# (catalog/lanes.d/merge-conductor.knobs.d/MC_CULPRIT_SOLO_AFTER.json).
_qr_cq_after() {
  local v=""
  command -v lane_knob >/dev/null 2>&1 && v=$(lane_knob merge-conductor MC_CULPRIT_SOLO_AFTER "${P:-}" 2>/dev/null)
  [ -n "$v" ] || v="${MC_CULPRIT_SOLO_AFTER:-}"
  case "$v" in ''|*[!0-9]*) v=2 ;; esac
  printf '%s' "$v"
}

# qr_culprit_route <slug> <num> <head> — sets QR_CQ to solo, end or none, and
# QR_CQ_N to the culprit-batch count. Run in THIS shell, never in $( ).
#   count  the distinct drafts in which a head of this PR was named culprit: a
#          head with a `bejculprit <slug>#<n> <head>` line adds the draft of its
#          `bejv` line, and every `failed` draft of that head in the failed-batch
#          record (a queue-ejected-twice head's second batch); a culprit head
#          with neither counts once.
#   mark   `cqsolo <slug>#<n> <head> <count>`: a quarantine, with the count it
#          used. Never read in file order (the pr-state rows group by kind).
#   solo   a mark names this head, or count - the largest marked count >= N:
#          then the mark is written for this head.
#   end    a mark names another head (a new head clears it).
#   none   no mark and the count is under N, or the knob is 0, or no ledger.
qr_culprit_route() {
  local slug="$1" num="$2" head="$3" key="$1#$2" n t f base=0 here=0 other=0 cnt=0
  QR_CQ=none; QR_CQ_N=0
  n=$(_qr_cq_after); [ "$n" -gt 0 ] 2>/dev/null || return 0
  command -v mc_attempt_lines >/dev/null 2>&1 || return 0
  t=$(mktemp "${TMPDIR:-/tmp}/qr-cq.XXXXXX") || return 0
  mc_attempt_lines "bejculprit|bejv|cqsolo" "$key" "$t"
  f=$(printf '%s/failed-batch/%s_%s' "${MC_STATE_DIR:-/nonexistent}" "${slug//\//_}" "$num")
  [ -r "$f" ] || f=/dev/null
  # One awk over both: the ledger lines (space-split) then the record (tab-split).
  read -r cnt base here other <<<"$(awk -v key="$key" -v h="$head" '
    FILENAME == ARGV[1] {
      if ($1 == "bejculprit" && $2 == key) cul[$3] = 1
      else if ($1 == "bejv" && $2 == key && $4 != "bystander") dr[$3] = $7
      else if ($1 == "cqsolo" && $2 == key) { if ($3 == h) here = 1; else other = 1; if ($4 + 0 > base) base = $4 + 0 }
      next
    }
    { split($0, a, "\t"); if (a[4] == "failed" && a[6] != "" && a[6] != "-") fd[a[2]] = fd[a[2]] " " a[6] }
    END {
      for (c in cul) {
        k = 0
        if ((c in dr) && dr[c] != "" && dr[c] != "-") { d[dr[c]] = 1; k = 1 }
        if (c in fd) { m = split(fd[c], x, " "); for (i = 1; i <= m; i++) { d[x[i]] = 1; k = 1 } }
        if (!k) d["head:" c] = 1
      }
      for (x2 in d) cnt++
      print cnt + 0, base + 0, here + 0, other + 0
    }' "$t" "$f" 2>/dev/null)"
  rm -f "$t"
  case "$cnt" in ''|*[!0-9]*) cnt=0 ;; esac
  QR_CQ_N="$cnt"
  if [ "$here" = 1 ]; then QR_CQ=solo; return 0; fi
  if [ $((cnt - ${base:-0})) -ge "$n" ]; then
    QR_CQ=solo
    command -v mc_attempt_put >/dev/null 2>&1 && mc_attempt_put "cqsolo $key $head $cnt"
    return 0
  fi
  [ "$other" = 1 ] && QR_CQ=end
  return 0
}

# THE LABEL SOURCE RIDES IN `reasons` (BH-10643). qr_enqueue_step appends two
# weight-0 tokens to the reasons it records, after the label action:
#   queue:+0(solo|batch)                 the label state AFTER this step
#   solo-source:+0(<source>[ by <actor>]) scorer | batch-victim | manual |
#                                        unknown | none (no label)
# They keep the `signal:+N(text)` shape Mission Control's badge parses
# (console-ui/src/lib/queue-risk.js reasonLines). A row from before BH-10643
# carries no queue token. QR_TOKEN_JQ defines two jq functions over a reasons
# string: qtok (the queue word or null) and stok (the source word or ""). Each
# takes the LAST match: the tokens are appended after the score text, and a
# path in that text could hold a look-alike token.
QR_TOKEN_JQ='def qtok: [capture("(^|,)queue:\\+0\\((?<q>solo|batch)\\)"; "g")] | last | .q? // null;
  def stok: [capture("(^|,)solo-source:\\+0\\((?<s>[a-z-]+)"; "g")] | last | .s? // "";'

# _qr_label_source <slug> <num> <head> <mode> <route> — who put the solo label
# on a PR that carries it (BH-10643). Sets QR_SRC (scorer | batch-victim |
# manual | unknown), QR_SRC_END (non-empty = a batch-victim label that ends now:
# `new head` or `solo try spent`) and QR_SRC_ACTOR (manual only). Run in THIS
# shell, never in $( ). The first match wins:
#   1. QR_KEEP_SOLO=1 (the solo requeue itself: mc_bv_solo, BH-9253, and
#      dequeue-watch's _dqw_requeue_solo, BH-9557), or PQ_SOLO_HEAD equal to
#      this head (BH-10645's solo try) -> batch-victim, kept.
#   2. the newest tagged earlier row says batch-victim, or a `batchvictim
#      <slug>#<n> <head>` ledger line names that row's head or this head, and
#      that row does not say the label was already off (queue batch: then
#      someone put it back by hand) -> ends now. With no tagged row, any ledger
#      line counts; with a failed read, only a line for this head counts. Any
#      enqueue after the requeue means the head moved or its one solo try ran.
#   3. the newest earlier row says scorer, or enforce routes this head solo.
#   4. the earlier-row read answered -> manual; the actor is the login of the
#      newest `labeled` event for the label on one events page (GitHub's page
#      maximum, 100), else `unknown`.
#   5. the read failed -> unknown (the routing before BH-10643).
# _qr_bv_mark <slug> <num> <head> — rc 0 when the ledger holds the line
# `batchvictim <slug>#<num> <head>`. An empty head is rc 1.
_qr_bv_mark() {
  [ -n "$3" ] && command -v mc_attempt_has >/dev/null 2>&1 && mc_attempt_has "batchvictim $1#$2 $3" 2>/dev/null
}

_qr_label_source() {
  local slug="$1" num="$2" head="$3" mode="$4" route="$5" rows="" enc nq="" ns="" nh="" n=0 ev="" a
  QR_SRC=unknown; QR_SRC_END=""; QR_SRC_ACTOR=""
  # BH-11284: a repeat culprit's quarantine on this head owns the label.
  [ "${QR_CQ:-none}" = solo ] && { QR_SRC=culprit; return 0; }
  if [ "${QR_KEEP_SOLO:-0}" = 1 ] || { [ -n "${PQ_SOLO_HEAD:-}" ] && [ "$PQ_SOLO_HEAD" = "$head" ]; }; then
    QR_SRC=batch-victim; return 0
  fi
  # BH-11284: a quarantine on an older head ends at this new head (qr_culprit_route).
  [ "${QR_CQ:-none}" = end ] && { QR_SRC=culprit; QR_SRC_END="new head"; return 0; }
  if command -v _jobs_req >/dev/null 2>&1; then
    enc=$(jq -rn --arg r "$slug" '$r | @uri')
    # idx_queue_risk_scores_repo_pr serves this read.
    rows=$(_jobs_req GET "/api/queue-risk?repo=$enc&pr=$num&limit=${QR_SOURCE_READ_LIMIT:-$QR_SOURCE_READ_LIMIT_DEFAULT}" 2>/dev/null) || rows=""
    jq -e '.rows | type == "array"' >/dev/null 2>&1 <<<"$rows" || rows=""
  fi
  if [ -n "$rows" ]; then
    # The newest row that says where the PR queued (a row before BH-10643 does not).
    IFS=$'\t' read -r nq ns nh <<<"$(jq -r "$QR_TOKEN_JQ"'
      [.rows[] | (.reasons // "") as $r | ($r | qtok) as $q | select($q != null)
       | [$q, ($r | stok), (.head_sha // "")]][0] // empty | @tsv' <<<"$rows" 2>/dev/null)"
  fi
  command -v mc_attempt_count >/dev/null 2>&1 && n=$(mc_attempt_count batchvictim "$slug#$num" 2>/dev/null)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  # The ledger never expires, so a mark alone is evidence only where no tagged
  # row can be newer than it (review of 526fb9fe):
  #   read answered, a tagged row  -> that row says batch-victim, or a mark
  #                                   names its head or this head
  #   read answered, no tagged row -> any mark (history from before BH-10643)
  #   read failed                  -> a mark on THIS head only; an older-head
  #                                   mark cannot be ordered against a manual
  #                                   label, so it is unknown (no DELETE)
  local bv=0
  if [ -n "$rows" ] && [ -n "$nq" ]; then
    if [ "$nq" != batch ] && { [ "$ns" = batch-victim ] || _qr_bv_mark "$slug" "$num" "$nh" || _qr_bv_mark "$slug" "$num" "$head"; }; then bv=1; fi
  elif [ -n "$rows" ]; then
    [ "$n" -gt 0 ] && bv=1
  else
    _qr_bv_mark "$slug" "$num" "$head" && bv=1
  fi
  if [ "$bv" = 1 ]; then
    QR_SRC=batch-victim; QR_SRC_END="new head"
    if [ "$nh" = "$head" ] || _qr_bv_mark "$slug" "$num" "$head"; then
      QR_SRC_END="solo try spent"
    fi
    return 0
  fi
  if [ "$ns" = scorer ] || { [ "$mode" = enforce ] && [ "$route" = solo ]; }; then QR_SRC=scorer; return 0; fi
  [ -n "$rows" ] || return 0
  QR_SRC=manual; QR_SRC_ACTOR=unknown
  if command -v gh_rest_var >/dev/null 2>&1 && gh_rest_var ev GET "repos/$slug/issues/$num/events?per_page=100" 2>/dev/null && [ -n "$ev" ]; then
    a=$(jq -r --arg l "${QR_SOLO_LABEL:-queue-solo}" \
      '[.[]? | select(.event == "labeled" and (.label.name // "") == $l) | (.actor.login // "")] | last // ""' <<<"$ev" 2>/dev/null)
    # A GitHub login shape only: the actor goes into a reasons token.
    [[ "$a" =~ ^[A-Za-z0-9-]{1,40}(\[bot\])?$ ]] && QR_SRC_ACTOR="$a"
  fi
  return 0
}

# _qr_warn <key> <code> <text> — one conductor alert; with MERGES not 1 (the
# conductor's observe mode) one `WOULD alert` log line instead.
_qr_warn() {
  if [ "${MERGES:-0}" != 1 ] || ! command -v mc_alert >/dev/null 2>&1; then
    _qr_log "WOULD alert $2 $1: $3 (observe mode: nothing sent)"; return 0
  fi
  mc_alert "$1" "$2" "$3"
}

# qr_share_daily — once per UTC day (QR_NOW, epoch seconds, is the clock seam):
# one QRISK_SHARE line over the last queue_risk.solo_share_hours, split by label
# source, and one QRISK_SOLO_SHARE warn alert when the solo share is strictly
# above queue_risk.solo_share_max percent. The alert stops nothing.
# The read is the existing GET /api/queue-risk (all repos, newest updated_at
# first, queue_risk.share_read_limit rows, at most the route's 200). A row
# counts when it is inside the window and carries a queue token; a row with no
# token (written before BH-10643) is `untagged`. truncated=1 when the route
# says truncated and the oldest row read is still inside the window: the line
# then counts only the rows read.
# The day mark (`qrshare <date>`, attempt ledger) is put BEFORE the line and
# the alert, so a crash costs one alert, never a storm. A failed read puts no
# day mark (the next enqueue asks again) and logs one line a day
# (`qrshare-fail <date>`). rc 0 always.
qr_share_daily() {
  local now day out vals solo batch sc bv ma un ws ut tr total
  command -v _jobs_req >/dev/null 2>&1 && command -v mc_attempt_has >/dev/null 2>&1 \
    && command -v mc_attempt_put >/dev/null 2>&1 || return 0
  now="${QR_NOW:-}"; case "$now" in ''|*[!0-9]*) now=$(date -u +%s) ;; esac
  day=$(date -u -d "@$now" +%F 2>/dev/null) || return 0
  mc_attempt_has "qrshare $day" 2>/dev/null && return 0
  qr_rules_load
  out=$(_jobs_req GET "/api/queue-risk?limit=$QR_SHARE_READ_LIMIT" 2>/dev/null) || out=""
  vals=$(jq -r --argjson since "$((now - QR_SOLO_SHARE_HOURS * 3600))" "$QR_TOKEN_JQ"'
    def ts: (.updated_at // "") | (try fromdateiso8601 catch 0);
    def n(f): map(select(f)) | length;
    if (.rows | type) != "array" then empty else
      [.rows[] | select(ts >= $since) | (.reasons // "") as $r | {q: ($r | qtok), s: ($r | stok), route}] as $w
      | ($w | map(select(.q != null))) as $g
      | ($g | map(select(.q == "solo"))) as $so
      | [($so | length), ($g | n(.q == "batch")), ($so | n(.s == "scorer")), ($so | n(.s == "batch-victim")),
         ($so | n(.s == "manual")), ($so | n(.s != "scorer" and .s != "batch-victim" and .s != "manual")),
         ($g | n(.route == "solo")), ($w | n(.q == null)),
         (if .truncated == true and (.rows | length) > 0 and (.rows[-1] | ts) >= $since then 1 else 0 end)]
      | map(tostring) | join(" ")
    end' <<<"$out" 2>/dev/null)
  if [ -z "$vals" ]; then
    mc_attempt_has "qrshare-fail $day" 2>/dev/null && return 0
    mc_attempt_put "qrshare-fail $day"
    _qr_log "queue-risk share could not be read (GET /api/queue-risk failed${JOBS_HTTP:+, HTTP $JOBS_HTTP}); the next enqueue asks again"
    return 0
  fi
  read -r solo batch sc bv ma un ws ut tr <<<"$vals"
  mc_attempt_put "qrshare $day"
  _qr_log "QRISK_SHARE solo=$solo batch=$batch scorer=$sc batch_victim=$bv manual=$ma unknown=$un would_solo=$ws untagged=$ut window=${QR_SOLO_SHARE_HOURS}h truncated=$tr"
  total=$((solo + batch))
  if [ "$total" -gt 0 ] && [ $((solo * 100)) -gt $((QR_SOLO_SHARE_MAX * total)) ]; then
    _qr_warn queue-risk QRISK_SOLO_SHARE "$((solo * 100 / total))% of $total enqueues in ${QR_SOLO_SHARE_HOURS}h went to the solo queue (max ${QR_SOLO_SHARE_MAX}%): scorer=$sc batch_victim=$bv manual=$ma unknown=$un. The alert stops nothing; the rows are queue_risk.solo_share_max and queue_risk.globs.*"
  fi
  return 0
}

# qr_enqueue_step <slug> <num> <head> — mc_enqueue_mergify's block, BEFORE the
# merge-queue label. rc 0 always: it never holds a PR. Runs only for a repo
# whose config/mergify/repos/<repo>.conf names this slug AND carries a
# solo_label= line (the label the rendered solo queue keys on), so an
# opted-out repo costs no read at all.
#   batch-victim end  a solo label the batch-victim path put on ends at the
#                     next enqueue (shadow and enforce, BH-10643)
#   enforce + solo    POST the solo label (before merge-queue, so the PR is
#                     never briefly in default without it)
#   batch, enforce    DELETE a solo label the scorer put on an older head, or
#                     one of unknown source; never a manual one
#   shadow            log + record, with `would route <r>`
#   manual label      one QRISK_MANUAL_SOLO warn alert per PR when the PR
#                     touches no queue_risk.globs.solo_paths path; removes nothing
# Then the record (its reasons end with the queue:+0(...) and solo-source:+0(...)
# tokens, see QR_TOKEN_JQ) and the daily QRISK_SHARE line.
qr_enqueue_step() {
  local slug="$1" num="$2" head="$3" root conf label mode pj="" files lines nf labels title ref out
  local score thr route reasons note="" enc err has=0 src="" actor="" queue rec QR_RULES_READY=""
  root=$(_qr_root); [ -n "$root" ] || return 0
  conf="$root/config/mergify/repos/${slug#*/}.conf"
  [ -r "$conf" ] && grep -qx "slug=$slug" "$conf" 2>/dev/null || return 0
  label=$(sed -n 's/^solo_label=\([a-z0-9][a-z0-9-]*\)[[:space:]]*$/\1/p' "$conf" | tail -1)
  [ -n "$label" ] || return 0
  QR_SOLO_LABEL="$label"
  mode=$(qr_mode)
  [ "$mode" = off ] && return 0
  # BH-11284: the repeat-culprit quarantine, before the label source is read.
  qr_culprit_route "$slug" "$num" "$head"
  # The rows once for this step: qr_score's $( ) and the steps below share them.
  qr_rules_load; QR_RULES_READY=1
  files=$(mktemp "${TMPDIR:-/tmp}/qr-files.XXXXXX") || files=""
  lines=""; nf=""; labels=""; title=""; ref=""
  if command -v gh_rest_var >/dev/null 2>&1 && gh_rest_var pj GET "repos/$slug/pulls/$num" 2>/dev/null && [ -n "$pj" ] \
     && jq -e 'type == "object"' >/dev/null 2>&1 <<<"$pj"; then
    lines=$(jq -r '((.additions // 0) + (.deletions // 0))' <<<"$pj" 2>/dev/null)
    nf=$(jq -r '.changed_files // 0' <<<"$pj" 2>/dev/null)
    labels=$(jq -r '[.labels[]?.name] | join(",")' <<<"$pj" 2>/dev/null)
    title=$(jq -r '.title // ""' <<<"$pj" 2>/dev/null)
    ref=$(jq -r '.head.ref // ""' <<<"$pj" 2>/dev/null)
    [ -n "$files" ] && command -v mc_pr_files >/dev/null 2>&1 && mc_pr_files "$slug" "$num" "" "$head" > "$files" 2>/dev/null
  else
    pj=""
  fi
  command -v train_is_train >/dev/null 2>&1 \
    || { [ -r "${BASH_SOURCE[0]%/*}/train-shape.sh" ] && . "${BASH_SOURCE[0]%/*}/train-shape.sh"; }
  if [ -n "$pj" ] && [[ ",$labels," == *,fix-main-red,* ]]; then
    out=$(printf -- '-\t%s\tbatch\tfix-main-red' "$QR_THRESHOLD")
  elif [ -n "$pj" ] && command -v train_is_train >/dev/null 2>&1 && train_is_train "$title" "$ref"; then
    out=$(printf -- '-\t%s\tbatch\ttrain' "$QR_THRESHOLD")
  elif [ -n "$pj" ]; then
    out=$(qr_score "$files" "$lines" "$nf" "$slug" "$num")
  else
    out=$(qr_score "" 0 0 "$slug" "$num")
  fi
  IFS=$'\t' read -r score thr route reasons <<<"$out"
  [ "$mode" = shadow ] && note=" (would route $route)"
  _qr_log "QRISK $slug#$num@${head:0:12} score=$score threshold=$thr route=$route mode=$mode$note reasons=${reasons:--}"
  # An unreadable PR ($pj empty) has no label list to act on.
  [ -n "$pj" ] && [[ ",$labels," == *",$label,"* ]] && has=1
  QR_SRC_END=""
  if [ "$has" = 1 ]; then
    _qr_label_source "$slug" "$num" "$head" "$mode" "$route"
    src="$QR_SRC"; actor="$QR_SRC_ACTOR"
  fi
  enc=$(jq -rn --arg l "$label" '$l | @uri')
  # The batch-victim label ends here in shadow too: it is not the scorer's
  # routing (shadow's no-label rule), and nothing else ever takes it off.
  if [ "$has" = 1 ] && [ -n "$QR_SRC_END" ]; then
    if err=$(gh api -X DELETE "repos/$slug/issues/$num/labels/$enc" 2>&1 >/dev/null); then
      has=0
      if [ "$src" = culprit ]; then
        _qr_log "QRISK_CQ_END $slug#$num@${head:0:12} ($QR_SRC_END) — the repeat-culprit $label label is removed; this head queues by its score"
      else
        _qr_log "QRISK_BV_END $slug#$num@${head:0:12} ($QR_SRC_END) — the batch-victim $label label is removed; this head queues by its score"
      fi
    else
      _qr_log "QRISK $slug#$num: batch-victim label $label could not be removed ($(head -1 <<<"$err")) — it stays solo"
    fi
  fi
  # BH-11284: a repeat culprit queues solo in shadow and enforce alike.
  if [ "${QR_CQ:-none}" = solo ] && [ -n "$pj" ]; then
    if [ "$has" = 1 ]; then
      src=culprit; actor=""
    elif err=$(gh api -X POST "repos/$slug/issues/$num/labels" -f "labels[]=$label" 2>&1 >/dev/null); then
      has=1; src=culprit; actor=""
      _qr_log "QRISK_CULPRIT_SOLO $slug#$num@${head:0:12} — named culprit in $QR_CQ_N batches (MC_CULPRIT_SOLO_AFTER=$(_qr_cq_after)): $label until it passes one solo run; a new head clears it"
    else
      _qr_log "QRISK $slug#$num: repeat-culprit label $label could not be added ($(head -1 <<<"$err")) — it queues in default"
    fi
  fi
  [ "$mode" = enforce ] && _qr_enforce_label
  if [ "$has" = 1 ] && [ "$src" = manual ] && [ -n "$files" ] && [ -s "$files" ] \
     && ! _qr_first "$files" "$QR_GLOBS_solo_paths" >/dev/null; then
    if [ "${MERGES:-0}" != 1 ]; then
      _qr_warn "$slug#$num" QRISK_MANUAL_SOLO "a manual $label (added by ${actor:-unknown})"
    elif command -v mc_attempt_has >/dev/null 2>&1 && ! mc_attempt_has "qrmanual $slug#$num" 2>/dev/null; then
      mc_attempt_put "qrmanual $slug#$num"
      _qr_warn "$slug#$num" QRISK_MANUAL_SOLO "$slug#$num has a manual $label label (added by ${actor:-unknown}). It touches no path in queue_risk.globs.solo_paths, so it waits in the solo queue. Operator rule: queue with merge-queue only. Nothing was removed."
    fi
  fi
  [ -n "$files" ] && rm -f "$files"
  # The two label tokens go on a copy: $reasons itself stays as qr_score wrote
  # it. The score text is cut first so the tokens fit the route's 1000 chars.
  queue=batch; [ "$has" = 1 ] && queue=solo
  rec="${reasons:0:880}"
  rec="${rec:+$rec,}queue:+0($queue),solo-source:+0(${src:-none}${actor:+ by $actor})"
  _qr_record "$slug" "$num" "$head" "$score" "$thr" "$route" "$mode" "$rec"
  qr_share_daily
  return 0
}

# _qr_enforce_label — qr_enqueue_step's enforce half, in its scope (slug num
# head label enc labels pj route reasons has src actor). A skipped PR
# (fix-main-red, train) gets no label write. A PR whose object read but whose
# file list did not routes batch, and a queue-solo it still carries from an
# older head is removed (lead review of a74f4446): unknown risk is today's
# routing, never solo. A manual label is never removed (BH-10643).
_qr_enforce_label() {
  case "$reasons" in fix-main-red|train) return 0 ;; esac
  case "$reasons" in files-unavailable) [ -n "$pj" ] || return 0 ;; esac
  if [ "$route" = solo ]; then
    [ "$has" = 1 ] && return 0
    if err=$(gh api -X POST "repos/$slug/issues/$num/labels" -f "labels[]=$label" 2>&1 >/dev/null); then
      has=1; src=scorer; actor=""
    else
      _qr_log "QRISK $slug#$num: label $label could not be added ($(head -1 <<<"$err")) — it queues in default"
    fi
  elif [ "$has" = 1 ] && [ "$src" = culprit ]; then
    # BH-11284: the repeat-culprit quarantine put it on for this head.
    _qr_log "QRISK $slug#$num: keeps label $label (a repeat culprit, BH-11284)"
  elif [ "$has" = 1 ] && [ "$src" = batch-victim ]; then
    # BH-9253: a batch victim's solo requeue (mc_bv_solo, _dqw_requeue_solo,
    # QR_KEEP_SOLO=1, or PQ_SOLO_HEAD = this head) put this label on just now;
    # a batch route must not take it off again. (An ended batch-victim label
    # reaches here only when its DELETE failed: no second DELETE.)
    _qr_log "QRISK $slug#$num: keeps label $label (a batch-victim solo requeue, BH-9253)"
  elif [ "$has" = 1 ] && [ "$src" = manual ]; then
    _qr_log "QRISK $slug#$num: keeps label $label (put on by hand by ${actor:-unknown}; a manual label is never removed, BH-10643)"
  elif [ "$has" = 1 ]; then
    if err=$(gh api -X DELETE "repos/$slug/issues/$num/labels/$enc" 2>&1 >/dev/null); then
      has=0
    else
      _qr_log "QRISK $slug#$num: stale label $label could not be removed ($(head -1 <<<"$err"))"
    fi
  fi
  return 0
}
