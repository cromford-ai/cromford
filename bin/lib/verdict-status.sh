#!/bin/bash
# bin/lib/verdict-status.sh — BH-3348: publish the `lead-verdict` GitHub commit
# status on the exact sha a verdict binds to. Sourced, never executed.
#
# WHY. Mergify merged #3307 at 4f4b3f914 while the only lead verdict on it
# (#176) bound af9842fb1, a commit that never reached GitHub: nothing in
# .mergify.yml asked for a verdict, so anyone who added `merge-queue` and
# posted `@Mergifyio queue` landed a head no review covered. The cromford
# conf now makes both queues' queue_conditions require `check-success=lead-verdict`
# (config/mergify/repos/cromford.conf, `status_check=`), and this is the
# one writer of that status. A commit status is keyed by (repo, sha, context),
# so a push leaves the new head with none: the gate is head-bound by
# construction.
#
# TWO PUBLISHERS, both of which already hold a head-bound verdict:
#   bin/lead-verdict.sh post   (lead|human rows) success on MERGE /
#                              MERGE-WITH-NOTES, failure on BLOCK
#   mc_enqueue_mergify         (bin/lib/mc/queue.sh) success on the head the
#                              conductor is about to enqueue, after its own
#                              head-bound jobs-ledger verdict
#
# vs_publish <owner/repo> <sha> <success|failure|pending> <description> [<https target url>]
#   pending (BH-8476): bin/lead-verdict.sh retract, when no row stands on the
#   sha any more or the one left is withheld for a human verdict. Mergify needs
#   success, so pending holds the head as failure does, without a verdict.
#   rc 0  GitHub answered 2xx (201): the status is on that sha.
#   rc 1  anything else; ONE stderr line names GH_REST_STATUS / GH_REST_REASON,
#         the token kind (token=app|pat|gh-auth|other, never the value) and
#         GitHub's message (GH_REST_MESSAGE) when it sent one (BH-8848).
#   rc 2  a bad argument (slug, 40-hex sha, state); nothing is sent.
# The description is cut to 140 characters (GitHub's limit), never refused. A
# target url that is not https:// is dropped. The identity is the App token
# when this box mints one (gh_auth_for), else the caller's own gh auth (the
# lead's Mac); the token lives only for this call and is never printed.
# BH-8848: on a box that mints (gh_auth_armed), the POST goes ONLY on an App
# installation token (ghs_*). gh-token.sh prints the PAT when a mint fails, so
# a token that is not ghs_* is a failed mint: one re-mint, then ONE line
# `vs_publish: no App token for <slug>; ...`, rc 1 and no POST.
# A 403/429 that gh_rest classed rate-limit, with a Retry-After of 1..N seconds
# (N = VS_RETRY_AFTER_MAX_S, 0 = never), is sent once more after that wait.
#
# The context defaults to `lead-verdict` and LEAD_VERDICT_CONTEXT overrides it;
# vs_context prints the one in force, for the readers that must skip it
# (it is a status, not a check run: autoenqueue G4, the stuck-batch pass).
# BH-9039: the conductor publishes `harness-verdict` (vs_builder_context) for a
# builder-only clearance on every repo, and `lead-verdict` only after a lead or
# human MERGE row (lr_clear_context). cromford's queue accepts either
# (status_check_any=). vs_clear_row reads the clearance on a head by the same
# rule as the queue.
#
# BH-9287: WHICH APP WRITES THE STATUS. A lane-run machine's default App is the
# builders App, which has no "Commit statuses" permission, so every conductor
# publish there answered 403. A box that holds a STATUS App profile
# (<env dir>/github-app-status.env, written by fly/lane-run-entrypoint.sh from
# GH_APP_STATUS_ID + GH_APP_STATUS_PRIVATE_KEY) mints the status write from
# that profile (vs_status_profile, vs_status_profile_ready). Any other box,
# the hub included, mints as before, byte for byte.
# vs_mergify_names <owner/repo> <context> tells the conductor's alert whether
# the repo's .mergify.yml waits on the context at all (rc 0 yes, 1 no or no
# file, 75 unreadable); vs_app_name prints the slug of the App that mints
# here (GET /app, through bin/gh-token.sh --app-slug).
#
# After each 2xx publish, vs_publish calls _vs_after_success: when
# bin/lib/lead-stale-review.sh is loaded, a harness-verdict success also
# dismisses the lead lane's own CHANGES_REQUESTED reviews on older heads
# (lsr_after_publish). The rc, stdout, stderr and GH_REST_STATUS of
# vs_publish do not change.
#
# BH-11957: MERGE-VERDICT. A status name proves nothing about its writer, so
# GitHub itself requires `merge-verdict` from our App on main (the ruleset of
# bin/main-ruleset.sh). On a */cromford repo, vs_publish writes it after
# each 2xx publish of lead-verdict or harness-verdict (_vs_merge_verdict). It is
# `success` only when the queue's own rule passes on the statuses GitHub holds:
# one success and no failure of the two names. A head whose PR changes
# .github/** or .mergify.yml also needs a standing lead or human MERGE
# (_vs_lead_stands). A read that fails is repeated once in the same call
# (_vs_read, BH-12136); if it still fails, the post is `pending`, never
# `success`. vs_merge_sync works the status out again for one PR from the
# statuses AND the standing verdict row, and posts only a change: the merge
# conductor runs it over the open PRs (bin/merge-conductor.d/bh-12136-merge-verdict.sh).
#
# vs_lead_desc <verdict-row-json> <desc> (BH-5352) prefixes the description of a
# row a participant machine wrote (auth=participant) with `lead review by <name>: `.
#
# THE SPECIALIST LENSES (BH-11928). A `success` on lead-verdict or
# harness-verdict asks rs_ready (bin/lib/review-ready.sh) first, so every
# publisher has the one rule: in review.specialists_mode=enforce a head where a
# planned lens does not stand gets `pending` with the reason, and one stderr line
# says so (rc is that of the POST: 0 = the pending status is on the sha). An
# answer that cannot be read publishes nothing, rc 1, when the mode is known to be
# enforce; in shadow, off or an unknown mode it publishes and says so. No jobs client, no such
# route on the worker, or no lib beside this file publishes as before. Other
# contexts, failure and pending are never asked. The PR number, which a standing
# human MERGE is looked up by, is VS_PR, else the /pull/<n> of the target url.
#
# WHO MAY PUBLISH SUCCESS (BH-3683). Both publishers ask bin/lib/lead-authority.sh
# (la_decide) first, loaded below: on a repo with live lead_protected_paths rows,
# a PR touching a protected path, or a repo whose lane authority is revoked,
# needs a --source human verdict before success is published. A failure (BLOCK)
# is never asked. vs_publish itself does not decide; its callers do.
# gh-rest: no-graphql
command -v gh_rest >/dev/null 2>&1 || { [ -r "${BASH_SOURCE[0]%/*}/gh-rest.sh" ] && . "${BASH_SOURCE[0]%/*}/gh-rest.sh"; }
command -v gh_auth_for >/dev/null 2>&1 || { [ -r "${BASH_SOURCE[0]%/*}/gh-app-auth.sh" ] && . "${BASH_SOURCE[0]%/*}/gh-app-auth.sh"; }
command -v la_decide >/dev/null 2>&1 || { [ -r "${BASH_SOURCE[0]%/*}/lead-authority.sh" ] && . "${BASH_SOURCE[0]%/*}/lead-authority.sh"; }

vs_context() { printf '%s\n' "${LEAD_VERDICT_CONTEXT:-lead-verdict}"; }

# vs_builder_context (BH-9039) — the context a builder-only clearance publishes
#   (lr_clear_context, bin/lib/lead-required.sh). A contract name shared with
#   cromford's .mergify.yml (status_check_any=), so no env override.
vs_builder_context() { printf '%s\n' harness-verdict; }

# vs_merge_context (BH-11957) — the context the GitHub ruleset on main requires.
#   A contract name shared with config/github/main-ruleset.json: no env override.
vs_merge_context() { printf '%s\n' merge-verdict; }

# vs_clear_row <combined-status.json> (BH-9039) — the queue clearance on a
#   head, the same rule as cromford's queue_conditions
#   (`check-success~=^(lead-verdict|harness-verdict)$` plus a
#   `-check-failure=` veto per name). L = the vs_context status, B = the
#   vs_builder_context status. L failure or error: L (a lead BLOCK vetoes).
#   Else L success: L. Else B success: B. Else L when present, else B.
#   Prints `<state>\t<updated_at>\t<description>` of that status, or
#   `-\t-\t` when neither is present. rc 2 (nothing printed) when the body
#   has no statuses array or jq is missing: never read as "absent".
vs_clear_row() {
  command -v jq >/dev/null 2>&1 || return 2
  jq -er --arg l "$(vs_context)" --arg b "$(vs_builder_context)" '
    (.statuses | if type == "array" then . else error("statuses") end) as $s
    | ([$s[] | select(.context == $l)][0]) as $L
    | ([$s[] | select(.context == $b)][0]) as $B
    | (if $L != null and ($L.state == "failure" or $L.state == "error") then $L
       elif $L != null and $L.state == "success" then $L
       elif $B != null and $B.state == "success" then $B
       elif $L != null then $L
       else $B end) as $w
    | if $w == null then "-\t-\t"
      else "\($w.state // "?")\t\($w.updated_at // $w.created_at // "?")\t\(($w.description // "") | gsub("[\t\n]"; " "))" end' \
    "${1:-/nonexistent}" 2>/dev/null || return 2
}

# vs_status_profile (BH-9287) — the gh-token.sh App profile a status write
#   mints from on a box that holds it. A contract name shared with
#   fly/lane-run-entrypoint.sh, which writes env/github-app-status.env, so no
#   env override (the vs_builder_context precedent).
vs_status_profile() { printf '%s\n' status; }

# _vs_env_dir — the env dir gh-token.sh reads: harness_env_dir when it is
#   loaded, else <harness>/env (the gh_auth_armed rule). rc 1 and nothing
#   printed with no harness root.
_vs_env_dir() {
  local root="${_GHAA_H:-${HARNESS:-${H:-}}}"
  [ -n "$root" ] || return 1
  if declare -F harness_env_dir >/dev/null 2>&1; then harness_env_dir "$root"; else printf '%s\n' "$root/env"; fi
}

# vs_status_profile_ready (BH-9287) — rc 0 when this box holds the status
#   profile: <env dir>/github-app-<vs_status_profile>.env is readable. rc 1
#   with no harness root (the BH-2613 lib-root contract).
vs_status_profile_ready() {
  local d
  d=$(_vs_env_dir) && [ -n "$d" ] || return 1
  [ -r "$d/github-app-$(vs_status_profile).env" ]
}

# vs_app_name (BH-9287) — the slug of the App a status write mints from on
#   this box (GET /app on its JWT: bin/gh-token.sh [--app status] --app-slug).
#   rc 1 and nothing printed when the box does not mint or GitHub did not
#   answer: a name is never guessed.
vs_app_name() {
  local h="${_GHAA_H:-${HARNESS:-${H:-}}}" p="" out
  [ -n "$h" ] && [ -x "$h/bin/gh-token.sh" ] || return 1
  vs_status_profile_ready && p=$(vs_status_profile)
  out=$("$h/bin/gh-token.sh" ${p:+--app "$p"} --app-slug 2>/dev/null) || return 1
  out=$(head -n 1 <<<"$out")
  [[ $out =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
  printf '%s\n' "$out"
}

# vs_mergify_names <owner/repo> <context> (BH-9287) — does the repo's
#   .mergify.yml wait on <context>? rc 0 when a success condition
#   (check-success, check-success-or-neutral, status-success; `=` or `~=`) in
#   any section holds <context> as a whole token: bounded on both sides by a
#   character outside [A-Za-z0-9_-] or the end of the value. A comment line,
#   a trailing ` # ...` comment, a negated `-check-success=` and a
#   `check-failure` veto do not count. rc 1 = no such condition, or no
#   .mergify.yml (404). rc 75 = the file could not be read, or jq/base64 are
#   missing: the caller treats that as "names it", so an outage never hides
#   an alert. The read goes through gh_policy_read (the conductor's
#   per-repo `mergify` cache entry) when it is loaded, else gh_rest.
vs_mergify_names() {
  local slug="${1:-}" ctx="${2:-}" t rc=0 body b64 yml
  [ -n "$slug" ] && [ -n "$ctx" ] || return 75
  command -v jq >/dev/null 2>&1 && command -v base64 >/dev/null 2>&1 || return 75
  t=$(mktemp "${TMPDIR:-/tmp}/vs-mergify.XXXXXX") || return 75
  if command -v gh_policy_read >/dev/null 2>&1; then
    gh_policy_read "$slug" mergify "repos/$slug/contents/.mergify.yml" > "$t" || rc=$?
  elif command -v gh_rest >/dev/null 2>&1; then
    gh_rest GET "repos/$slug/contents/.mergify.yml" > "$t" || rc=$?
  else
    rc=75
  fi
  body=$(cat "$t" 2>/dev/null); rm -f "$t"
  case "$rc" in
    0) ;;
    44) return 1 ;;
    *) [ "${GH_REST_STATUS:-}" = 404 ] && return 1; return 75 ;;
  esac
  b64=$(jq -r '.content // empty' <<<"$body" 2>/dev/null) || return 75
  [ -n "$b64" ] || return 75
  yml=$(printf '%s' "$b64" | tr -d '\n\r ' | base64 -d 2>/dev/null) || yml=""
  [ -n "$yml" ] || yml="$b64"
  awk -v ctx="$ctx" -v q="'" '
    function tok(v,   s, i, a, b) {
      s = v
      while ((i = index(s, ctx)) > 0) {
        a = (i == 1) ? "" : substr(s, i - 1, 1)
        b = substr(s, i + length(ctx), 1)
        if (a !~ /[-A-Za-z0-9_]/ && b !~ /[-A-Za-z0-9_]/) return 1
        s = substr(s, i + 1)
      }
      return 0
    }
    /^[[:space:]]*#/ { next }
    {
      line = $0
      sub(/[[:space:]]+#.*$/, "", line)
      while (match(line, /(^|[^-A-Za-z0-9_])(check-success-or-neutral|check-success|status-success)[[:space:]]*~?=[[:space:]]*/)) {
        v = substr(line, RSTART + RLENGTH)
        line = v
        c = substr(v, 1, 1)
        if (c == "\"" || c == q) { v = substr(v, 2); i = index(v, c); if (i) v = substr(v, 1, i - 1) }
        else { sub(/["\047][[:space:]]*$/, "", v); sub(/[[:space:]]+$/, "", v) }
        if (v != "" && tok(v)) { found = 1; exit }
      }
    }
    END { exit found ? 0 : 1 }' <<<"$yml"
}

# vs_lead_desc <verdict-row-json> <desc> — BH-5352: the description for the
#   row the worker recorded. A row with auth=participant and a reviewer prints
#   `lead review by <reviewer>: <desc>`; any other row, unparseable JSON or no
#   jq prints <desc> as given. Always rc 0: the prefix is cosmetic, and refusing
#   to publish would hold a recorded MERGE.
vs_lead_desc() {
  local row="${1:-}" desc="${2:-}" who=""
  command -v jq >/dev/null 2>&1 \
    && who=$(printf '%s' "$row" | jq -r 'if (.auth? == "participant") and ((.reviewer? // "") | type == "string" and length > 0) then .reviewer else empty end' 2>/dev/null)
  if [ -n "$who" ]; then printf 'lead review by %s: %s\n' "$who" "$desc"; else printf '%s\n' "$desc"; fi
  return 0
}

# _vs_token_kind — the kind of the GH_TOKEN in force, from its prefix only.
_vs_token_kind() {
  case "${GH_TOKEN:-}" in
    '') echo gh-auth ;; ghs_*) echo app ;; ghp_*|github_pat_*) echo pat ;; *) echo other ;;
  esac
}

# _vs_sleep <seconds> — the retry wait; the seam a test overrides.
_vs_sleep() { sleep "$1"; }

# _vs_retry_max — VS_RETRY_AFTER_MAX_S, the longest Retry-After vs_publish
#   waits once, and the most the read repeats of one merge-verdict wait
#   together (_vs_read). Resolved through lib_env_apply verdict-status (the settings row
#   lib.verdict-status.vs_retry_after_max_s, catalog/lanes.d/_lib.verdict-status.json)
#   in a subshell, so the caller's env is untouched. 30 is the code fallback
#   for that row; a value that is not a whole number is 30.
_vs_retry_max() {
  local v lib="${BASH_SOURCE[0]%/*}"
  v=$(
    command -v lib_env_apply >/dev/null 2>&1 || { [ -r "$lib/lane-gate.sh" ] && . "$lib/lane-gate.sh" >/dev/null 2>&1; }
    command -v lib_env_apply >/dev/null 2>&1 && { lib_env_apply verdict-status >/dev/null 2>&1 || true; }
    printf '%s' "${VS_RETRY_AFTER_MAX_S:-}"
  )
  case "$v" in ''|*[!0-9]*) v=30 ;; esac
  echo $((10#$v))
}

# _vs_after_success <slug> <sha> <state> <ctx> <url> — the post-publish hook
#   (BH-10644): lsr_after_publish (bin/lib/lead-stale-review.sh) when it is
#   loaded. Runs only after a 2xx answer. Writes nothing to stdout or stderr,
#   keeps GH_REST_STATUS as the publish left it, and is always rc 0, so
#   vs_publish's rc and output are the same as without it.
_vs_after_success() {
  command -v lsr_after_publish >/dev/null 2>&1 || return 0
  local st="${GH_REST_STATUS:-}"
  lsr_after_publish "$@" >/dev/null 2>&1 || true
  GH_REST_STATUS="$st"
  return 0
}

# _vs_read <path> <out-file> <dir> (BH-12136) — one GET for merge-verdict, sent
#   once more when a second try can answer differently: a rate limit after its
#   own Retry-After; no answer, an empty one or a 5xx after 1 s. A 404, a 401,
#   any other 4xx, the quota reserve and a rate limit with no Retry-After are
#   not repeated. <dir>/left holds the seconds this call may still wait, filled
#   from _vs_retry_max on the first failure (a file: the readers run in
#   subshells). 0 = no repeat. rc and GH_REST_* are those of the last try.
_vs_read() {
  local rc=0 w=1 left
  GH_REASON=backstop gh_rest GET "$1" > "$2" || rc=$?
  [ "$rc" != 0 ] || return 0
  case "$rc:${GH_REST_REASON:-}:${GH_REST_STATUS:-000}" in
    44:*) return "$rc" ;;
    *:rate-limit:*) w="${GH_REST_QUOTA_RETRY_AFTER:-}" ;;
    *:network:*|*:timeout:*|*:empty:*|*:cache-miss:*) ;;
    *::4*) return "$rc" ;;
    *::*) ;;
    *) return "$rc" ;;
  esac
  case "$w" in ''|*[!0-9]*) return "$rc" ;; esac
  w=$((10#$w)); [ "$w" -ge 1 ] || w=1
  left=$(cat "$3/left" 2>/dev/null) && [ -n "$left" ] || left=$(_vs_retry_max)
  [ "$w" -le "$left" ] && echo $((left - w)) > "$3/left" || return "$rc"
  _vs_sleep "$w"
  rc=0
  GH_REASON=backstop gh_rest GET "$1" > "$2" || rc=$?
  return "$rc"
}

# _vs_merge_pr <slug> <sha> <url> <dir> — prints the PR number: from a target
#   url on this repo, else the one open PR on main whose head is <sha>. rc 1
#   when there is not exactly one, or the read failed.
_vs_merge_pr() {
  local re='^https://github\.com/([^/]+/[^/]+)/pull/([0-9]+)([/?#].*)?$'
  if [[ $3 =~ $re ]]; then
    [ "$(tr 'A-Z' 'a-z' <<<"${BASH_REMATCH[1]}")" = "$(tr 'A-Z' 'a-z' <<<"$1")" ] && { printf '%s\n' "${BASH_REMATCH[2]}"; return 0; }
  fi
  _vs_read "repos/$1/commits/$2/pulls?per_page=100" "$4/assoc" "$4" || return 1
  jq -er --arg h "$2" '[.[] | select(.state == "open" and .head.sha == $h and .base.ref == "main") | .number]
    | if length == 1 then .[0] else error("not one PR") end' "$4/assoc"
}

# _vs_merge_guarded <slug> <sha> <num> <dir> — does the PR change .github/** or
#   .mergify.yml (a rename out of there counts)? rc 0 yes, 1 no, 2 not known.
#   The file list is the PR's, not the sha's: it answers for <sha> only while
#   <sha> is the PR's head, the base is main and every changed file was listed.
_vs_merge_guarded() {
  local n=1 c got=0
  while [ "$n" -le 30 ]; do
    _vs_read "repos/$1/pulls/$3/files?per_page=100&page=$n" "$4/files" "$4" || return 2
    c=$(jq -er 'if type == "array" and all(.[]; .filename | type == "string") then length else error("not files") end' "$4/files") || return 2
    jq -e 'any(.[] | .filename, (.previous_filename // ""); startswith(".github/") or . == ".mergify.yml")' "$4/files" >/dev/null && return 0
    got=$((got + c)); [ "$c" = 100 ] || break
    n=$((n + 1))
  done
  _vs_read "repos/$1/pulls/$3" "$4/pull" "$4" || return 2
  jq -e --arg h "$2" --argjson g "$got" '.head.sha == $h and .base.ref == "main" and .changed_files == $g' "$4/pull" >/dev/null || return 2
  return 1
}

# _vs_word_clears <_vs_standing line> — rc 0 for a lead or human MERGE or
#   MERGE-WITH-NOTES: the word rule of lr_lead_stands. That lib is not sourced
#   here: it loads lead-carry.sh and patch-same.sh, which need bash 4, and the
#   lead's Mac posts through this file on bash 3.2 (BH-3565).
_vs_word_clears() {
  case "$(cut -f1,2 <<<"$1" | tr '\t' ':')" in
    MERGE:lead|MERGE:human|MERGE-WITH-NOTES:lead|MERGE-WITH-NOTES:human) return 0 ;;
  esac
  return 1
}

# _vs_standing <slug> <num> <sha> — the standing row as `<word> TAB <source>`,
#   with the rc of vd_standing_note; rc 2 (could not ask) when
#   bin/lib/verdicts.sh is not here. A MERGE or MERGE-WITH-NOTES that is not a
#   human's and carries the note token `authority:human-required` was withheld
#   for a human (lv_post of bin/lead-verdict.sh): its word is WITHHELD, which
#   clears nothing. lv_retract reads the token the same way.
_vs_standing() {
  local out word src note="" rc=0
  command -v vd_standing_note >/dev/null 2>&1 || { [ -r "${BASH_SOURCE[0]%/*}/verdicts.sh" ] && . "${BASH_SOURCE[0]%/*}/verdicts.sh"; }
  command -v vd_standing_note >/dev/null 2>&1 || return 2
  out=$(vd_standing_note "$1" "$2" "$3") || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  IFS=$'\t' read -r word _ src _ <<<"$out"
  case "$out" in *$'\n'*) note=$(tr '\n\t' '  ' <<<"${out#*$'\n'}") ;; esac
  if [ "$src" != human ]; then
    case "$word $note " in MERGE*" authority:human-required "*) word=WITHHELD ;; esac
  fi
  printf '%s\t%s\n' "$word" "$src"
}

# _vs_lead_stands <slug> <num> <sha> — rc 0 when a lead or human MERGE or
#   MERGE-WITH-NOTES stands on <sha>; anything else, an unreadable row too, is
#   rc 1.
_vs_lead_stands() {
  local line
  line=$(_vs_standing "$1" "$2" "$3") || return 1
  _vs_word_clears "$line"
}

# _vs_merge_state <slug> <sha> <url> <dir> [<num>] — prints `<state> TAB <why>`
#   for merge-verdict. rc 0: decided. rc 75: a read failed, and it prints pending.
#   ROW MODE (BH-12136), with <num>: the standing verdict row corrects what two
#   verdicts stored at almost the same time left in the statuses.
#     - a BLOCK row under a success status is a failure
#     - a MERGE row under a failed lead-verdict is a success only when this head
#       once had a lead-verdict success
#     - a MERGE row that was withheld for a human clears nothing (_vs_standing):
#       the history is per head, so an earlier success can be another verdict's
#     - a harness-verdict failure stays a failure, and a pending stays pending
#     - no row: the statuses decide. A row that cannot be read is rc 75.
_vs_merge_state() {
  local v num="${5:-}" row="" rc=0
  _vs_read "repos/$1/commits/$2/status?per_page=100" "$4/status" "$4" \
    && v=$(jq -er --arg b "$(vs_builder_context)" '
      def bad: . == "failure" or . == "error";
      if (.statuses | type) != "array" or (.total_count | type) != "number" or .total_count > (.statuses | length) then error("partial") else . end
      | [.statuses[] | select(.context == "lead-verdict" or .context == $b)]
      | if any(.[]; .context == $b and (.state | bad)) then "failure" elif any(.[]; .state | bad) then "lead-failure"
        elif any(.[]; .state == "success") then "success" else "pending" end' "$4/status") \
    || { printf 'pending\tthe verdict statuses could not be read\n'; return 75; }
  [ "$v" != lead-failure ] || [ -n "$num" ] || v=failure
  case "$v" in
    failure) printf 'failure\ta verdict on this head is a failure\n'; return 0 ;;
    pending) printf 'pending\tno verdict clears this head\n'; return 0 ;;
  esac
  if [ -n "$num" ]; then
    row=$(_vs_standing "$1" "$num" "$2") || rc=$?
    case "$rc" in
      0) ;;
      1) row="" ;;
      *) printf 'pending\tthe standing verdict of this head could not be read\n'; return 75 ;;
    esac
    case "$v:${row%%$'\t'*}" in
      success:BLOCK) printf 'failure\ta BLOCK stands on this head\n'; return 0 ;;
      lead-failure:MERGE|lead-failure:MERGE-WITH-NOTES)
        _vs_read "repos/$1/commits/$2/statuses?per_page=100" "$4/history" "$4" \
          && v=$(jq -er 'if type != "array" then error("not statuses") else . end
            | if any(.[]; .context == "lead-verdict" and .state == "success") then "success" else "failure" end' "$4/history") \
          || { printf 'pending\tthe status history of this head could not be read\n'; return 75; }
        [ "$v" = success ] || { printf 'failure\ta verdict on this head is a failure\n'; return 0; } ;;
      lead-failure:*) printf 'failure\ta verdict on this head is a failure\n'; return 0 ;;
    esac
    if _vs_word_clears "$row"; then printf 'success\ta lead or human MERGE stands on this head\n'; return 0; fi
  else
    num=$(_vs_merge_pr "$1" "$2" "$3" "$4") || { printf 'pending\tthe PR of this head could not be read\n'; return 75; }
  fi
  rc=0
  _vs_merge_guarded "$1" "$2" "$num" "$4" || rc=$?
  case "$rc" in
    1) printf 'success\ta verdict clears this head and none fails it\n'; return 0 ;;
    0) ;;
    *) printf 'pending\tthe files of PR %s could not be read for this head\n' "$num"; return 75 ;;
  esac
  if [ -z "${5:-}" ] && _vs_lead_stands "$1" "$num" "$2"; then
    printf 'success\ta lead or human MERGE stands on this workflow change\n'
  else
    printf 'pending\ta .github or .mergify.yml change needs a lead or human MERGE\n'
  fi
  return 0
}

# _vs_merge_repo <slug> — rc 0 when <slug> is HARNESS_REPO, the one repo that
#   has merge-verdict; rc 1 another repo; rc 2 bin/lib/deployment.sh is missing.
_vs_merge_repo() {
  # shellcheck source=bin/lib/deployment.sh
  [ -n "${HARNESS_REPO:-}" ] || . "${HARNESS_DEPLOYMENT_FILE-${BASH_SOURCE[0]%/*}/deployment.sh}" 2>/dev/null || return 2
  [ "$(tr 'A-Z' 'a-z' <<<"$1")" = "$(tr 'A-Z' 'a-z' <<<"${HARNESS_REPO:-}")" ]
}

# _vs_merge_post <slug> <sha> <state> <why> <url> — the one POST of
#   merge-verdict. rc 0 only when GitHub answered 2xx.
_vs_merge_post() {
  local -a a
  a=(-f "state=$3" -f "context=$(vs_merge_context)" -f "description=$4")
  case "$5" in https://*) a+=(-f "target_url=$5") ;; esac
  gh_rest POST "repos/$1/statuses/$2" ${a[@]+"${a[@]}"} >/dev/null 2>&1
}

# _vs_merge_verdict <slug> <sha> <ctx> <url> (BH-11957) — writes merge-verdict
#   after a verdict was stored. The write of the verdict comes before this read,
#   so the later of two writers sees both names. Always rc 0, nothing on stdout;
#   a post that fails is one stderr line. A subshell, so the caller's
#   GH_REST_STATUS and token stay.
_vs_merge_verdict() {
  local r=0
  _vs_merge_repo "$1" || r=$?
  [ "$r" != 2 ] || echo "vs_publish: bin/lib/deployment.sh is missing; $(vs_merge_context) NOT published on $1@${2:0:12}" >&2
  [ "$r" = 0 ] || return 0
  [ "$3" = lead-verdict ] || [ "$3" = "$(vs_builder_context)" ] || return 0
  (
    out=""
    # rc 75 (a read failed on all tries) still carries the pending and its why.
    d=$(mktemp -d "${TMPDIR:-/tmp}/vs-merge.XXXXXX") && { out=$(_vs_merge_state "$1" "$2" "$4" "$d" 2>/dev/null) || [ $? = 75 ] || out=""; }
    [ -z "$d" ] || rm -rf "${d:?}"
    st=${out%%$'\t'*}; why=${out#*$'\t'}
    case "$st" in success|failure|pending) ;; *) st=pending; why="the verdict could not be worked out" ;; esac
    _vs_merge_post "$1" "$2" "$st" "$why" "$4" \
      || echo "vs_publish: $(vs_merge_context)=$st NOT published on $1@${2:0:12} (HTTP ${GH_REST_STATUS:-000}${GH_REST_MESSAGE:+; GitHub: $GH_REST_MESSAGE}); GitHub holds this head" >&2
  ) >/dev/null
  return 0
}

# vs_merge_sync <slug> <num> <sha> [dry] (BH-12136) — works merge-verdict out
#   again for the head of one open PR, in row mode, and posts it only when it
#   differs from the state GitHub holds. Prints one line,
#   `<outcome> TAB <old> TAB <new> TAB <why>` (old is `none` when nothing is
#   posted, `-` when it was not read):
#     same    rc 0   nothing to change; nothing posted and a new pending is same
#     would   rc 0   dry: a change, not sent
#     posted  rc 0   GitHub answered 2xx
#     failed  rc 1   no App token on a box that mints, or the POST failed
#     unread  rc 75  a read failed: nothing is posted, whatever GitHub holds
#   rc 2, nothing printed: not the repo that has merge-verdict. No read is
#   repeated here: the caller's next pass is the repeat.
vs_merge_sync() {
  _vs_merge_repo "$1" || return 2
  (
    rc=0; old=-
    d=$(mktemp -d "${TMPDIR:-/tmp}/vs-merge.XXXXXX") && echo 0 > "$d/left" \
      || { printf 'unread\t-\t-\tno temp directory\n'; exit 75; }
    out=$(_vs_merge_state "$1" "$3" "" "$d" "$2" 2>/dev/null) || rc=$?
    [ "$rc" != 0 ] || old=$(jq -er --arg c "$(vs_merge_context)" '[.statuses[] | select(.context == $c) | .state][0] // "none"' "$d/status" 2>/dev/null) || rc=75
    rm -rf "${d:?}"
    new=${out%%$'\t'*}; why=${out#*$'\t'}
    [ "$rc" = 0 ] || { printf 'unread\t-\t-\t%s\n' "${why:-no answer}"; exit 75; }
    st=posted
    if [ "$new" = "$old" ] || [ "$old:$new" = none:pending ]; then st=same
    elif [ "${4:-}" = dry ]; then st=would
    else
      if vs_status_profile_ready; then GH_APP_PROFILE=$(vs_status_profile); export GH_APP_PROFILE; fi
      if ! _vs_auth "$1"; then st=failed; rc=1; why="no App token for $1"
      elif ! _vs_merge_post "$1" "$3" "$new" "$why" "https://github.com/$1/pull/$2"; then
        st=failed; rc=1; why="$why (HTTP ${GH_REST_STATUS:-000}${GH_REST_MESSAGE:+; GitHub: $GH_REST_MESSAGE})"
      fi
    fi
    printf '%s\t%s\t%s\t%s\n' "$st" "$old" "$new" "$why"
    exit "$rc"
  )
}

# _vs_auth <slug> — the identity of a status write, into the caller's own
#   `local GH_TOKEN` (or its subshell). BH-8848: a box that mints
#   (gh_auth_armed) posts as the App or not at all, with one re-mint: rc 1 when
#   there is no App token. Any other box keeps what it has, rc 0.
_vs_auth() {
  local inh="${GH_TOKEN:-}"
  if declare -F gh_auth_armed >/dev/null 2>&1 && gh_auth_armed; then
    if ! gh_auth_for "$1" || [[ "${GH_TOKEN:-}" != ghs_* ]]; then
      GH_TOKEN="$inh"
      if ! gh_auth_for "$1" || [[ "${GH_TOKEN:-}" != ghs_* ]]; then return 1; fi
    fi
  else
    command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$1" || true; }
  fi
  return 0
}

# _vs_lenses <slug> <sha> <url> — rs_ready for vs_publish (BH-11928), its rc.
_vs_lenses() {
  local pr="${VS_PR:-}"
  # A train PR (bin/batch-resolve.sh) has no plan: each member passed br_specialists_fenced.
  [ "${MC_QC_EXEMPT:-}" != train ] || { RS_WHY=""; return 3; }
  # shellcheck source=bin/lib/review-ready.sh
  command -v rs_ready >/dev/null 2>&1 || { [ -r "${BASH_SOURCE[0]%/*}/review-ready.sh" ] && . "${BASH_SOURCE[0]%/*}/review-ready.sh"; }
  command -v rs_ready >/dev/null 2>&1 || return 3
  [ -n "$pr" ] || { [[ "$3" =~ /pull/([0-9]+) ]] && pr="${BASH_REMATCH[1]}"; }
  rs_ready "$1" "$2" "$pr"
}

vs_publish() {
  local slug="${1:-}" sha="${2:-}" state="${3:-}" desc="${4:-}" url="${5:-}" rc=0
  # Local: gh_auth_for exports into THIS scope, and the caller's identity is
  # back the moment this returns (the gh_rest C2 rule).
  local GH_TOKEN="${GH_TOKEN:-}"
  local ra="" first="" msg=""
  local -a a
  [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "vs_publish: repo must be owner/name, got '$slug'" >&2; return 2; }
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "vs_publish: sha must be 40 lowercase hex, got '$sha'" >&2; return 2; }
  case "$state" in success|failure|pending) ;; *) echo "vs_publish: state must be success, failure or pending, got '$state'" >&2; return 2 ;; esac
  command -v gh_rest >/dev/null 2>&1 || { echo "vs_publish: bin/lib/gh-rest.sh is not loaded; $(vs_context) not published on ${sha:0:12}" >&2; return 1; }
  if [ "$state" = success ]; then
    case "$(vs_context)" in
      lead-verdict|"$(vs_builder_context)")
        _vs_lenses "$slug" "$sha" "$url" || rc=$?
        case "$rc" in
          1) state=pending; desc="specialist review owed: $RS_WHY"
             echo "vs_publish: $(vs_context) is held pending on $slug@${sha:0:12}: $RS_WHY" >&2 ;;
          2) echo "vs_publish: $(vs_context)=success NOT published on $slug@${sha:0:12}: $RS_WHY" >&2; return 1 ;;
          3) [ -z "${RS_WHY:-}" ] || echo "vs_publish: $(vs_context) on $slug@${sha:0:12}: $RS_WHY" >&2 ;;
        esac
        rc=0 ;;
    esac
  fi
  a=(-f "state=$state" -f "context=$(vs_context)" -f "description=${desc:0:140}")
  case "$url" in https://*) a+=(-f "target_url=$url") ;; esac
  # BH-9287: a box with the status profile mints from it. `local` only then,
  # so a caller's own GH_APP_PROFILE (exported or not) is untouched otherwise
  # and is back the moment this returns.
  if vs_status_profile_ready; then
    local GH_APP_PROFILE
    GH_APP_PROFILE=$(vs_status_profile); export GH_APP_PROFILE
  fi
  _vs_auth "$slug" || { echo "vs_publish: no App token for $slug; $(vs_context)=$state NOT published on $slug@${sha:0:12}" >&2; return 1; }
  # ${a[@]+…}: bash < 4.4 (macOS /bin/bash 3.2) calls an empty array unbound under set -u (BH-3565).
  gh_rest POST "repos/$slug/statuses/$sha" ${a[@]+"${a[@]}"} >/dev/null || rc=$?
  case "$rc:${GH_REST_STATUS:-000}" in
    0:2*) _vs_merge_verdict "$slug" "$sha" "$(vs_context)" "$url"
          _vs_after_success "$slug" "$sha" "$state" "$(vs_context)" "$url"; return 0 ;;
  esac
  # One retry on a secondary rate limit, only with GitHub's own Retry-After.
  case "${GH_REST_STATUS:-000}:${GH_REST_REASON:-}:${GH_REST_QUOTA_RETRY_AFTER:-}" in
    403:rate-limit:[0-9]*|429:rate-limit:[0-9]*)
      ra=$((10#$GH_REST_QUOTA_RETRY_AFTER))
      if [ "$ra" -ge 1 ] && [ "$ra" -le "$(_vs_retry_max)" ]; then
        first="HTTP $GH_REST_STATUS, $GH_REST_REASON; token=$(_vs_token_kind)${GH_REST_MESSAGE:+; GitHub: $GH_REST_MESSAGE}"
        _vs_sleep "$ra"
        rc=0
        gh_rest POST "repos/$slug/statuses/$sha" ${a[@]+"${a[@]}"} >/dev/null || rc=$?
        case "$rc:${GH_REST_STATUS:-000}" in
          0:2*) echo "vs_publish: $(vs_context)=$state published on $slug@${sha:0:12} after one retry ($first; Retry-After ${ra}s)" >&2
                _vs_merge_verdict "$slug" "$sha" "$(vs_context)" "$url"
                _vs_after_success "$slug" "$sha" "$state" "$(vs_context)" "$url"
                return 0 ;;
        esac
        msg="; retried once after ${ra}s"
      fi ;;
  esac
  echo "vs_publish: $(vs_context)=$state NOT published on $slug@${sha:0:12} (HTTP ${GH_REST_STATUS:-000}${GH_REST_REASON:+, $GH_REST_REASON}; token=$(_vs_token_kind)${GH_REST_MESSAGE:+; GitHub: $GH_REST_MESSAGE}$msg)" >&2
  return 1
}
