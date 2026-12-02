#!/bin/bash
# bin/suite-fold-lane.sh — THE DAILY HUB LANE THAT FOLDS THE PER-TICKET SUITES
# MERGED PRs ADDED (BH-10686, wave 2 of BH-10665).
#
#   bin/suite-fold-lane.sh [tick]                     (cron runs it once a day)
#   bin/suite-fold-lane.sh record [--repo DIR] [--days N]
#
# gh-rest: no-graphql
#
# THE RECORD (verb `record`). The merge fact is main's first-parent history,
# which every landing path writes (the conductor, the merge queue, Archie, the
# console). The record is DERIVED on each run and is not stored: for each
# first-parent commit of HEAD in DIR in the last N days (SUITE_FOLD_RECORD_DAYS,
# default 14), the files that commit ADDED against its first parent. A path is
# a member when it matches tests/<topic>.bh-<key>-test.sh (the MEMBER_RE of
# bin/suite-fold.sh). A topic stays in the record only while at least one
# tests/<topic>.bh-*-test.sh file is still in the tree, so a folded topic leaves
# the record and a held topic stays. The window is the retention rule.
# Output: one line `topic<TAB>key<TAB>sha12` per added member, sorted. 0
# GitHub calls. DIR defaults to the current directory.
#
# WHAT ONE TICK DOES, in order. Each step can stop the tick.
#   1. Gate. flags/lane-off-suite-fold-lane (or all-off) writes ONE line
#      `<iso> suite-fold-lane off (<why>)` and exits 0.
#   2. Hub only. flock -n on locks/suite-fold-lane.lock.
#   3. git fetch origin main in ${REPOS_ROOT:-/root/repos}/<repo>.
#   4. A detached scratch worktree of origin/main, removed on exit.
#   5. No bin/suite-fold.sh in that tree: tick `no-fold-tool`, rc 0.
#   6. The record of that tree. Empty: tick `none`, rc 0. No GitHub call has
#      happened up to here.
#   7. The hub PR snapshot state/overlap-guard/<repo>-prs.json: an open PR on
#      suite-fold/merged stops the tick (`open #n`). No snapshot:
#      `snapshot-unread`.
#   8. The quarantine list: ONE read of the repo Actions variable
#      CI_QUARANTINE with the admin token. Its `.value` goes to a file passed
#      as --quarantine. A failed read: `quarantine-unread`, rc 1, one warn.
#   9. Each recorded topic, in name order, while the member total stays within
#      SUITE_FOLD_LANE_MAX_MEMBERS (the rest are `deferred`): the TREE'S
#      bin/suite-fold.sh fold <topic> --write. rc 0 with a FOLD line is
#      `folded`, rc 0 with none is `held`, rc 1 is `refused`, rc 2 stops the
#      tick (`tool-usage`, one warn).
#  10. 0 folded: `nothing-foldable`, rc 0.
#  11. The dirty guard: only the deleted members and the targets of folded
#      topics, and a modified path listed in config/suite-fold.registries.tsv.
#      Anything else: `dirty`, rc 1, one warn.
#  12. SUITE_FOLD_LANE_ACT=0 prints `would-open` and the report.
#  13. One commit and a leased hold_push to suite-fold/merged.
#  14. One POST repos/<slug>/pulls with the fold report. Only HTTP 201 with a
#      number counts: `opened #n`.
# The lane never adds a label and never merges: the fold PR goes through review
# and the merge queue like any other PR.
#
# OUTPUT. One tick line in logs/suite-fold-lane.log:
#   <iso> suite-fold-lane <slug> recorded=<n> folded=<n> held=<n> refused=<n>
#     deferred=<n> members=<n> <outcome>
# recorded= counts topics; members= counts the members of the topics passed to
# the tool. Alerts only through bin/lane-alert.sh --severity warn, ids
# suite-fold-quarantine, suite-fold-usage, suite-fold-dirty, suite-fold-push,
# suite-fold-pr.
#
# Exit: 0 the tick ran or a gate stopped it; 1 a fetch, a read, the tool's
# usage, the dirty guard, the push or the PR failed.
#
# KNOBS (catalog/lanes.d/suite-fold-lane.json): SUITE_FOLD_LANE_ACT (1),
# SUITE_FOLD_RECORD_DAYS (14), SUITE_FOLD_LANE_MAX_MEMBERS (150).
# OFF: flags/lane-off-suite-fold-lane. Cron: cron/lanes/788-suite-fold-lane.cron.
# Suite: tests/suite-fold-lane.bh-10686-test.sh.
set -uo pipefail
H="${HARNESS:-/root/harness}"

# kint <value> <default> <min> <max> — an int knob, the default when invalid or out of range.
kint() {
  case "$1" in ''|*[!0-9]*) printf '%s' "$2"; return ;; esac
  [ "${#1}" -le 6 ] && [ "$((10#$1))" -ge "$3" ] && [ "$((10#$1))" -le "$4" ] \
    && printf '%s' "$((10#$1))" || printf '%s' "$2"
}
# The one clock read. SUITE_FOLD_LANE_NOW is the suite's seam.
now_epoch() {
  case "${SUITE_FOLD_LANE_NOW:-}" in ''|*[!0-9]*) date -u +%s ;; *) printf '%s' "$SUITE_FOLD_LANE_NOW" ;; esac
}
MEMBER_RE='^tests/([a-z0-9][a-z0-9._-]*)\.bh-([0-9]+(\.[0-9]+)*)-test\.sh$'

# record <dir> <days> <now> — the derived record of HEAD in <dir> (see header).
record() {
  local dir="$1" days="$2" now="$3" since sha="" line topic key
  local -A seen=() keep=()
  since=$(date -u -d "@$((now - days * 86400))" '+%Y-%m-%dT%H:%M:%SZ') || return 2
  git -C "$dir" rev-parse --verify -q HEAD >/dev/null 2>&1 || return 1
  while IFS= read -r line; do
    if [[ $line =~ ^[0-9a-f]{40}$ ]]; then sha="$line"; continue; fi
    [[ $line =~ $MEMBER_RE ]] || continue
    [ -z "${seen[$line]+x}" ] || continue
    seen[$line]=1
    topic="${BASH_REMATCH[1]}"; key="${BASH_REMATCH[2]}"
    if [ -z "${keep[$topic]+x}" ]; then
      if compgen -G "$dir/tests/$topic.bh-*-test.sh" >/dev/null; then keep[$topic]=1; else keep[$topic]=0; fi
    fi
    if [ "${keep[$topic]}" = 1 ]; then printf '%s\t%s\t%s\n' "$topic" "$key" "${sha:0:12}"; fi
  done < <(git -C "$dir" log --first-parent -m --diff-filter=A --name-only --format=%H \
             --since="$since" HEAD -- tests/ 2>/dev/null) | LC_ALL=C sort -u
}

# The knob reads. Each literal is the fallback of its settings row.
knobs() {
  # lane.suite-fold-lane.suite_fold_lane_act (1; 0 = dry)
  SUITE_FOLD_LANE_ACT=$(kint "${SUITE_FOLD_LANE_ACT:-1}" 1 0 1)
  # lane.suite-fold-lane.suite_fold_record_days (14)
  SUITE_FOLD_RECORD_DAYS=$(kint "${SUITE_FOLD_RECORD_DAYS:-14}" 14 1 90)
  # lane.suite-fold-lane.suite_fold_lane_max_members (150)
  SUITE_FOLD_LANE_MAX_MEMBERS=$(kint "${SUITE_FOLD_LANE_MAX_MEMBERS:-150}" 150 1 500)
}

VERB="${1:-tick}"
case "$VERB" in
  record)
    shift; rdir=. rdays=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --repo) rdir="${2:-}"; shift 2 ;;
        --days) rdays="${2:-}"; shift 2 ;;
        *) echo "usage: suite-fold-lane.sh record [--repo DIR] [--days N]" >&2; exit 2 ;;
      esac
    done
    [ -n "$rdir" ] || { echo "suite-fold-lane: --repo needs a directory" >&2; exit 2; }
    if [ -n "$rdays" ]; then
      case "$rdays" in ''|*[!0-9]*|0) echo "suite-fold-lane: --days wants a whole number from 1 to 90" >&2; exit 2 ;; esac
      [ "$rdays" -le 90 ] || { echo "suite-fold-lane: --days wants a whole number from 1 to 90" >&2; exit 2; }
      SUITE_FOLD_RECORD_DAYS=$rdays
    fi
    knobs
    record "$rdir" "$SUITE_FOLD_RECORD_DAYS" "$(now_epoch)" || { echo "suite-fold-lane: $rdir is not a git checkout" >&2; exit 1; }
    exit 0 ;;
  tick) ;;
  *) echo "usage: suite-fold-lane.sh [tick] | record [--repo DIR] [--days N]" >&2; exit 2 ;;
esac

LOG="$H/logs/suite-fold-lane.log"
mkdir -p "$H/logs" "$H/locks" 2>/dev/null

# >>> lane gate (BH-1165): exits 0 on flags/all-off or flags/lane-off-suite-fold-lane.
# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
# The off answer writes its one line first (BH-10686: "writes one log line").
if command -v lane_paused >/dev/null 2>&1 && lane_paused suite-fold-lane; then
  echo "$(date -u -d "@$(now_epoch)" '+%Y-%m-%dT%H:%M:%SZ') suite-fold-lane off (${LANE_PAUSED_WHY:-paused})" >> "$LOG"
  exit 0
fi
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit suite-fold-lane
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    suite-fold-lane
# shellcheck source=bin/lib/env-path.sh
. "$H/bin/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "$H/env"; }
HENV=$(harness_env_dir)
if [ -f "$HENV/global.env" ]; then set -a
  # shellcheck disable=SC1091
  . "$HENV/global.env" 2>/dev/null; set +a; fi
# Again below the env load: global.env re-assigns what the row exported (section
# 16 of tests/lanes-registry-test.sh).
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    suite-fold-lane
export HARNESS="$H"
# shellcheck disable=SC1091
{
  . "$H/bin/lib/hub-box.sh" 2>/dev/null || true
  . "$H/bin/lib/gh-rest.sh" 2>/dev/null || true
  . "$H/bin/lib/gh-app-auth.sh" 2>/dev/null || true
  . "$H/bin/lib/pr-trailers.sh" 2>/dev/null || true
  . "$H/bin/lib/hold-push.sh" 2>/dev/null || true
}
# The suite's seam: a file that redefines the contract functions as recorders.
# Sandbox only, and settable:false in the registry, so no settings row reaches it.
if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [ -n "${SUITE_FOLD_LANE_FIXTURE:-}" ]; then
  # shellcheck disable=SC1090
  . "$SUITE_FOLD_LANE_FIXTURE"
fi
for f in is_hub_box local_box_name gh_rest gh_rest_var gh_default_auth_for_slug pr_trailers_apply hold_push; do
  command -v "$f" >/dev/null 2>&1 || { echo "suite-fold-lane: $f is missing (bin/lib/)" >&2; exit 1; }
done

is_hub_box "$(local_box_name)" || exit 0

# BH-4080: HARNESS_REPO's default lives in the deployment defaults home.
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$(dirname "${BASH_SOURCE[0]}")/lib/deployment.sh}" || exit 1
SLUG="$HARNESS_REPO"
PROJECT="${SLUG#*/}"
REPO_DIR="${REPOS_ROOT:-/root/repos}/$PROJECT"
BR=suite-fold/merged
PRC="$H/state/overlap-guard/$PROJECT-prs.json"
exec 9>"$H/locks/suite-fold-lane.lock" || exit 0
flock -n 9 || { echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') suite-fold-lane another tick holds the lock, skipping" >> "$LOG"; exit 0; }

knobs
NOW=$(now_epoch)
ISO=$(date -u -d "@$NOW" '+%Y-%m-%dT%H:%M:%SZ')

N_REC=0 N_FOLDED=0 N_HELD=0 N_REFUSED=0 N_DEFERRED=0 N_MEMBERS=0
tick() { # tick <outcome> — the one log line of this run.
  echo "$ISO suite-fold-lane $SLUG recorded=$N_REC folded=$N_FOLDED held=$N_HELD refused=$N_REFUSED deferred=$N_DEFERRED members=$N_MEMBERS $1" >> "$LOG"
}
warn() { # warn <id> <text>
  "$H/bin/lane-alert.sh" --severity warn --id "$1" suite-fold-lane "$2" >/dev/null 2>&1
}

d=$(mktemp -d "${TMPDIR:-/tmp}/suite-fold-lane.XXXXXX") || { tick mktemp-failed; exit 1; }
WT="$d/wt"
cleanup() {
  case "$d" in "${TMPDIR:-/tmp}"/suite-fold-lane.?*) rm -rf "$d" ;; esac
  git -C "$REPO_DIR" worktree prune >/dev/null 2>&1
}
trap cleanup EXIT

# ── 3-4. the tree ───────────────────────────────────────────────────────────
git -C "$REPO_DIR" fetch -q origin main >/dev/null 2>&1 || { tick fetch-failed; exit 1; }
git -C "$REPO_DIR" worktree add -q -f --detach "$WT" origin/main >/dev/null 2>&1 || { tick worktree-failed; exit 1; }
TOOL="$WT/bin/suite-fold.sh"
[ -f "$TOOL" ] || { tick no-fold-tool; exit 0; }

# ── 6. the record ───────────────────────────────────────────────────────────
record "$WT" "$SUITE_FOLD_RECORD_DAYS" "$NOW" > "$d/record" || { tick record-failed; exit 1; }
cut -f1 "$d/record" | LC_ALL=C sort -u > "$d/topics"
N_REC=$(grep -c . "$d/topics")
[ "$N_REC" = 0 ] && { tick none; exit 0; }

# ── 7. the open lane PR ─────────────────────────────────────────────────────
if ! jq -e 'type == "array"' "$PRC" >/dev/null 2>&1; then tick snapshot-unread; exit 0; fi
pn=$(jq -r --arg b "$BR" '[.[] | select(.headRefName == $b and ((.number // 0) | tonumber? // 0) > 0) | .number][0] // empty' "$PRC" 2>/dev/null)
[ -n "$pn" ] && { tick "open #$pn"; exit 0; }

# ── 8. the quarantine list ──────────────────────────────────────────────────
ADM="${GH_ADMIN_TOKEN:-}"
[ -n "$ADM" ] || ADM=$(sed -n 's/^\(export \)\{0,1\}GH_ADMIN_TOKEN=//p' "$HENV/github-admin.env" 2>/dev/null | tr -d "\"'" | head -n 1)
QV="" rc=0
if [ -z "$ADM" ]; then rc=no-token
else GH_ETAG=0 GH_TOKEN="$ADM" gh_rest_var QV GET "repos/$SLUG/actions/variables/CI_QUARANTINE" || rc=$?
fi
if [ "$rc" != 0 ] || ! printf '%s' "$QV" | jq -er '.value | strings' > "$d/quarantine" 2>/dev/null; then
  warn suite-fold-quarantine "the CI_QUARANTINE variable of $SLUG could not be read (${rc/#0/bad shape}, HTTP ${GH_REST_STATUS:-?}); no suite topic folded"
  tick quarantine-unread; exit 1
fi

# ── 9. fold each topic ──────────────────────────────────────────────────────
: > "$d/report"; : > "$d/rows"; : > "$d/folded"
while IFS= read -r topic; do
  n=$(compgen -G "$WT/tests/$topic.bh-*-test.sh" | grep -c .)
  if [ "$N_DEFERRED" -gt 0 ] || [ $((N_MEMBERS + n)) -gt "$SUITE_FOLD_LANE_MAX_MEMBERS" ]; then
    N_DEFERRED=$((N_DEFERRED + 1)); printf '%s\t-\t-\tdeferred\n' "$topic" >> "$d/rows"; continue
  fi
  N_MEMBERS=$((N_MEMBERS + n))
  rc=0
  (cd "$WT" && "$TOOL" fold "$topic" --write --repo "$WT" --project "$PROJECT" \
     --prs "$PRC" --quarantine "$d/quarantine") < /dev/null > "$d/out" 2>&1 || rc=$?
  cat "$d/out" >> "$d/report"
  nf=$(grep -c '^FOLD ' "$d/out"); ns=$(grep -c '^SKIP ' "$d/out")
  case "$rc" in
    0) if [ "$nf" -gt 0 ]; then v=folded; N_FOLDED=$((N_FOLDED + 1)); printf '%s\n' "$topic" >> "$d/folded"
       else v=held; N_HELD=$((N_HELD + 1)); fi ;;
    1) v=refused; N_REFUSED=$((N_REFUSED + 1)) ;;  # writes nothing; the dirty guard catches a stray file
    *) warn suite-fold-usage "bin/suite-fold.sh fold $topic refused the lane's arguments (rc $rc) on $SLUG; the lane is broken"
       tick tool-usage; exit 1 ;;
  esac
  printf '%s\t%s\t%s\t%s\n' "$topic" "$nf" "$ns" "$v" >> "$d/rows"
done < "$d/topics"

[ "$N_FOLDED" = 0 ] && { tick nothing-foldable; exit 0; }

# ── 11. the dirty guard ─────────────────────────────────────────────────────
git -C "$WT" status --porcelain --untracked-files=all > "$d/status" 2>/dev/null
: > "$d/regs"
[ -f "$WT/config/suite-fold.registries.tsv" ] \
  && grep -v '^#' "$WT/config/suite-fold.registries.tsv" | cut -f1 | grep . > "$d/regs"
dirty=""
while IFS= read -r line; do
  st="${line:0:2}" p="${line:3}" okp=0
  while IFS= read -r t; do
    case "$st" in
      ' D'|'D ') [[ $p == tests/"$t".bh-*-test.sh && $p =~ $MEMBER_RE && ${BASH_REMATCH[1]} == "$t" ]] && okp=1 ;;
      '??'|'A '|'AM'|' M'|'M '|'MM') [ "$p" = "tests/$t-test.sh" ] && okp=1 ;;
      'R '|'RM') [[ ${p%% -> *} =~ $MEMBER_RE && ${BASH_REMATCH[1]} == "$t" && ${p#* -> } == "tests/$t-test.sh" ]] && okp=1 ;;
    esac
    [ "$okp" = 1 ] && break
  done < "$d/folded"
  if [ "$okp" = 0 ]; then
    case "$st" in ' M'|'M '|'MM') grep -qxF -- "$p" "$d/regs" && okp=1 ;; esac
  fi
  [ "$okp" = 1 ] || { dirty="$line"; break; }
done < "$d/status"
if [ -n "$dirty" ]; then
  warn suite-fold-dirty "bin/suite-fold.sh left '$dirty' in the worktree of $SLUG; no PR opened"
  tick dirty; exit 1
fi

TITLE="chore(tests): fold $N_FOLDED suite topic(s) added by merged PRs"
{ printf 'The suite-fold lane read the per-ticket suites that merged PRs added to main in the last %s days.\n' "$SUITE_FOLD_RECORD_DAYS"
  printf 'It folded %s topic(s) with `bin/suite-fold.sh fold --write`. Held: %s. Refused: %s. Deferred to the next run (over %s members): %s.\n\n' \
    "$N_FOLDED" "$N_HELD" "$N_REFUSED" "$SUITE_FOLD_LANE_MAX_MEMBERS" "$N_DEFERRED"
  printf '| topic | folded | skipped | verdict |\n|---|---|---|---|\n'
  awk -F'\t' '{ printf "| `%s` | %s | %s | %s |\n", $1, $2, $3, $4 }' "$d/rows"
  printf '\nA held, refused or deferred topic stays in the record, and the next run proposes it again.\n\n'
  grep '^TEST-CHANGE: ' "$d/report"
  printf '\n```text\n'; cat "$d/report"; printf '```\n'
} > "$d/body"

# ── 12. dry ─────────────────────────────────────────────────────────────────
if [ "$SUITE_FOLD_LANE_ACT" = 0 ]; then
  echo "would-open folded=$N_FOLDED held=$N_HELD refused=$N_REFUSED deferred=$N_DEFERRED"
  cat "$d/report"
  tick would-open; exit 0
fi

# ── 13. commit and push ─────────────────────────────────────────────────────
# BH-9211: the branch is pushed, so the commit carries THE row (gi_git), never
# a lane identity. Missing lib = gi_git undefined = commit-failed, no push.
# shellcheck source=bin/lib/git-identity.sh
command -v gi_git >/dev/null 2>&1 || . "$H/bin/lib/git-identity.sh" 2>/dev/null
git -C "$WT" add -A >/dev/null 2>&1 \
  && gi_git -C "$WT" commit -q -m "$TITLE" >/dev/null 2>&1 \
  || { tick commit-failed; exit 1; }
gh_default_auth_for_slug "$SLUG" >/dev/null 2>&1 || { tick auth-failed; exit 1; }
# The push goes through hold_push (BH-2504), never a raw git push. The branch is
# the lane's own and has no ticket (`none`). Step 7 proved no open PR uses it,
# so a branch left by a closed PR is replaced under a lease on the sha the
# remote holds now, or `new` when there is none.
lease=""
if ! lease=$(git -C "$WT" ls-remote origin "refs/heads/$BR" 2>/dev/null | cut -f1); then
  warn suite-fold-push "the remote head of $BR on $SLUG could not be read; no PR opened"
  tick push-failed; exit 1
fi
if ! hold_push "$PROJECT" none "$WT" origin HEAD "$BR" "${lease:-new}" >/dev/null 2>&1; then
  warn suite-fold-push "the push of $BR to $SLUG failed; no PR opened"
  tick push-failed; exit 1
fi

# ── 14. the PR ──────────────────────────────────────────────────────────────
# >>> pr trailers (BH-3987)
pr_trailers_apply "$d/body" lane:suite-fold-lane none \
  || echo "suite-fold-lane: pr trailers: could not write $d/body; the PR opens without trailers" >&2
jq -n --arg t "$TITLE" --arg h "$BR" --rawfile b "$d/body" \
  '{title: $t, head: $h, base: "main", body: $b}' > "$d/pr.json"
rc=0; gh_rest POST "repos/$SLUG/pulls" --input "$d/pr.json" > "$d/pr.out" 2>/dev/null || rc=$?
# <<< pr trailers
prn=$(jq -e '.number | numbers' "$d/pr.out" 2>/dev/null) || prn=""
if [ "$rc" != 0 ] || [ "${GH_REST_STATUS:-}" != 201 ] || [ -z "$prn" ]; then
  warn suite-fold-pr "opening the PR for $BR on $SLUG was refused (HTTP ${GH_REST_STATUS:-?}); the next run retries"
  tick pr-failed; exit 1
fi
tick "opened #$prn"
exit 0
