#!/bin/bash
# bin/lib/deploy-revert.sh — decide on, and open, the revert of a bad deploy
# (BH-11925). Sourced, never executed; it defines dr_* functions only.
#
# TWO CALLERS. bin/deploy-train.sh, when production never served the batch, and
# bin/deploy-watch.sh, when production serves it and a live check fails (BH-12016).
# Both open at most one revert, through drg_gate (bin/lib/deploy-rollback-guard.sh).
# bin/deploy-stop.sh ends a stop. The watch sets three more globals; empty is
# the train:
#   DR_BY     the `by` field of a deploy_revert row (train)
#   DR_LANE   the lane of an alert and of the PR trailer (deploy-train)
#   DR_CHECK  the check that failed: smoke | signin. In the row as `check`.
#
# THE MODE. Settings row deploy_watch.mode.<project>, then deploy_watch.mode:
#   off      nothing but a log line
#   observe  one `deploy_revert` ledger row, one log line, one warn alert. No
#            branch, PR, label, ticket call, pause or stop.
#   act      the revert PR. An act ROW counts only when dr_act_ready says so:
#            the coverage row (ledger deploy_watch/<project>) shows a live check
#            and a signed-in check that worked, and the drill row
#            (revert_drill/fleet) is green and not old. If not, the mode is
#            observe and the log names the missing part. bin/deploy-watch.sh
#            writes the first row, bin/deploy-revert-drill.sh the second.
# No row is the caller's fallback (the train: act, as before this ticket). An
# outage or a bad value is observe, never act.
#
# THE DATABASE IS NEVER REVERTED. A batch with a migration that is not proven
# additive opens no PR: dr_stop stops the deploys of that one project. In every
# other revert the migration files stay as they are on main.
#
# Inputs are the caller's globals, as for drg_gate: PROJECT SLUG TARGET SHAS
# (one full sha per line, oldest first) REPO_DIR LOG. Ledger kinds written:
#   deploy_revert/<project>@<sha>  observed | opened | stopped; and by the watch
#                                  opening | waiting | conflict | cap | stale
# THE REVIEW REQUEST. Only the hub has the lead token. A box that cannot send it
# writes review=hub in its `opened` row and rings the hub (dr_opened_put);
# bin/deploy-revert-review.sh sends it there.
#   deploy_stop/<project>          stopped | cleared
# Clock seam: DEPLOY_ROLLBACK_NOW (epoch seconds), as for drg_gate.
# gh-rest: no-graphql
# gh-identity: app-token
if [ -n "${DR_LIB:-}" ]; then return 0 2>/dev/null; fi
DR_LIB=1
_DR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# _dr_load <function> <lib file> — source a sibling lib once, and never over a
# function that is there already.
_dr_load() { [ "$(type -t "$1")" = function ] || . "$_DR_DIR/$2" 2>/dev/null; [ "$(type -t "$1")" = function ]; }
_dr_root() { printf '%s' "${HARNESS:-${H:-}}"; }
_dr_bin() { # _dr_bin <script> — the harness copy, else the one beside this lib
  local r; r=$(_dr_root)
  if [ -n "$r" ] && [ -x "$r/bin/$1" ]; then printf '%s' "$r/bin/$1"; else printf '%s' "$_DR_DIR/../$1"; fi
}
dr_now() { case "${DEPLOY_ROLLBACK_NOW:-}" in ''|*[!0-9]*) date -u +%s ;; *) printf '%s\n' "$DEPLOY_ROLLBACK_NOW" ;; esac; }
dr_log() { [ -n "${LOG:-}" ] && echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') [${PROJECT:-?}] $*" >> "$LOG"; return 0; }
dr_alert() { # dr_alert <warn|critical> <id> <text> — one condition, one alert
  local r; r=$(_dr_root); [ -n "$r" ] && [ -x "$r/bin/lane-alert.sh" ] || { dr_log "alert not sent (no lane-alert.sh): $3"; return 0; }
  "$r/bin/lane-alert.sh" --severity "$1" --id "$2" "${DR_LANE:-deploy-train}" "[$PROJECT] $3" >/dev/null 2>&1 || dr_log "alert failed: $3"
}

# dr_knob <name> — settings row deploy_watch.<name>. The numbers here are the
# documented fallbacks; the seed files bh-11925-deploy-revert-knobs.sql and
# bh-12016-deploy-watch-knobs.sql have the same.
dr_knob() {
  local def v rc=2
  case "$1" in
    drill_max_age_d) def=40 ;; stop_ttl_s) def=604800 ;; verified_rows) def=1000 ;;
    window_min) def=30 ;; recheck_wait_s) def=30 ;; batch_max) def=20 ;; signin_wait_s) def=20 ;; signin_timeout_s) def=180 ;;
    version_timeout_s) def=15 ;; claim_stale_s) def=1800 ;; parallel) def=4 ;; review_rows) def=200 ;;
    *) return 1 ;;
  esac
  if [ "$(type -t setting_get)" = function ]; then v=$(setting_get "deploy_watch.$1" 2>/dev/null); rc=$?; fi
  if [ "$rc" = 0 ]; then
    case "$v" in ''|*[!0-9]*|??????????*) dr_log "bad value '$v' for deploy_watch.$1 — using $def" ;; *) def=$((10#$v)) ;; esac
  fi
  printf '%s' "$def"
}

# dr_mode <project> <no-row fallback> — sets DR_MODE (off|observe|act) and
# DR_MODE_SRC (row | none | unread | bad).
dr_mode() {
  local p k v rc; p=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  DR_MODE=observe; DR_MODE_SRC=unread
  [ "$(type -t setting_get)" = function ] || return 0
  for k in "deploy_watch.mode.$p" deploy_watch.mode; do
    v=$(setting_get "$k" 2>/dev/null); rc=$?
    case "$rc" in
      0) case "$v" in
           off|observe|act) DR_MODE=$v; DR_MODE_SRC=row ;;
           *) DR_MODE_SRC=bad; dr_log "bad value '$v' for $k — observe" ;;
         esac
         return 0 ;;
      2) ;;
      *) dr_log "$k did not answer — observe"; return 0 ;;
    esac
  done
  DR_MODE=$2; DR_MODE_SRC=none
}

# _dr_row <kind> <key> — sets DR_ST and DR_DET (the detail as one JSON object).
# rc 0 a row | 2 no row | 1 no answer. An unreadable detail is {}.
_dr_row() {
  local r rc=0; DR_ST=; DR_DET='{}'
  [ "$(type -t job_ledger_row)" = function ] || return 1
  r=$(job_ledger_row "$1" "$2" 2>/dev/null) || rc=$?
  case "$rc" in 0) ;; 2) return 2 ;; *) return 1 ;; esac
  DR_ST=$(jq -r '.status // empty' <<<"$r" 2>/dev/null)
  DR_DET=$(jq -c '(.detail // {}) | if type == "string" then (try fromjson catch {}) else . end | if type == "object" then . else {} end' <<<"$r" 2>/dev/null)
  [ -n "$DR_DET" ] || DR_DET='{}'
  [ -n "$DR_ST" ] || return 1
}

# DR_WORKED_JQ, DR_COMPLETE_JQ — did one check of a deploy_watch detail work, and
# is the detail a complete coverage row? A check that fails now (state failing)
# has worked before when it has an ok_at.
DR_WORKED_JQ='def worked: (.state == "ok" or .state == "failing") and ((.ok_at // 0) > 0);'
DR_COMPLETE_JQ="$DR_WORKED_JQ"'
  (.checks.smoke // {} | worked) and (.checks.signin // {} | worked)'

# dr_live_exempt <project> — rc 0 when a merge of this project puts nothing on a
# production site by itself: no site, deploy.<project>.kind = none, or a hand
# release. Those projects have no live check. The caller loads deploy-kind.sh and
# release-model.sh.
dr_live_exempt() {
  local u; u=$("$(_dr_bin fleet-conf.sh)" "$1" prod 2>/dev/null)
  case "$u" in https://*|http://*) ;; *) return 0 ;; esac
  [ "$(deploy_kind "$1" 2>/dev/null)" = none ] || release_is_staging "$1"
}

# dr_act_ready <project> — rc 0 when an act row may act. Else DR_NOT_READY.
dr_act_ready() {
  local rc=0 at max; DR_NOT_READY=
  _dr_row deploy_watch "$1" || rc=$?
  case "$rc" in 0) ;; 2) DR_NOT_READY="this project has no coverage row"; return 1 ;; *) DR_NOT_READY="the coverage row did not answer"; return 1 ;; esac
  jq -e "$DR_COMPLETE_JQ" <<<"$DR_DET" >/dev/null 2>&1 \
    || { DR_NOT_READY="the coverage row is not complete (smoke $(jq -r '.checks.smoke.state // "missing"' <<<"$DR_DET"), signin $(jq -r '.checks.signin.state // "missing"' <<<"$DR_DET"))"; return 1; }
  rc=0; _dr_row revert_drill fleet || rc=$?
  case "$rc" in 0) ;; 2) DR_NOT_READY="the revert drill never ran"; return 1 ;; *) DR_NOT_READY="the revert drill row did not answer"; return 1 ;; esac
  [ "$DR_ST" = green ] || { DR_NOT_READY="the last revert drill is $DR_ST"; return 1; }
  at=$(jq -r '.at // empty' <<<"$DR_DET" 2>/dev/null); max=$(dr_knob drill_max_age_d)
  case "$at" in ''|*[!0-9]*) DR_NOT_READY="the revert drill row has no time"; return 1 ;; esac
  [ $(( $(dr_now) - at )) -le $(( max * 86400 )) ] || { DR_NOT_READY="the last green revert drill is older than $max days"; return 1; }
}

# dr_effective_mode <project> <no-row fallback> — dr_mode, then the readiness of
# an act row.
dr_effective_mode() {
  dr_mode "$1" "$2"
  if [ "$DR_MODE" = act ] && [ "$DR_MODE_SRC" = row ] && ! dr_act_ready "$1"; then
    DR_MODE=observe; dr_log "mode act is not ready: $DR_NOT_READY — observe"
  fi
}

# _dr_inert <path> — a file that cannot change what production does. A lock
# file, a generated file and a vendored file can, so they are not in this list
# although bin/size-scope.sh leaves them out of a review's size.
_dr_inert() {
  case "$1" in
    tests/*|test/*|e2e/*|docs/*|tasks/*|*/tests/*|*/test/*|*/__tests__/*|*/__mocks__/*|*/__snapshots__/*|*/fixtures/*|*/testdata/*|.harness/specs/*) return 0 ;;
    *.test.*|*.spec.*|*_test.*|*Test.java|*.md|*.mdx|*.snap) return 0 ;;
  esac
  return 1
}
# _dr_runtime <sha> — rc 0 when that merge changes a runtime file; rc 1 when it
# does not; rc 2 when the diff cannot be read.
_dr_runtime() {
  local files f
  files=$(git -C "$REPO_DIR" diff --name-only --no-renames "$1^1" "$1" 2>/dev/null) || return 2
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    "$(_dr_bin size-scope.sh)" --is-product "$f" 2>/dev/null && return 0
    _dr_inert "$f" || return 0
  done <<<"$files"
  return 1
}

# _dr_qa_failed — the merges of the batch that the post-merge QA of this box says
# FAIL for, in batch order. Its file has one line per run: `<date> <time> <build
# key> <sha8> <verdict>`; the last line of a merge counts. DR_QA_DONE names
# another file: the revert drill gives the QA list of its scratch box.
_dr_qa_failed() {
  local bad; bad=$(awk '{v[$4]=$5} END{for (s in v) if (v[s] == "FAIL") print s}' "${DR_QA_DONE:-$(_dr_root)/state/postmerge-qa-done.txt}" 2>/dev/null)
  [ -n "$bad" ] || return 1
  awk 'NR==FNR {bad[$1]; next} substr($1,1,8) in bad' <(printf '%s\n' "$bad") <(printf '%s\n' "$1")
}

# dr_pick — the smallest set of merges that explains the failure. Prints
# `<rule> <sha>...`, the shas in the order of SHAS. First rule that matches:
#   single        the batch has one merge
#   qa-fail       the SIGN-IN check failed and the post-merge QA says FAIL for
#                 some merges, but not for all of them
#   only-runtime  exactly one merge changes a runtime file
#   batch         everything else, and a diff that cannot be read
dr_pick() {
  local all n pick="" s c rc; all=$(grep . <<<"$SHAS"); n=$(grep -c . <<<"$all")
  if [ "$n" = 1 ]; then printf 'single %s\n' "$all"; return 0; fi
  if [ "${DR_CHECK:-}" = signin ]; then
    pick=$(_dr_qa_failed "$all"); c=$(grep -c . <<<"$pick")
    if [ "$c" -gt 0 ] && [ "$c" -lt "$n" ]; then echo "qa-fail $(tr '\n' ' ' <<<"$pick" | sed 's/ *$//')"; return 0; fi
    pick=""
  fi
  c=0
  while read -r s; do
    rc=0; _dr_runtime "$s" || rc=$?
    case "$rc" in 0) pick=$s; c=$((c+1)) ;; 1) ;; *) c=99 ;; esac
  done <<<"$all"
  if [ "$c" = 1 ]; then echo "only-runtime $pick"; return 0; fi
  echo "batch $(tr '\n' ' ' <<<"$all" | sed 's/ *$//')"
}

# dr_last_verified — the newest commit that a train proved production served and
# that TARGET contains, from the `verified` deploy rows. rc 1 = none is known.
dr_last_verified() {
  local r s
  [ "$(type -t _jobs_req)" = function ] || return 1
  r=$(_jobs_req GET "/api/ledger?kind=deploy&status=verified&limit=$(dr_knob verified_rows)" 2>/dev/null) || return 1
  # A staging deploy says nothing about what production served.
  r=$(jq -r --arg p "$SLUG@" '.ledgers[]? | select(.key | startswith($p))
    | select((.detail // "" | if type == "string" then (try fromjson catch {}) else . end | .target?) != "staging")
    | .key[($p | length):]' <<<"$r" 2>/dev/null) || return 1
  while read -r s; do
    [ -n "$s" ] && git -C "$REPO_DIR" merge-base --is-ancestor "$s" "$TARGET" 2>/dev/null || continue
    git -C "$REPO_DIR" rev-parse -q --verify "$s^{commit}" 2>/dev/null; return
  done <<<"$r"
  return 1
}

# dr_batch_base <sha production serves, or empty> — the commit that the migration
# check starts from: what production serves, or the last verified deploy when
# that is unknown or is not in TARGET. Then it goes back until every merge of
# the batch is after it, because a revert can take back each of them and the
# queue order is not the git order. rc 1 = unknown, which is never "no migration".
dr_batch_base() {
  local base s p at=()
  if [ -n "${1:-}" ] && git -C "$REPO_DIR" merge-base --is-ancestor "$1" "$TARGET" 2>/dev/null; then base=$1
  else base=$(dr_last_verified) || return 1; fi
  while read -r s; do
    # A sha that git does not have cannot be reverted, so it moves no base.
    [ -n "$s" ] && p=$(git -C "$REPO_DIR" rev-parse -q --verify "$s^1" 2>/dev/null) && at+=("$p")
  done <<<"$SHAS"
  git -C "$REPO_DIR" merge-base --octopus "$base" ${at[@]+"${at[@]}"} 2>/dev/null
}

# _dr_tolerated <statement> — rc 0 when code from BEFORE this statement still works
# after it. bin/check-migration-appliable.sh answers another question (can the
# endpoint apply it), so its yes is not enough: it takes a type change, a new
# unique rule and a REVOKE. A list of what is safe; everything else is not.
_dr_tolerated() {
  local u re="^ALTER TABLE (IF EXISTS )?(ONLY )?[^ ]+ "
  # Literals go first: a word inside a string is not SQL.
  u=$(sed -E "s/'([^']|'')*'/<s>/g" <<<"$1" | tr '[:lower:]' '[:upper:]')
  case "$u" in *"'"*) return 1 ;; esac
  [[ "$u" =~ ^CREATE\ TABLE\ (IF\ NOT\ EXISTS\ )?[^\ \(]+\ ?\( ]] && return 0
  [[ "$u" =~ ^CREATE\ INDEX\  ]] && return 0
  [[ "$u" =~ ^ALTER\ TYPE\ [^\ ]+\ ADD\ VALUE\  ]] && return 0
  [[ "$u" =~ ^PRAGMA\ TABLE_INFO ]] && return 0   # a read, in a .ts script
  [[ "$u" =~ ${re}ENABLE\ ROW\ LEVEL\ SECURITY$ ]] && return 0
  [[ "$u" =~ ${re}ADD\ COLUMN\  ]] || return 1
  # Old code does not write the new column, so an insert without it must pass.
  re='[ )](UNIQUE|PRIMARY KEY|CHECK|GENERATED)([ (]|$)'; [[ "$u" =~ $re ]] && return 1
  re='[ )]NOT NULL( |$)'; [[ "$u" =~ $re ]] || return 0
  re='[ )]DEFAULT \(?NULL'; [[ "$u" =~ $re ]] && return 1
  re='[ )]DEFAULT[ (]'; [[ "$u" =~ $re ]]
}

# _dr_statements <file> — one statement per line, read as the classifier reads it.
_dr_statements() {
  case "$1" in
    *.ts) _dr_load mtd_extract migrate-ts-ddl.sh && mtd_extract "$1" ;;
    *) _dr_load _cc_statements contract-change.sh && [ -r "$1" ] || return 1
       _cc_statements "$1" || true ;; # rc 1 is a file with comments only
  esac
}

# dr_migration <base> <sha> — prints none | additive | non-additive | unproven for
# the migration files that <base>..<sha> changes. additive = the endpoint can
# apply every statement AND the code from before them still works.
dr_migration() {
  local list st f d s stmts rc=0 sql=() schema=no
  _dr_load migration_files_between migration-files.sh || { echo unproven; return 0; }
  list=$(migration_files_between "$1" "$2" "$REPO_DIR") || { echo unproven; return 0; }
  [ -n "$list" ] || { echo none; return 0; }
  while IFS=$'\t' read -r st f; do
    case "$f" in
      '"'*) echo unproven; return 0 ;; # git quotes a path it cannot print
      *.prisma) schema=yes ;;
      *.sql|*.ts) [ "$st" = A ] || { echo unproven; return 0; }; sql+=("$f") ;;
      *) ;; # a lock or a note in a migration folder
    esac
  done <<<"$list"
  if [ "${#sql[@]}" = 0 ]; then if [ "$schema" = yes ]; then echo unproven; else echo none; fi; return 0; fi
  d=$(mktemp -d "${TMPDIR:-/tmp}/dr-mig.XXXXXX") || { echo unproven; return 0; }
  for f in "${sql[@]}"; do
    mkdir -p "$d/$(dirname "$f")" && git -C "$REPO_DIR" show "$2:$f" > "$d/$f" 2>/dev/null || { rm -rf "$d"; echo unproven; return 0; }
  done
  "$(_dr_bin check-migration-appliable.sh)" "$PROJECT" "$d" "${sql[@]}" >/dev/null 2>&1 || rc=$?
  for f in "${sql[@]}"; do
    [ "$rc" = 0 ] || break
    stmts=$(_dr_statements "$d/$f") || { rc=2; break; }
    while IFS= read -r s; do
      [ -z "$s" ] || _dr_tolerated "$s" || { rc=1; break; }
    done <<<"$stmts"
  done
  rm -rf "$d"
  case "$rc" in 0) echo additive ;; 1) echo non-additive ;; *) echo unproven ;; esac
}
# dr_migration_why <verdict> — the words of a verdict that allows no revert.
dr_migration_why() {
  case "$1" in non-additive) echo "the batch has a migration that is non-additive" ;; *) echo "the migrations of the batch are unproven" ;; esac
}

# dr_row_put <status> <rule> <shas, space separated> <extra json> — the
# deploy_revert row of this project and target.
dr_row_put() {
  [ "$(type -t job_ledger_put)" = function ] || return 1
  job_ledger_put deploy_revert "$PROJECT@$TARGET" "$1" \
    "$(jq -nc --arg by "${DR_BY:-train}" --arg c "${DR_CHECK:-}" --arg r "$2" --arg s "$3" --arg b "${SHAS:-}" --argjson at "$(dr_now)" --argjson x "$4" \
      '{v:1, by:$by, rule:$r, shas:($s|split(" ")|map(select(length>0))|.[0:20]), batch:($b|split("\n")|map(select(length>0))|.[0:20]), at:$at} + (if $c == "" then {} else {check:$c} end) + $x')" >/dev/null 2>&1
}

# dr_opened_put <rule> <migration> <why> — the `opened` row of the PR that
# dr_open_pr made. The row comes before the ring: the hub reads it. With no row
# the hub never sends the request, so DR_NOTE then has the command for a person.
_DR_HUB_NOTE='; the hub sends the review request'
dr_opened_put() {
  dr_row_put opened "$1" "$(tr '\n' ' ' <<<"$DR_REVERTED")" \
    "$(jq -nc --argjson p "$DR_PR" --arg u "$DR_URL" --arg h "$DR_HEAD" --arg v "$DR_REVIEW" --arg n "$DR_NOTE" --arg m "$2" --arg w "$3" \
      '{pr:$p, url:$u, head:$h, review:$v, note:$n, migration:$m, why:$w, mode:"act"}')" || {
    DR_NOTE="${DR_NOTE/"$_DR_HUB_NOTE"/; review request failed, run on the hub: bin/harness-ctl.sh review $SLUG $DR_PR $DR_HEAD}"
    dr_log "the opened row of PR #$DR_PR was not written$DR_NOTE"; return 1; }
  [ "$DR_REVIEW" = hub ] || return 0
  _dr_load lcw_ring lead-chain-wake.sh && lcw_ring lead-land "$SLUG" "$DR_PR" "$DR_HEAD" \
    || dr_log "the hub was not rung for PR #$DR_PR — its next land run sends the review request"
  return 0
}

# dr_observe <migration> <what failed> — what act mode would do, once per
# target. rc 1 = the ledger did not answer, so nothing is said and the next run
# tries again.
dr_observe() {
  local rc=0 pick rule what s
  _dr_row deploy_revert "$PROJECT@$TARGET" || rc=$?
  case "$rc" in
    0) dr_log "target ${TARGET:0:8} already has a deploy_revert row ($DR_ST)"; return 0 ;;
    2) ;;
    *) dr_log "observe: the ledger did not answer — nothing written, tried again on the next run"; return 1 ;;
  esac
  pick=$(dr_pick); rule=${pick%% *}; pick=${pick#* }
  what="revert $(wc -w <<<"$pick") merge(s) by rule $rule: $(for s in $pick; do printf '%s ' "${s:0:8}"; done)"
  case "$1" in non-additive|unproven) what="stop the deploys of this project: $(dr_migration_why "$1")" ;; esac
  dr_row_put observed "$rule" "$pick" "$(jq -nc --arg m "$1" --arg w "$2" '{migration:$m, why:$w, mode:"observe"}')" \
    || { dr_log "observe: the observed row was not written — tried again on the next run"; return 1; }
  dr_log "WOULD REVERT (observe): $2. Act mode would $what"
  dr_alert warn "deploy-revert-$PROJECT-${TARGET:0:8}" "OBSERVE ONLY, nothing was changed: $2. Act mode would $what"
}

# dr_open_pr <picked shas> <headline> — cut rollback/<minute> from origin/main,
# revert the picked merges newest first, keep the migration files of main, push,
# open the PR in the hotfix lane and ask for its review. A picked subset that
# does not revert is tried one more time as the whole batch. Never a push to main.
# rc 0: DR_PR DR_URL DR_HEAD DR_REVERTED (one sha per line) DR_NOTE (what failed
#       after the PR was open; empty when nothing did) DR_REVIEW (sent | hub)
# rc 1: the revert does not apply; DR_NOTE is no | partial | empty | push
# rc 2: GitHub did not return a PR number; the next run may try again
dr_open_pr() {
  local want rb wt ok=no body title rc=1 try
  DR_PR=; DR_URL=; DR_HEAD=; DR_REVERTED=; DR_NOTE=; DR_REVIEW=
  _dr_load gi_git git-identity.sh || { DR_NOTE=no; dr_log "bin/lib/git-identity.sh did not load"; return 1; }
  # Keep the order of SHAS (oldest first), whatever order the caller picked in.
  want=$(grep -xF "$(tr ' ' '\n' <<<"$1" | grep .)" <<<"$SHAS")
  rb="rollback/$(date -u +%Y%m%d%H%M)"
  wt=$(mktemp -d "${TMPDIR:-/tmp}/dt-XXXXXX") || { DR_NOTE=no; return 1; }
  git -C "$REPO_DIR" worktree prune >/dev/null 2>&1
  if git -C "$REPO_DIR" worktree add -f --detach "$wt" origin/main >/dev/null 2>&1 && git -C "$wt" checkout -qB "$rb" 2>/dev/null; then
    for try in picked batch; do
      if [ "$try" = batch ]; then [ "$want" != "$(grep . <<<"$SHAS")" ] || break; want=$(grep . <<<"$SHAS"); dr_log "the picked merges do not revert cleanly — trying the whole batch one time"; fi
      ok=yes; _dr_revert_all "$wt" "$want" || ok=$DR_NOTE
      [ "$ok" = yes ] && break
      git -C "$wt" revert --abort >/dev/null 2>&1; git -C "$wt" reset -q --hard origin/main
    done
  fi
  if [ "$ok" = yes ] && ! git -C "$wt" push -q origin "$rb" 2>/dev/null; then ok=push; fi
  if [ "$ok" = yes ]; then
    DR_HEAD=$(git -C "$wt" rev-parse HEAD); DR_REVERTED=$want
    title="Rollback: revert failed deploy batch ($(date -u '+%b %d %H:%M'))"
    body="$2

Reverted: $(tr '\n' ' ' <<<"$want")
Rollback-Target: $TARGET

The code goes back. The migration files stay as they are on main, and the database is not changed.

🤖 Generated with [Claude Code](https://claude.com/claude-code)"
    [ "$(type -t gh_auth_for)" = function ] && { gh_auth_for "$SLUG" || true; }
    # >>> pr trailers (BH-3987)
    # The lane opened it. The body goes through a file so the block can be
    # applied; with no file, the same create reads the plain body from stdin.
    local bf="$wt.prbody"
    { printf '%s\n' "$body" > "$bf"; } 2>/dev/null || { rm -f "$bf"; bf=""; }
    _dr_load pr_trailers_apply pr-trailers.sh || true
    if [ -n "$bf" ] && command -v pr_trailers_apply >/dev/null 2>&1; then
      pr_trailers_apply "$bf" "lane:${DR_LANE:-deploy-train}" none || dr_log "pr trailers: could not write $bf — PR opened without trailers"
    elif [ -z "$bf" ]; then dr_log "pr trailers: could not write $wt.prbody — PR opened without trailers"; fi
    DR_URL=$(cd "$wt" && gh pr create -R "$SLUG" -B main -H "$rb" -t "$title" --body-file "${bf:--}" <<<"$body" 2>/dev/null)  # gh-guard-allow: a write, moved here from deploy-train.sh; no decision reads GraphQL, and no PR number is rc 2
    [ -z "$bf" ] || rm -f "$bf"
    # <<< pr trailers
    DR_PR=$(grep -oE '[0-9]+$' <<<"$DR_URL")
    if [ -n "$DR_PR" ]; then rc=0; _dr_hotfix_lane; else rc=2; DR_NOTE="GitHub returned no PR number"; fi
  else
    DR_NOTE=$ok
  fi
  git -C "$REPO_DIR" worktree remove -f "$wt" >/dev/null 2>&1; rm -rf "$wt"
  return "$rc"
}

# _dr_revert_all <worktree> <shas, oldest first> — rc 1 with DR_NOTE on a conflict
# or on a result that changes nothing.
_dr_revert_all() {
  local wt="$1" s m files; DR_NOTE=
  while read -r s; do
    # A true merge commit needs its mainline: without -m 1 git refuses it.
    m=(); git -C "$wt" rev-parse -q --verify "$s^2" >/dev/null 2>&1 && m=(-m 1)
    gi_git -C "$wt" revert --no-edit ${m[@]+"${m[@]}"} "$s" >/dev/null 2>&1 || { DR_NOTE=partial; return 1; }
  done <<<"$(tac <<<"$2")"
  # An unreadable list is a failed revert: a migration file must not go back unseen.
  _dr_load migration_files_between migration-files.sh \
    && files=$(migration_files_between origin/main HEAD "$wt") || { DR_NOTE=partial; return 1; }
  if [ -n "$files" ]; then
    while IFS= read -r s; do
      # A path that main does not have was brought back by the revert.
      git -C "$wt" checkout -q origin/main -- "$s" 2>/dev/null || git -C "$wt" rm -q -- "$s" >/dev/null 2>&1
    done <<<"$(cut -f2 <<<"$files")"
    gi_git -C "$wt" commit -q --amend --no-edit --allow-empty >/dev/null 2>&1 || { DR_NOTE=partial; return 1; }
  fi
  git -C "$wt" diff --quiet origin/main HEAD 2>/dev/null && { DR_NOTE=empty; return 1; }
  return 0
}

# _dr_hotfix_lane — the labels that put the PR in the hotfix lane, and the one
# review request its head-bound approval waits for (as _mrb_finish does). A box
# without the lead token leaves the request to the hub (DR_REVIEW=hub).
_dr_hotfix_lane() {
  local h; h=$(_dr_root)
  _dr_load main_red_label_resolve main-red-label.sh && _dr_load hotfix_label hotfix-lib.sh && _dr_load gh_rest gh-rest.sh \
    && hotfix_labels_add "$SLUG" "$DR_PR" "$(main_red_label_resolve "$h")" "$(hotfix_label "$h")" 2>/dev/null || DR_NOTE="; label failed"
  DR_REVIEW=sent
  [ -n "$h" ] && "$h/bin/lead-verdict.sh" request "$SLUG" "$DR_PR" "$DR_HEAD" >/dev/null 2>&1 || { DR_REVIEW=hub; DR_NOTE="$DR_NOTE$_DR_HUB_NOTE"; }
  [ -z "$DR_NOTE" ] || dr_log "revert PR #$DR_PR is open$DR_NOTE"
}

# dr_reverted_known — the shas of the rollback PR this target already has, one
# per line, from the deploy_train_rollback row. rc 1 = not readable. Only an
# `opened` row counts: the sweep (drg_sweep) writes the batch of ITS run into the
# row of the PR it closes, and that is not what the PR reverted.
dr_reverted_known() {
  local s; _dr_row deploy_train_rollback "$PROJECT@$TARGET" && [ "$DR_ST" = opened ] || return 1
  s=$(jq -r '.reverted[]? // empty' <<<"$DR_DET" 2>/dev/null); [ -n "$s" ] || return 1
  printf '%s\n' "$s"
}

# ── the deploy stop ──────────────────────────────────────────────────────────
# state/deploy-stop/<project> is this box's copy of the deploy_stop row. It
# decides only when the ledger does not answer.
_dr_mark() { printf '%s/state/deploy-stop/%s' "$(_dr_root)" "$1"; }

# dr_stopped <project> — rc 0 = stopped; DR_STOP_WHY says why.
dr_stopped() {
  local rc=0 mk; mk=$(_dr_mark "$1"); DR_STOP_WHY=
  _dr_row deploy_stop "$1" || rc=$?
  if [ "$rc" = 0 ]; then
    if [ "$DR_ST" = cleared ]; then rm -f "$mk"; return 1; fi
    DR_STOP_WHY=$(jq -r '.reason // "no reason"' <<<"$DR_DET"); return 0
  fi
  [ -e "$mk" ] || return 1
  DR_STOP_WHY="$(cat "$mk" 2>/dev/null) (local marker: the ledger row $([ "$rc" = 2 ] && echo 'is absent' || echo 'did not answer'))"
}

# _dr_pause_id <project> — sets DR_PAUSE_ID and DR_PAUSE_ACTOR of the live merges
# pause of that project (empty: none). rc 1 = no answer.
_dr_pause_id() {
  local r; DR_PAUSE_ID=; DR_PAUSE_ACTOR=
  [ "$(type -t _jobs_req)" = function ] || return 1
  r=$(_jobs_req GET "/api/pauses?active=1&scope=$1" 2>/dev/null) || return 1
  jq -e '.pauses | type == "array"' <<<"$r" >/dev/null 2>&1 || return 1
  read -r DR_PAUSE_ID DR_PAUSE_ACTOR <<<"$(jq -r --arg p "$1" '[.pauses[] | select(.scope == $p and .what == "merges" and .ended_at == null)][0] // empty | "\(.id) \(.actor)"' <<<"$r")"
}

# dr_stop <project> <sha> <reason> — stop the deploys of one project: the ledger
# row, the marker, the merges pause (most projects deploy on the push itself),
# then ONE critical alert. A stop that is there, or that a person cleared for
# this same sha, is left alone. rc 1 = nothing could record the stop.
dr_stop() {
  local p="$1" sha="$2" why="$3" rc=0 mk note="Merges are paused too." ttl; mk=$(_dr_mark "$p")
  _dr_row deploy_stop "$p" || rc=$?
  if [ "$rc" = 0 ] && [ "$DR_ST" = stopped ]; then dr_log "deploy stop: already on"; return 0; fi
  if [ "$rc" = 0 ] && [ "$(jq -r '.sha // empty' <<<"$DR_DET")" = "$sha" ]; then dr_log "deploy stop: cleared by a person for ${sha:0:8} — left off"; return 0; fi
  ttl=$(dr_knob stop_ttl_s); rc=0
  job_ledger_put deploy_stop "$p" stopped "$(jq -nc --arg s "$sha" --arg r "$why" --argjson at "$(dr_now)" '{v:1, sha:$s, reason:$r, at:$at}')" >/dev/null 2>&1 || rc=1
  { mkdir -p "${mk%/*}" && printf '%s\n' "$why" > "$mk"; } 2>/dev/null || { [ "$rc" = 0 ] || { dr_log "deploy stop: no row and no marker could be written"; return 1; }; }
  if ! _dr_pause_id "$p"; then note="The pause list did not answer: merges are NOT paused, and a push still deploys."
  elif [ -n "$DR_PAUSE_ID" ]; then note="Merges were already paused by $DR_PAUSE_ACTOR."
  else
    _jobs_req PUT /api/pauses "$(jq -nc --arg p "$p" --arg r "deploy stop: $why" --argjson t "$ttl" '{scope:$p, what:"merges", reason:$r, actor:"deploy-stop", ttl_s:$t}')" >/dev/null 2>&1 \
      || note="The pause was refused: merges are NOT paused, and a push still deploys."
  fi
  [ "$rc" = 0 ] || note="$note The ledger row was not written: only this box holds the stop."
  dr_log "DEPLOY STOP at ${sha:0:8}: $why. $note"
  dr_alert critical "deploy-stop-$p" "DEPLOY STOP: production fails at ${sha:0:8} and the revert is not safe: $why. No revert was opened. $note The pause also holds the PR with the fix. Write the fix, then run: bin/deploy-stop.sh clear $p \"<reason>\""
}

# dr_clear_stop <project> <reason> — end the stop and the pause it made. A stop
# that only the marker holds (its row was never written) ends the same way.
dr_clear_stop() {
  local p="$1" rc=0 sha n=""; _dr_row deploy_stop "$p" || rc=$?
  case "$rc" in
    0) ;;
    2) [ -e "$(_dr_mark "$p")" ] || { echo "$p has no deploy stop"; return 0; } ;;
    *) echo "the ledger did not answer — nothing was changed" >&2; return 1 ;;
  esac
  sha=$(jq -r '.sha // empty' <<<"$DR_DET")
  job_ledger_put deploy_stop "$p" cleared "$(jq -nc --arg s "$sha" --arg r "$2" --argjson at "$(dr_now)" '{v:1, sha:$s, reason:$r, at:$at}')" >/dev/null 2>&1 \
    || { echo "the ledger did not take the row — the stop is still on" >&2; return 1; }
  rm -f "$(_dr_mark "$p")"
  if ! _dr_pause_id "$p"; then n=" The pause list did not answer: check the merges pause in the console."
  elif [ "$DR_PAUSE_ACTOR" = deploy-stop ]; then _jobs_req POST "/api/pauses/$DR_PAUSE_ID/end" >/dev/null 2>&1 || n=" The merges pause did not end: end it in the console."
  elif [ -n "$DR_PAUSE_ID" ]; then n=" The merges pause of $DR_PAUSE_ACTOR stays."; fi
  dr_log "deploy stop cleared: $2.$n"
  echo "$p: deploy stop cleared.$n"
}
