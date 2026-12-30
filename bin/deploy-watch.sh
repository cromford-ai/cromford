#!/bin/bash
# bin/deploy-watch.sh — the live check after a deploy (BH-12016, part of BH-11925).
#
#   deploy-watch.sh --box                every project of this box, some at a time
#   deploy-watch.sh --project <project>  one project
#
# After production starts to serve a new sha, each tick checks it until
# deploy_watch.window_min minutes are over: the page (bin/lib/smoke-probe.sh), then
# a real sign-in with the QA account (bin/qa-signin-check.mjs). A failed check gets
# one second try. If that fails too, bin/lib/deploy-revert.sh decides: the MODE
# (deploy_watch.mode: off | observe | act) is explained in its header, and a stop
# of the deploys ends with `bin/deploy-stop.sh clear <project> "<reason>"`.
# bin/deploy-train.sh is the other caller: it acts when production does NOT serve
# the merge, this lane when it does. No model call.
#
# WHAT A CHECK CAN SAY
#   ok       page 2xx or 3xx; the sign-in landed
#   fail     page 000, 404, another 4xx or 5xx; the sign-in went back to /sign-in
#            or never left it. Two times, on the same served sha.
#   unknown  everything that says nothing about the deploy: 401 403 408 425 429,
#            a busy or banned QA account, an error of the Clerk API, no browser.
#            Never a failure.
# One Clerk fault does read as `fail`: its API answers but its browser script does
# not load, so the page never leaves /sign-in. A broken deploy looks the same.
#
# THE ROW. Ledger deploy_watch/<project>, one per project, written by this box only:
#   watching  the window is open
#   good      the window is over and the page passed on this sha
#   unproven  the window is over and the page never answered the question
#   failed    with `decision`: pending (the next tick checks and decides again) or
#             one word: off observed opened stopped conflict cap stale no-baseline
#             not-ancestor too-many revert-in-batch
# detail: {v, project, sha, since, checks:{smoke,signin}, fail:{check,why,at},
#          decision, alerts}. A check has state (ok failing unknown missing), ok_at,
# ok_sha (the last good sha), base (the last good sha BEFORE this one), last.
# bin/live-check-coverage.sh and dr_act_ready read it.
#
# THE ORDER. The failure is in the row before anything acts on it. In act mode:
# the claim of deploy_revert/<project>@<sha>, drg_gate (one open rollback), the
# migration check, the PR, its row, the alert, the tickets.
#
# NOT SEEN. A deploy that also breaks the version address: this lane then knows no
# sha and checks nothing. The deploy train's verify covers that case.
# NOT CHECKED. A project with no production site, deploy.<project>.kind = none, or
# a hand release (catalog/release-model.tsv).
#
# Exit 0; 2 for bad usage. Clock seam: DEPLOY_ROLLBACK_NOW.
# Log: logs/deploy-watch.log. Off: flags/lane-off-deploy-watch.
# gh-rest: no-graphql
# gh-identity: app-token
set -uo pipefail
H="${HARNESS:-/root/harness}"; export HARNESS="$H"
usage() { echo "usage: deploy-watch.sh --box | --project <project>" >&2; exit 2; }
P=""
case "${1:-}" in
  --box) [ $# = 1 ] || usage ;;
  --project) [ $# = 2 ] && [[ "$2" =~ ^[A-Za-z0-9_.-]+$ ]] || usage; P="$2" ;;
  *) usage ;;
esac
[ -z "$P" ] || "$H/bin/fleet-conf.sh" "$P" repo >/dev/null 2>&1 || { echo "deploy-watch: $P is not in fleet.conf" >&2; exit 2; }
. "$H/bin/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "$H/env"; }
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
set -a; . "$HENV/global.env" 2>/dev/null; set +a
# shellcheck source=bin/lib/lane-gate.sh
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit deploy-watch "$P"
mkdir -p "$H/logs" "$H/locks"
LOG="$H/logs/deploy-watch.log"; PROJECT="${P:-box}"
# shellcheck source=/dev/null
. "$H/bin/jobs-client.sh" 2>/dev/null
set -uo pipefail
for f in deploy-revert deploy-rollback-guard smoke-probe deploy-kind release-model gh-app-auth gh-rest; do
  # shellcheck source=/dev/null
  . "$H/bin/lib/$f.sh" 2>/dev/null || { echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') bin/lib/$f.sh did not load — nothing checked" >> "$LOG"; exit 0; }
done
DR_BY=watch; DR_LANE=deploy-watch; DRG_WHO="DEPLOY WATCH"

# served_sha — sets LIVE to the full sha production serves, or to nothing with
# the reason in LIVE_WHY.
served_sha() {
  local f id sha n
  LIVE=; LIVE_WHY="production names no sha"
  if [ -n "${VERSION_URL:-}" ]; then
    LIVE=$(curl -s --max-time "$(dr_knob version_timeout_s)" ${VERSION_AUTH:+-H "$VERSION_AUTH"} "$VERSION_URL" | jq -r '.sha // .commit // empty' 2>/dev/null)
  else
    # As LATER_DEPLOY in bin/deploy-verify.sh: the newest production deployment
    # whose newest final state is success. The same row bounds the list.
    n=$(setting_get deploy.verify.later_deploy_scan 2>/dev/null); [[ "$n" =~ ^[1-9][0-9]?$|^100$ ]] || n=10
    f=$(mktemp "${TMPDIR:-/tmp}/deploy-watch.XXXXXX") || return 0
    if GH_REASON=backstop gh_rest GET "repos/$SLUG/deployments?per_page=$n" > "$f" 2>/dev/null; then
      while read -r id sha; do
        GH_REASON=backstop gh_rest GET "repos/$SLUG/deployments/$id/statuses?per_page=20" > "$f.s" 2>/dev/null || break
        [ "$(jq -r '[.[]? | select(.state == "success" or .state == "failure" or .state == "error")][0].state // empty' "$f.s" 2>/dev/null)" = success ] || continue
        LIVE=$sha; break
      done <<<"$(jq -r '.[]? | select(.environment | test("production"; "i")) | "\(.id) \(.sha)"' "$f" 2>/dev/null)"
    fi
    rm -f "$f" "$f.s"
  fi
  # Only the shape goes in the log: the address can answer any text.
  [[ "$LIVE" =~ ^[0-9a-f]{40}$ ]] || { [ -z "$LIVE" ] || LIVE_WHY="its version is ${#LIVE} characters, not a full 40-character sha"; LIVE=; }
}

# smoke_once, signin_once — one try. They set CK (ok | fail | unknown) and CWHY.
smoke_once() {
  local c; c=$(smoke_code "$(smoke_url "$PROJECT" "$PROD" 2>>"$LOG")")
  CWHY="the page answered HTTP $c"
  case "$c" in 2??|3??) CK=ok ;; 401|403|408|425|429) CK=unknown ;; *) CK=fail ;; esac
}
signin_once() {
  local out rc=0
  # The timeout is inside the wrapper: the wrapper must always put the ban back.
  out=$(QA_UNBAN_WAIT="$(dr_knob signin_wait_s)" "$H/bin/qa-unbanned.sh" "$PROJECT" "$QA_TEST_USER_ID" -- \
    timeout -k 10 "$(dr_knob signin_timeout_s)" node "$H/bin/qa-signin-check.mjs" "$PROD" "$REPO_DIR" 2>&1 </dev/null) || rc=$?
  # Only the two texts below are about the site. The rest can hold an account id,
  # so only its exit code is written down.
  CK=unknown; CWHY="the sign-in check gave no clear answer (exit code $rc)"
  case "$rc" in
    0) CK=ok; CWHY="" ;;
    1) case "$out" in
         *"bounced back to "*) CK=fail; CWHY="the sign-in bounced back to /sign-in" ;;
         *"waitForURL: Timeout"*) CK=fail; CWHY="the sign-in never left /sign-in" ;;
       esac ;;
  esac
}
# run_check <smoke|signin> — one try, and after a failure a second one. A failure
# counts only when production still serves the same sha.
run_check() {
  "$1_once"; [ "$CK" = fail ] || return 0
  sleep "$(dr_knob recheck_wait_s)"
  "$1_once"; [ "$CK" = fail ] || return 0
  served_sha; [ "$LIVE" = "$SHA" ] || { CK=unknown; CWHY="production moved to another sha during the check"; }
}

det() { jq -r "$1" <<<"$D" 2>/dev/null; }
edit() { local n; n=$(jq -c "$@" <<<"$D" 2>/dev/null) && [ -n "$n" ] && D=$n; }   # edit [jq args] <filter>
put() { job_ledger_put deploy_watch "$PROJECT" "$1" "$D" >/dev/null 2>&1 || { dr_log "the deploy_watch row ($1) was not written — the next tick tries again"; return 1; }; }
note_check() { # note_check <smoke|signin> — CK and CWHY into the row
  edit --arg c "$1" --arg k "$CK" --arg w "$CWHY" --arg s "$SHA" --argjson n "$NOW" '.checks[$c] |= (del(.why, .need) + {last:$k, last_at:$n}
    + (if $k == "ok" then {state:"ok", ok_at:$n, ok_sha:$s}
       elif $k == "fail" then {state:"failing", ok_sha:.base, why:$w}
       else {state:(if .state == "ok" or .state == "failing" then .state else "unknown" end), why:$w} end))'
  [ "$CK" = ok ] || { dr_log "${SHA:0:8} $1 $CK: $CWHY"; return 0; }
  # The check works again: each alert that this lane sent for it ends here.
  local id
  while read -r id; do
    [ -n "$id" ] && "$H/bin/lane-alert.sh" --resolve --id "$id" deploy-watch "[$PROJECT] production serves ${SHA:0:8} and the $1 check passes" >/dev/null 2>&1
  done <<<"$(jq -r --arg c "$1" '.alerts[]? | select(.check == $c) | .id' <<<"$D")"
  edit --arg c "$1" '.alerts = [.alerts[]? | select(.check != $c)]'
}

# later <why> — no decision on this tick. The row stays `failed`, pending.
later() { DEC=pending; WHY=$1; dr_log "${SHA:0:8} no decision yet: $1"; }
# rrow <status> [rule] — the deploy_revert row of an end that opened no PR.
rrow() { dr_row_put "$1" "${2:-none}" "" "$(jq -nc --arg m "${MIG:-}" --arg w "$FR" '{migration:$m, why:$w, mode:"act"}')" || dr_log "the deploy_revert row ($1) was not written"; }

# opened_tail <rule> — the PR in DR_* is open: its row, the queue, one alert, the tickets.
opened_tail() {
  local m s
  dr_opened_put "$1" "$MIG" "$FR" || true
  # The row is the queue entry (state/merge-queue is class rows).
  merge_queue_put "$PROJECT" "$DR_PR" "$SLUG" "revert PR of the live check (rule $1)" >/dev/null 2>&1 \
    || DR_NOTE="$DR_NOTE. The merge queue did not take PR #$DR_PR: add it by hand"
  "$H/bin/merge-queue.sh" "$PROJECT" >/dev/null 2>&1 8>&-
  dr_alert critical "$AID" "LIVE CHECK FAILED: production serves ${SHA:0:8} and $FR. Revert PR $DR_URL is open (rule $1)$DR_NOTE. Production stays as it is until that PR merges."
  dr_log "revert PR $DR_URL is open (rule $1)$DR_NOTE"
  if [ -n "$DR_REVERTED" ] && m=$(mktemp "${TMPDIR:-/tmp}/deploy-watch.XXXXXX"); then
    while read -r s; do printf '%s\t-\n' "$s"; done <<<"$DR_REVERTED" > "$m"
    "$H/bin/deploy-rollback-board.sh" "$PROJECT" "$DR_URL" "$FR" "$m" live-check >> "$LOG" 2>&1 || true
    rm -f "$m"
  fi
  DEC=opened
}

# adopt <PR url> — this target has a PR and no opened row: a run died between the
# two. Make the row from the PR. The hub sends the review request.
adopt() {
  local f st
  DR_URL=$1; DR_PR=$(grep -oE '[0-9]+$' <<<"$1"); DR_NOTE="$_DR_HUB_NOTE"; DR_REVIEW=hub
  f=$(mktemp "${TMPDIR:-/tmp}/deploy-watch.XXXXXX") || { later "no temp file"; return; }
  if GH_REASON=backstop gh_rest GET "repos/$SLUG/pulls/$DR_PR" > "$f" 2>/dev/null; then
    st=$(jq -r '.state // empty' "$f"); DR_HEAD=$(jq -r '.head.sha // empty' "$f")
    DR_REVERTED=$(jq -r '.body // "" | split("\n")[] | select(startswith("Reverted:")) | ltrimstr("Reverted:")' "$f" | tr -d '\r' | tr ' ' '\n' | grep -E '^[0-9a-f]{40}$')
    if [ "$st" = open ]; then opened_tail recovered
    else DR_REVIEW=closed; DR_NOTE=""; dr_opened_put recovered "$MIG" "$FR" || true; DEC=opened; fi
  else later "PR #$DR_PR of this target could not be read"; fi
  rm -f "$f"
  [ "$DEC" != pending ] || rrow waiting
}

# decide — what to do about the failure FC. Sets DEC (a word of the header) and
# WARN (a text that is sent as a warn alert after the row is written).
decide() {
  local base n st subj rc=0 pick rule
  TARGET=$SHA; DR_CHECK=$FC; DEC=pending; WARN=; WHY=; MIG=; DR_NOT_READY=
  DRG_FAIL_WHAT="failed the ${FC/signin/sign-in} check at ${SHA:0:8}"
  dr_effective_mode "$PROJECT" observe
  if [ "$DR_MODE_SRC" = unread ]; then later "the mode did not answer"; return; fi
  case "$DR_NOT_READY" in *"did not answer") later "$DR_NOT_READY"; return ;; esac
  if [ "$DR_MODE" = off ]; then DEC=off; return; fi
  base=$(det ".checks.$FC.base // empty")
  if [ -z "$base" ] || [ "$base" = "$SHA" ]; then DEC=no-baseline; WARN="This check never passed before, so no revert is possible."; return; fi
  git -C "$REPO_DIR" fetch -q origin 2>/dev/null 8>&- || { later "git fetch failed in $REPO_DIR"; return; }
  git -C "$REPO_DIR" merge-base --is-ancestor "$base" "$SHA" 2>/dev/null && git -C "$REPO_DIR" merge-base --is-ancestor "$SHA" origin/main 2>/dev/null \
    || { DEC=not-ancestor; WARN="The last good sha ${base:0:8} is not before it on main, so no revert is opened."; return; }
  SHAS=$(git -C "$REPO_DIR" rev-list --first-parent --reverse "$base..$SHA"); n=$(grep -c . <<<"$SHAS")
  if [ "$n" -gt "$(dr_knob batch_max)" ]; then DEC=too-many; WARN="$n merges went live since the last good sha ${base:0:8}: too many for an automatic revert."; return; fi
  # A revert of a revert brings the first defect back. A person must look.
  subj=$(git -C "$REPO_DIR" log --first-parent --format=%s "$base..$SHA") || { later "the merges of the batch could not be read"; return; }
  if grep -qE '^(Revert "|Rollback: )|^Merge pull request #[0-9]+ from [^ ]*/rollback/' <<<"$subj"; then
    DEC=revert-in-batch; WARN="A revert is among the $n merges since the last good sha ${base:0:8}, so no automatic revert is opened."; return
  fi
  MIG=$(dr_migration "$base" "$SHA")
  if [ "$DR_MODE" != act ]; then
    dr_observe "$MIG" "production serves ${SHA:0:8} and $FR" || { later "the observed row was not written"; return; }
    # A row that was there already keeps its own word.
    case "$DR_ST" in opened|stopped|conflict|cap|stale) DEC=$DR_ST ;; *) DEC=observed ;; esac
    return
  fi

  st=$(job_ledger_claim deploy_revert "$PROJECT@$SHA" opening "$(dr_knob claim_stale_s)" opened,observed,stopped,conflict,cap,stale) || rc=$?
  case "$rc:$st" in
    0:*) ;;
    3:opening|3:) later "another run holds this target"; return ;;
    3:*) DEC=$st; return ;;
    *) later "the claim did not answer"; return ;;
  esac
  gh_auth_for "$SLUG" 2>/dev/null || true
  rc=0; drg_gate || rc=$?
  for n in $DRG_SWEPT; do # the row only: bin/merge-queue.sh removes the marker of a closed PR itself
    command -v merge_queue_set >/dev/null 2>&1 && merge_queue_set "$PROJECT" "$n" dropped "dequeued: stale rollback closed by the live check watch" >/dev/null 2>&1
  done
  if [ "$rc" != 0 ]; then
    case "$DRG_VERDICT" in
      dup) if [ -n "$DRG_URL" ]; then adopt "$DRG_URL"
           else case "$DRG_REASON" in *capped*) DEC=cap ;; *) DEC=stale ;; esac; rrow "$DEC"; fi ;;
      cap|stale) DEC=$DRG_VERDICT; rrow "$DEC" ;;
      *) rrow waiting; later "the rollback gate did not decide: $DRG_REASON" ;;
    esac
    return
  fi
  case "$MIG" in non-additive|unproven)
    if dr_stop "$PROJECT" "$SHA" "$FR, and $(dr_migration_why "$MIG")"; then rrow stopped; DEC=stopped
    else rrow waiting; later "the deploy stop could not be recorded"; fi
    return ;;
  esac
  pick=$(dr_pick); rule=${pick%% *}; rc=0
  dr_open_pr "${pick#* }" "Automatic rollback (deploy train rules, live check watch): production serves ${SHA:0:8} and $FR. Reverting to restore the last good state, ${base:0:8}. Culprit rule: $rule." 8>&- || rc=$?
  # A push that failed says nothing about the revert: try again, as for no PR number.
  case "$rc:$DR_NOTE" in 1:push|1:no) rc=2 ;; esac
  case "$rc" in
    0) # The guard's row lists what the PR reverts, not the batch.
       SHAS=$DR_REVERTED; drg_record "$DR_PR" "$DR_URL"
       opened_tail "$rule" ;;
    1) rrow conflict "$rule"; DEC=conflict
       dr_alert critical "$AID" "LIVE CHECK FAILED: production serves ${SHA:0:8} and $FR. The automatic revert does not apply ($DR_NOTE), so no PR was opened. A person must fix or revert it." ;;
    *) rrow waiting "$rule"; later "no revert PR yet ($DR_NOTE)" ;;
  esac
}

# watch_one <project> — one tick of one project. Always in its own subshell.
watch_one() {
  local st rc=0 since failed miss
  PROJECT=$1; unset VERSION_URL VERSION_AUTH QA_CLERK_SECRET_KEY QA_TEST_USER_ID
  # shellcheck disable=SC1090
  set -a; . "$HENV/global.env" 2>/dev/null; . "$HENV/$PROJECT.env" 2>/dev/null; set +a
  command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply deploy-watch "$PROJECT"
  dr_live_exempt "$PROJECT" && return 0
  SLUG=$("$H/bin/fleet-conf.sh" "$PROJECT" repo 2>/dev/null); PROD=$("$H/bin/fleet-conf.sh" "$PROJECT" prod 2>/dev/null)
  REPO_DIR="${REPOS_ROOT:-/root/repos}/$PROJECT"
  exec 8>"$H/locks/deploy-watch-$PROJECT.lock"; flock -n 8 || return 0
  gh_auth_for "$SLUG" 2>/dev/null || true
  served_sha; SHA=$LIVE; [ -n "$SHA" ] || { dr_log "$LIVE_WHY — nothing checked"; return 0; }
  _dr_row deploy_watch "$PROJECT" || rc=$?
  [ "$rc" != 1 ] || { dr_log "the ledger did not answer — nothing checked"; return 0; }
  NOW=$(dr_now); D=$DR_DET; st=$DR_ST; AID="deploy-revert-$PROJECT-${SHA:0:8}"
  if [ "$(det '.sha // empty')" != "$SHA" ]; then
    # A new sha. The last good sha of each check is what a revert goes back to.
    st=watching
    D=$(jq -c --arg p "$PROJECT" --arg s "$SHA" --argjson n "$NOW" '
      def next: {state:(.state // "unknown"), ok_at, ok_sha, base:(.ok_sha // .base)};
      {v:1, project:$p, sha:$s, since:$n, checks:{smoke:(.checks.smoke // {} | next), signin:(.checks.signin // {} | next)}, alerts:(.alerts // [])}' <<<"$D")
  fi
  case "$st" in good|unproven) return 0 ;; failed) [ "$(det .decision)" = pending ] || return 0 ;; esac
  since=$(det .since)
  if [ "$st" = watching ] && [ $(( NOW - since )) -ge $(( $(dr_knob window_min) * 60 )) ]; then
    st=unproven; [ "$(det .checks.smoke.ok_sha)" != "$SHA" ] || st=good
    put "$st" && dr_log "${SHA:0:8} the window is over: $st"
    return 0
  fi

  failed=
  run_check smoke; note_check smoke
  if [ "$CK" = fail ]; then failed=smoke
  elif [ "$CK" = ok ]; then
    miss=; [ -n "${QA_CLERK_SECRET_KEY:-}" ] || miss=QA_CLERK_SECRET_KEY
    [ -n "${QA_TEST_USER_ID:-}" ] || miss="${miss:+$miss }QA_TEST_USER_ID"
    if [ -n "$miss" ]; then edit --arg m "$miss" '.checks.signin |= (del(.why, .last) + {state:"missing", need:($m | split(" "))})'
    else run_check signin; note_check signin; [ "$CK" != fail ] || failed=signin; fi
  fi
  if [ -z "$failed" ]; then
    # After an unknown answer a failure that waits for its decision stays one.
    if [ "$st" = failed ] && [ "$CK" = unknown ]; then put failed; return 0; fi
    edit 'del(.fail, .decision)'; put watching; return 0
  fi

  FC=$failed; FR="the ${FC/signin/sign-in} check failed two times: $CWHY"
  edit --arg c "$FC" --arg w "$FR" --argjson n "$NOW" '.fail = {check:$c, why:$w, at:(.fail.at // $n), late:(.fail.late // false)} | .decision = "pending"'
  put failed || return 0   # nothing acts on a failure that is not on the record
  decide
  if [ "$DEC" = pending ]; then
    # Say it one time when the decision takes longer than the window.
    [ "$(det .fail.late)" = false ] && [ $(( NOW - $(det .fail.at) )) -ge $(( $(dr_knob window_min) * 60 )) ] || return 0
    edit '.fail.late = true'; WARN="There is still no decision about a revert: $WHY."
  fi
  edit --arg d "$DEC" --arg c "$FC" --arg i "$AID" '.decision = $d | if $d == "off" then . else .alerts = ([.alerts[]? | select(.id != $i)] + [{id:$i, check:$c}] | .[-20:]) end'
  put failed || return 0
  dr_log "${SHA:0:8} FAILED: $FR — decision $DEC"
  [ -z "$WARN" ] || dr_alert warn "$AID" "LIVE CHECK FAILED: production serves ${SHA:0:8} and $FR. $WARN"
}

if [ -n "$P" ]; then ( watch_one "$P" ); exit 0; fi

# project-loop-ok: each box checks only its own projects, `parallel` at a time and each under its own lock; pl_dispatch starts every fleet project and does not filter by owning box.
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$H/bin/lib/deployment.sh}" 2>/dev/null || true
# shellcheck source=bin/lib/hub-box.sh
. "$H/bin/lib/hub-box.sh" 2>/dev/null || { dr_log "bin/lib/hub-box.sh did not load — nothing checked"; exit 0; }
ME=$(local_box_name); [ -n "$ME" ] || ME=$(hostname 2>/dev/null)
MAX=$(dr_knob parallel); [ "$MAX" -ge 1 ] || MAX=1
while IFS= read -r p; do
  [[ "$p" =~ ^[A-Za-z0-9_.-]+$ ]] && b=$("$H/bin/box-for.sh" "$p" 2>/dev/null) || continue
  [ "$b" = "$ME" ] || { [ "$b" = local ] && is_hub_box "$ME"; } || continue
  while [ "$(jobs -rp | grep -c .)" -ge "$MAX" ]; do wait -n; done
  ( watch_one "$p" ) </dev/null &
done < <("$H/bin/fleet-conf.sh" --projects 2>/dev/null)
wait
exit 0
