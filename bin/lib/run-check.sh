# shellcheck shell=bash
# bin/lib/run-check.sh — the functions of the run-check box lane
# (bin/run-check.sh, BH-8961). Defines functions only; nothing runs on source.
# The root is ${HARNESS:-${H:-}}; with neither set a function that needs it
# returns 1. Needs _jobs_req (bin/jobs-client.sh) for the rc_* calls to the
# checks routes. Contract: docs/notes/2026-11-02-BH-8961-run-check.md.
#
#   rc_projects <box>                   the projects fleet.conf gives <box>
#   rc_preflight <image>                rc 0 when docker answers and has <image>;
#                                       else rc 1 and RC_WHY says which
#   rc_alert_once <text>                one ALERTS line per UTC day
#   rc_claim <claimer> <box> <p>...     the claim answer JSON on stdout
#   rc_heartbeat <id> <claimer>         rc 0 renewed, 3 lost, 1 transport
#   rc_requeue <id> <claimer> <detail>  rc 0 queued again, 1 not
#   rc_result <id> <json>               rc 0 recorded, 1 not
#   rc_ticket <id> <attempts>           the jobs ticket id: CHECK-<id>, or
#                                       CHECK-<id>-r<n> for the n-th retry
#   rc_status <rc> [elapsed_s timeout_s] ok (0); timeout (124, or 137 when the
#                                       run lasted timeout_s); else failed
#   rc_checkout <repo> <ref> <id> <dest>  fetch <ref> into <repo> and clone that
#                                       commit into <dest>; rc 0 and RC_SHA is
#                                       the commit, else rc 1 and RC_WHY is
#                                       git's first line (call it directly,
#                                       never in $(...), or both are lost). The
#                                       clone has its own objects: no hard link
#                                       to <repo> (BH-11957)
#   rc_hand_over <dest>                 give the work tree of <dest>, not its
#                                       .git, to the container's user RC_UID; rc
#                                       1 and RC_WHY when it cannot
#   rc_tail <file> <lines> <bytes>      the last lines, then the last bytes
#   rc_sweep_dirs <days>                remove <root>/checks/* dirs older than <days>

_rc_root() { printf '%s' "${HARNESS:-${H:-}}"; }

rc_projects() {
  local root p
  root=$(_rc_root); [ -n "$root" ] && [ -n "${1:-}" ] || return 1
  "$root/bin/fleet-conf.sh" --projects-on-box "$1" 2>/dev/null | while IFS= read -r p; do
    [[ $p =~ ^[A-Za-z0-9._-]{1,64}$ ]] && printf '%s\n' "$p"
  done
}

RC_WHY=""; RC_SHA=""
RC_UID=65534   # nobody, in every image: an identity, not a knob
rc_preflight() {
  RC_WHY=""
  if ! docker info >/dev/null 2>&1; then RC_WHY="docker does not answer (docker info failed)"; return 1; fi
  if ! docker image inspect "${1:-}" >/dev/null 2>&1; then RC_WHY="image ${1:-?} is not on this box"; return 1; fi
  return 0
}

rc_alert_once() {
  local root mark day
  root=$(_rc_root); [ -n "$root" ] || return 1
  # Box-local (catalog/state-paths.d/8961-run-check.json): one overwritten
  # line, the UTC day of the last alert, so the marker never grows.
  mark="$root/state/run-check/alerted"; day=$(date -u +%Y%m%d)
  [ "$(cat "$mark" 2>/dev/null)" = "$day" ] && return 0
  mkdir -p "$root/state/run-check" 2>/dev/null
  printf '%s\n' "$day" > "$mark"
  HARNESS="$root" "$root/bin/alert-line.sh" "[run-check] $*"
}

rc_claim() {
  local claimer="${1:-}" box="${2:-}" pj
  shift 2 || return 1
  [ -n "$claimer" ] && [ -n "$box" ] && [ $# -gt 0 ] || return 1
  pj=$(printf '%s\n' "$@" | jq -R . | jq -sc .) || return 1
  _jobs_req POST /api/checks/claim "$(jq -nc --arg c "$claimer" --arg b "$box" --argjson p "$pj" '{claimer:$c, box:$b, projects:$p}')"
}

rc_heartbeat() {
  local out rc
  out=$(JOBS_ALERT=0 _jobs_req POST "/api/checks/$1/heartbeat" "$(jq -nc --arg c "$2" '{claimer:$c}')"); rc=$?
  [ "$rc" = 0 ] && return 0
  [ "$rc" = 9 ] && [ "$(jq -r '.error // empty' <<<"$out" 2>/dev/null)" = lost ] && return 3
  return 1
}

rc_requeue() {
  JOBS_ALERT=0 _jobs_req POST "/api/checks/$1/requeue" "$(jq -nc --arg c "$2" --arg d "${3:0:500}" '{claimer:$c, detail:$d}')" >/dev/null
}

rc_result() {
  JOBS_ALERT=0 _jobs_req POST "/api/checks/$1/result" "$2" >/dev/null
}

rc_ticket() {
  if [ "${2:-0}" = 0 ]; then printf 'CHECK-%s' "$1"; else printf 'CHECK-%s-r%s' "$1" "$2"; fi
}

# 124 is timeout(1)'s own code for a run it stopped at timeout_s. 137 is the
# code of ANY SIGKILL: timeout's --kill-after, but also the kernel OOM killer.
# So 137 is a timeout only when the run lasted at least timeout_s; an earlier
# 137 (an OOM at minute 3 of a 25-minute budget) is failed, rc 137.
rc_status() {
  case "${1:-}" in
    0) echo ok ;;
    124) echo timeout ;;
    137)
      if [ -n "${2:-}" ] && [ -n "${3:-}" ] && [ "$2" -ge "$3" ] 2>/dev/null; then echo timeout; else echo failed; fi ;;
    *) echo failed ;;
  esac
}

rc_checkout() {
  local repo="$1" ref="$2" dest="$4" pref="refs/run-check/$3" err sha
  RC_WHY=""; RC_SHA=""
  err=$(mktemp "${TMPDIR:-/tmp}/run-check-git.XXXXXX") || { RC_WHY="mktemp failed"; return 1; }
  if git -C "$repo" fetch --quiet --no-tags origin -- "+$ref:$pref" 2>"$err" \
     && sha=$(git -C "$repo" rev-parse --verify --quiet "$pref^{commit}" 2>>"$err") \
     && git clone --quiet --no-hardlinks --no-checkout "$repo" "$dest" 2>>"$err" \
     && git -C "$dest" checkout --quiet --detach "$sha" 2>>"$err"; then
    git -C "$repo" update-ref -d "$pref" 2>/dev/null
    rm -f "$err"
    RC_SHA="$sha"
    return 0
  fi
  RC_WHY=$(grep -m1 . "$err" 2>/dev/null | tr -d '\r')
  [ -n "$RC_WHY" ] || RC_WHY="git fetch or checkout of $ref in $repo failed"
  git -C "$repo" update-ref -d "$pref" 2>/dev/null
  rm -f "$err"
  return 1
}

rc_hand_over() {
  local dest="${1:-}"
  RC_WHY=""
  if [ -d "$dest/.git" ] && find "$dest" -mindepth 1 -maxdepth 1 ! -name .git -exec chown -hR "$RC_UID:$RC_UID" {} + 2>/dev/null \
     && chown "$RC_UID:$RC_UID" "$dest" 2>/dev/null; then return 0; fi
  RC_WHY="the work tree could not be given to uid $RC_UID"
  return 1
}

rc_tail() {
  [ -f "${1:-}" ] || return 0
  tail -n "$2" "$1" | tail -c "$3"
}

rc_sweep_dirs() {
  local root
  root=$(_rc_root); [ -n "$root" ] && [[ ${1:-} =~ ^[1-9][0-9]*$ ]] || return 1
  [ -d "$root/checks" ] || return 0
  find "$root/checks" -mindepth 1 -maxdepth 1 -type d -name '*-CHECK-*' -mtime "+$(( $1 - 1 ))" -exec rm -rf {} + 2>/dev/null
  return 0
}
