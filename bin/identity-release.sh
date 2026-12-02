#!/bin/bash
# bin/identity-release.sh [--dry-run] — the one-shot identity-release lane
# (BH-10980, slice C3 of BH-9211). Hourly on box `small`.
#
# WHY IT EXISTS. C0 (BH-9211, PR #10748) fixed the git identity the pool
# builds with. Four tickets the blocked-resolver ABANDONED before that fix
# (project-14 TK-16, project-13 TK-13, project-12 TK-8, cromford TK-47) stay refused:
# bin/lib/rb/gates.sh answers BUILD_REFUSED SKIP_ABANDONED until the
# `abandoned "<project> <KEY>"` ledger row reads `released`, and no code wrote
# that. This lane does the operator step, once per ticket, and then only reads.
#
# THE LIST. Every catalog/identity-release.d/bh-<N>.tsv file. One row per
# ticket, tab-separated: project KEY ticket-id size kind probe. `#` lines and
# blank lines are comments. <N> is the cromford issue the probe line goes
# to (bh-9211.tsv -> #9211).
#
# RELEASE PHASE, per row, first match wins (ledger kind `identity-release`,
# key "<project> <KEY>"):
#   - row already queued / skipped-closed / skipped-open-pr: nothing, 0 calls
#   - ledger outage: nothing this tick
#   - the ticket is closed: row skipped-closed, no release, no queue line
#   - an open PR whose head branch names the key: row skipped-open-pr
#   - else claim the row (job_ledger_claim, the compare-and-set) BEFORE the
#     spend, write `released` on the `abandoned` row when it is not already
#     `released` (an empty row too: gates.sh also refuses on an empty row when
#     the queue row reads ABANDONED), then bin/queue-line-put.sh. The row reads
#     `queued` (detail released_at=<iso>) only after the put returned 0. A put
#     failure leaves the claim, one alert; the claim is retaken after
#     IDENTITY_RELEASE_CLAIM_STALE_S. `queued` is terminal: a ticket that is
#     abandoned again later is NOT released again ("rebuild once").
# PROBE PHASE, rows with probe=1 whose release row is `queued` (key
# "<project> <KEY> probe"): the newest PR on the project's repo whose head
# branch names the key and that was created after the release. Its head's
# check-runs and commit statuses give one line:
#   <KEY> PR #<n> head <sha12>: Vercel=<state> E2E=<name>:<conclusion>
# Vercel success and E2E completed: the line goes on the PR and on #<N>, then
# the probe row reads `posted`. Vercel failure/error: the same with `FAIL: `
# in front, plus one alert. Anything else waits; past
# IDENTITY_RELEASE_PROBE_DEADLINE_H hours after the release, one alert and the
# probe row reads `overdue`. Each post first looks for the marker
# `<!-- bh-10980-probe <KEY> -->` on its destination, so a lost ledger write
# never makes a second post.
#
# Every path exits 0. --dry-run does the reads, prints one plan line per row
# and writes nothing (no claim, no ledger write, no queue line, no post).
# Off: flags/lane-off-identity-release. Log: logs/identity-release.log.
# Test seam: IDENTITY_RELEASE_NOW (epoch seconds, the clock).
set -uo pipefail
H="${HARNESS:-/root/harness}"
DRY=0
case "${1:-}" in
  --dry-run) DRY=1 ;;
  '') ;;
  *) echo "usage: bin/identity-release.sh [--dry-run]" >&2; exit 2 ;;
esac

# shellcheck disable=SC1091
. "$H/bin/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s/env\n' "$H"; }
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit identity-release
if [ -f "$HENV/global.env" ]; then
  set -a
  # shellcheck disable=SC1090,SC1091
  . "$HENV/global.env" 2>/dev/null
  set +a
fi
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply identity-release

# Fallback 72 h = lane knob IDENTITY_RELEASE_PROBE_DEADLINE_H
# (catalog/lanes.d/identity-release.json).
DEADLINE_H="${IDENTITY_RELEASE_PROBE_DEADLINE_H:-72}"
case "$DEADLINE_H" in ''|*[!0-9]*|0) DEADLINE_H=72 ;; esac
# Fallback 3600 s = lane knob IDENTITY_RELEASE_CLAIM_STALE_S (same file).
STALE_S="${IDENTITY_RELEASE_CLAIM_STALE_S:-3600}"
case "$STALE_S" in ''|*[!0-9]*) STALE_S=3600 ;; esac
NOW_S="${IDENTITY_RELEASE_NOW:-}"
case "$NOW_S" in ''|*[!0-9]*) NOW_S=$(date -u +%s) ;; esac
NOW_ISO=$(date -u -d "@$NOW_S" +%Y-%m-%dT%H:%M:%SZ)

LOG="$H/logs/identity-release.log"
mkdir -p "$H/logs" 2>/dev/null
# The fleet-standard log (appends `<ISO now> <msg>` to $LOG). The lane
# defines no log/say/STAMP/die of its own (estate-limits helper-def, BH-10657).
# shellcheck disable=SC1091
. "$H/bin/lib/std/log.sh" 2>/dev/null || exit 0
# ir_note <msg...> — one lane line through the std log; echoed in --dry-run.
ir_note() {
  log "identity-release $*" 2>/dev/null
  [ "$DRY" = 1 ] && printf '%s\n' "$*"
  return 0
}
alert() { # alert <project> <KEY> <text>
  "$H/bin/alert-line.sh" --id "identity-release-$1-$2" --project "$1" "[identity-release] $3" >/dev/null 2>&1 || true
}

# shellcheck disable=SC1091
. "$H/bin/jobs-client.sh" 2>/dev/null || { ir_note "jobs-client did not load; nothing done"; exit 0; }
# shellcheck disable=SC1091
. "$H/bin/lib/gh-rest.sh" 2>/dev/null || { ir_note "gh-rest did not load; nothing done"; exit 0; }
# shellcheck disable=SC1091
. "$H/bin/lib/gh-rest-list.sh" 2>/dev/null || true
# shellcheck disable=SC1091
. "$H/bin/lib/tracker.sh" 2>/dev/null || { ir_note "tracker did not load; nothing done"; exit 0; }
# BH-10668: the report issues live on the harness's own project, named from
# HARNESS_REPO (its default is in the deployment defaults home), not a literal.
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$H/bin/lib/deployment.sh}" 2>/dev/null || { ir_note "deployment defaults did not load; nothing done"; exit 0; }
IR_SELF_PROJECT="${HARNESS_REPO##*/}"

TMPD=$(mktemp -d "${TMPDIR:-/tmp}/identity-release.XXXXXX") || exit 0
trap 'rm -rf "$TMPD"' EXIT
KIND=identity-release
TRK_ADAPTER=""   # set by tracker_context (bin/lib/tracker.sh)
TERMINAL="queued,skipped-closed,skipped-open-pr"

# key_re <KEY> — the jq regex for a head branch that names the key: TK-16 in
# ticket/TK-16-r2, never in ticket/TK-160.
key_re() { printf '(^|[^a-z0-9])%s([^0-9]|$)' "$(printf '%s' "$1" | tr 'A-Z' 'a-z')"; }

# ticket_state <project> <ticket-id> — open|closed on stdout, rc 1 unreadable.
ticket_state() {
  local p="$1" tid="$2" s=""
  tracker_context "$p" "$KIND" 2>/dev/null || return 1
  if [ "$TRK_ADAPTER" = github-issues ]; then
    trk_gh_issue_field "$tid" '.state' > "$TMPD/issue-field.out" 2>/dev/null || return 1
    s=$(cat "$TMPD/issue-field.out")
  else
    tracker_read "$tid" > "$TMPD/issue-field.out" 2>/dev/null || return 1
    s=$(jq -r '.state // empty' "$TMPD/issue-field.out" 2>/dev/null)
  fi
  case "$s" in open|closed) printf '%s' "$s" ;; *) return 1 ;; esac
}

# release_row <project> <KEY> <ticket-id> <size> <kind> <slug> <issue-n>
release_row() {
  local p="$1" key="$2" tid="$3" size="$4" kind="$5" slug="$6" rn="$7" rk st rc ist npr ab out
  rk="$p $key"
  rc=0; st=$(job_ledger_get "$KIND" "$rk" 2>/dev/null) || rc=$?
  case "$rc" in
    0) case ",$TERMINAL," in *",$st,"*) return 0 ;; esac ;;
    2) ;;
    *) ir_note "$p $key jobs-unreachable (retry next tick)"; return 0 ;;
  esac
  rc=0; ist=$(ticket_state "$p" "$tid") || rc=$?
  [ "$rc" = 0 ] || { ir_note "$p $key tracker-unreadable (retry next tick)"; return 0; }
  if [ "$ist" = closed ]; then
    if [ "$DRY" = 1 ]; then ir_note "$p $key would skip: ticket closed"; return 0; fi
    job_ledger_put "$KIND" "$rk" skipped-closed "ticket $tid closed" && ir_note "$p $key skipped-closed"
    return 0
  fi
  rc=0; gh_rest_pr_list "$slug" open "" 100 > "$TMPD/open" 2>/dev/null || rc=$?
  [ "$rc" = 0 ] || { ir_note "$p $key github-unreadable rc=$rc HTTP ${GH_REST_STATUS:-000} (retry next tick)"; return 0; }
  npr=$(jq -r --arg re "$(key_re "$key")" \
    '[.[]? | select((.head.ref // "" | ascii_downcase) | test($re)) | .number] | first // empty' "$TMPD/open" 2>/dev/null)
  if [ -n "$npr" ]; then
    if [ "$DRY" = 1 ]; then ir_note "$p $key would skip: open PR #$npr"; return 0; fi
    job_ledger_put "$KIND" "$rk" skipped-open-pr "open PR #$npr" && ir_note "$p $key skipped-open-pr #$npr"
    return 0
  fi
  rc=0; ab=$(job_ledger_get abandoned "$rk" 2>/dev/null) || rc=$?
  case "$rc" in 0) ;; 2) ab="" ;; *) ir_note "$p $key jobs-unreachable (retry next tick)"; return 0 ;; esac
  if [ "$DRY" = 1 ]; then
    ir_note "$p $key would claim, $( [ "$ab" = released ] || printf 'release the abandoned row (%s), ' "${ab:-empty}")queue-put $key $tid size=$size kind=$kind"
    return 0
  fi
  # THE DEDUP BEFORE THE SPEND: one queue line is one metered build.
  rc=0; st=$(job_ledger_claim "$KIND" "$rk" claimed "$STALE_S" "$TERMINAL" "BH-$rn identity release" 2>/dev/null) || rc=$?
  case "$rc" in
    0) ;;
    3) ir_note "$p $key held ($st)"; return 0 ;;
    2) ir_note "$p $key claim-route-absent (nothing done)"; return 0 ;;
    *) ir_note "$p $key jobs-unreachable at claim (retry next tick)"; return 0 ;;
  esac
  if [ "$ab" != released ]; then
    job_ledger_put abandoned "$rk" released "BH-$rn identity release" \
      || { ir_note "$p $key release-write-failed (claim left; retaken after ${STALE_S}s)"; return 0; }
    ir_note "$p $key abandoned ${ab:-empty} -> released"
  fi
  rc=0
  out=$("$H/bin/queue-line-put.sh" "$p" "$key" "$tid" "$size" "$kind" \
        "BH-$rn identity release: rebuild once on the fixed git identity" 2>&1) || rc=$?
  if [ "$rc" != 0 ]; then
    ir_note "$p $key queue-put-failed rc=$rc (claim left; retaken after ${STALE_S}s)"
    alert "$p" "$key" "$p $key: queue-line-put.sh rc=$rc, the release is not queued; the lane retries after ${STALE_S}s. Output: $(head -1 <<<"$out")"
    return 0
  fi
  if job_ledger_put "$KIND" "$rk" queued "released_at=$NOW_ISO" || job_ledger_put "$KIND" "$rk" queued "released_at=$NOW_ISO"; then
    ir_note "$p $key queued ($out)"
  else
    ir_note "$p $key queued-not-recorded ($out)"
    alert "$p" "$key" "$p $key: queued but the identity-release row did not record it; check READY-QUEUE.log before the claim goes stale (${STALE_S}s)"
  fi
  return 0
}

# marker_on_pr <slug> <pr> <marker> — rc 0 found, 1 not found, 2 unreadable.
marker_on_pr() {
  gh_rest_issue_comments "$1" "$2" 1000 > "$TMPD/prc" 2>/dev/null || return 2
  jq -e --arg m "$3" 'any(.[]?; (.body // "") | contains($m))' "$TMPD/prc" >/dev/null 2>&1 && return 0
  return 1
}
# marker_on_report <issue-n> <marker> — the same on cromford #<n>,
# through the tracker seam (TRK_SLUG set by the caller).
marker_on_report() {
  local pg=1 n
  while [ "$pg" -le 10 ]; do
    trk_gh_comments_page "$1" "$pg" > "$TMPD/rc" 2>/dev/null || return 2
    jq -e --arg m "$2" 'any(.[]?; (.body // "") | contains($m))' "$TMPD/rc" >/dev/null 2>&1 && return 0
    n=$(jq 'length' "$TMPD/rc" 2>/dev/null) || return 2
    [ "${n:-0}" -lt 100 ] && return 1
    pg=$((pg + 1))
  done
  return 2
}

# overdue_check <project> <KEY> <released_at> <why>
overdue_check() {
  local p="$1" key="$2" rel="$3" why="$4" rel_s
  [ -n "$rel" ] || return 0
  rel_s=$(date -u -d "$rel" +%s 2>/dev/null) || return 0
  if [ $((NOW_S - rel_s)) -gt $((DEADLINE_H * 3600)) ]; then
    if [ "$DRY" = 1 ]; then ir_note "$p $key would mark the probe overdue ($why)"; return 0; fi
    job_ledger_put "$KIND" "$p $key probe" overdue "$why" || return 0
    ir_note "$p $key probe overdue ($why)"
    alert "$p" "$key" "$p $key: no check-runs line ${DEADLINE_H}h after the release of $rel ($why)"
  else
    ir_note "$p $key probe waiting ($why)"
  fi
  return 0
}

# probe_row <project> <KEY> <slug> <issue-n>
probe_row() {
  local p="$1" key="$2" slug="$3" rn="$4" rc st row rel pick n sha vs vc vercel e2e ename estate estatus line fail=0 marker body
  rc=0; st=$(job_ledger_get "$KIND" "$p $key probe" 2>/dev/null) || rc=$?
  case "$rc" in
    0) case "$st" in posted|overdue) return 0 ;; esac ;;
    2) ;;
    *) return 0 ;;
  esac
  row=$(job_ledger_row "$KIND" "$p $key" 2>/dev/null) || return 0
  [ "$(printf '%s' "$row" | jq -r '.status' 2>/dev/null)" = queued ] || return 0
  rel=$(printf '%s' "$row" | jq -r '.detail // ""' 2>/dev/null | sed -n 's/.*released_at=\([0-9TZ:-]*\).*/\1/p')
  [ -n "$rel" ] || { ir_note "$p $key probe: the queued row has no released_at"; return 0; }
  rc=0; gh_rest_pr_list "$slug" all "" 100 > "$TMPD/prs" 2>/dev/null || rc=$?
  [ "$rc" = 0 ] || { ir_note "$p $key probe: github-unreadable rc=$rc (retry next tick)"; return 0; }
  pick=$(jq -r --arg re "$(key_re "$key")" --arg t "$rel" \
    '[.[]? | select((.head.ref // "" | ascii_downcase) | test($re)) | select((.created_at // "") > $t)]
     | sort_by(.created_at) | last | if . == null then empty else "\(.number)\t\(.head.sha)" end' "$TMPD/prs" 2>/dev/null)
  if [ -z "$pick" ]; then overdue_check "$p" "$key" "$rel" "no PR after the release"; return 0; fi
  n=${pick%%$'\t'*}; sha=${pick#*$'\t'}
  rc=0; gh_rest GET "repos/$slug/commits/$sha/check-runs" -F per_page=100 > "$TMPD/cr" 2>/dev/null || rc=$?
  [ "$rc" = 0 ] || { ir_note "$p $key probe: check-runs unreadable rc=$rc (retry next tick)"; return 0; }
  rc=0; gh_rest GET "repos/$slug/commits/$sha/status" > "$TMPD/ss" 2>/dev/null || rc=$?
  [ "$rc" = 0 ] || { ir_note "$p $key probe: status unreadable rc=$rc (retry next tick)"; return 0; }
  vs=$(jq -r '[.statuses[]? | select((.context // "") | ascii_downcase | startswith("vercel")) | .state] | first // empty' "$TMPD/ss" 2>/dev/null)
  vc=$(jq -r '[.check_runs[]? | select((.name // "") | ascii_downcase | startswith("vercel"))
               | if .status == "completed" then .conclusion else "pending" end] | first // empty' "$TMPD/cr" 2>/dev/null)
  vercel=${vs:-${vc:-absent}}
  e2e=$(jq -r '[.check_runs[]? | select((.name // "") | test("e2e"; "i"))
               | "\(.name)\t\(if .status == "completed" then .conclusion else .status end)\t\(.status)"] | first // empty' "$TMPD/cr" 2>/dev/null)
  if [ -n "$e2e" ]; then
    IFS=$'\t' read -r ename estate estatus <<<"$e2e"
  else
    ename=e2e; estate=absent; estatus=absent
  fi
  case "$vercel" in
    failure|error) fail=1 ;;
    success) [ "$estatus" = completed ] || { overdue_check "$p" "$key" "$rel" "PR #$n E2E $estate"; return 0; } ;;
    *) overdue_check "$p" "$key" "$rel" "PR #$n Vercel $vercel"; return 0 ;;
  esac
  line="$key PR #$n head ${sha:0:12}: Vercel=$vercel E2E=$ename:$estate"
  [ "$fail" = 1 ] && line="FAIL: $line"
  if [ "$DRY" = 1 ]; then ir_note "$p $key would post: $line"; return 0; fi
  marker="<!-- bh-10980-probe $key -->"
  body="$TMPD/body"
  printf '%s\n\n%s\n' "$line" "$marker" > "$body"
  # The PR first, then the report issue: the report issue's marker is what
  # ends the probe, so it is written last.
  rc=0; marker_on_pr "$slug" "$n" "$marker" || rc=$?
  case "$rc" in
    0) ;;
    1) gh_rest_comment "$slug" "$n" "$body" || { ir_note "$p $key probe: PR comment failed (retry next tick)"; return 0; } ;;
    *) ir_note "$p $key probe: PR comments unreadable (retry next tick)"; return 0 ;;
  esac
  tracker_context "$IR_SELF_PROJECT" "$KIND" 2>/dev/null && [ "$TRK_ADAPTER" = github-issues ] \
    || { ir_note "$p $key probe: no $IR_SELF_PROJECT tracker context (retry next tick)"; return 0; }
  rc=0; marker_on_report "$rn" "$marker" || rc=$?
  case "$rc" in
    0) ir_note "$p $key probe: marker already on #$rn" ;;
    1) trk_gh_comment "$rn" "$body" || { ir_note "$p $key probe: #$rn comment failed (retry next tick)"; return 0; } ;;
    *) ir_note "$p $key probe: #$rn comments unreadable (retry next tick)"; return 0 ;;
  esac
  job_ledger_put "$KIND" "$p $key probe" posted "$line" || { ir_note "$p $key probe: posted, row not recorded (the marker stops a second post)"; return 0; }
  ir_note "$p $key probe posted: $line"
  [ "$fail" = 1 ] && alert "$p" "$key" "$line"
  return 0
}

for f in "$H"/catalog/identity-release.d/*.tsv; do
  [ -f "$f" ] || continue
  base=${f##*/}
  if [[ "$base" =~ ^bh-([0-9]+)\.tsv$ ]]; then RN=${BASH_REMATCH[1]}; else ir_note "skip $base: the name is not bh-<N>.tsv"; continue; fi
  while IFS=$'\t' read -r p key tid size kind probe _rest <&3; do
    case "$p" in ''|'#'*) continue ;; esac
    slug=$("$H/bin/fleet-conf.sh" "$p" repo 2>/dev/null) || slug=""
    if [ -z "$slug" ] || [ "$slug" = - ] || ! [[ "$key" =~ ^[A-Z]+-[0-9]+$ ]] || ! [[ "$tid" =~ ^[0-9]+$ ]] \
       || ! [[ "$size" =~ ^(S|M|L|XL)$ ]] || ! [[ "$kind" =~ ^(bug|feature|copy|migration|infra)$ ]]; then
      ir_note "skip invalid row in $base: $p $key $tid $size $kind"
      continue
    fi
    release_row "$p" "$key" "$tid" "$size" "$kind" "$slug" "$RN"
    [ "${probe:-0}" = 1 ] && probe_row "$p" "$key" "$slug" "$RN"
  done 3< "$f"
done
exit 0
