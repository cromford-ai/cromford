#!/bin/bash
# gh-identity: app-token
# bin/human-gate-sweep.sh — BH-9581 (BH-9559 part B): the hub lane that applies
# a human gate's default at its deadline, and that takes a person's answer from
# the ticket thread. Every 15 minutes (cron/lanes/781-human-gate-sweep.cron).
# Registry: catalog/lanes.d/human-gate-sweep.json. Doc:
# docs/human-gates/defaults.md and docs/human-gates/digest-and-replies.md.
#
# THE TICK, in this order:
#   1. lane_gate_or_exit human-gate-sweep; flock -n on locks/human-gate-sweep.lock
#      (a held lock skips the tick).
#   1b. THE FACTS STEP (BH-11934), before any default. For each GitHub-Issues
#      project, one lifecycle-stuck read; its plan_blocked rows whose question
#      names a blocker (bin/lib/human-facts.sh hf_parse), oldest first, at most
#      the settings row human_facts.scan_max per tick. Every blocker closed and
#      the ticket itself open: hfa_run rebuild (bin/lib/human-facts-act.sh)
#      moves the ticket to planned and launches it, once per blocker set. An
#      open blocker, an unreadable read or a closed ticket: no action. Then
#      hfe_tick (bin/lib/human-facts-end.sh). One `facts:` log line per tick.
#      Kill flag human_facts.enabled=0: the whole step is skipped.
#   2. POST /api/human-gates/sweep (jobs verb human-gate-sweep). The route moves
#      every open DEFAULTABLE gate past its deadline, in a lane of the settings
#      row human_gate.sweep_lanes, to status defaulted (once: a status move),
#      and returns those rows plus the retry list (defaulted, comment not
#      posted). An irreversible gate is never defaulted. Kill flag
#      human_gate.default.enabled=0: the route defaults nothing. 404 or no
#      answer: one log line, the tick goes on to step 4, rc 0.
#   3. For each returned row of the plan lane with a comment channel, FIRST
#      read the ticket thread (BH-9581 review). The plan-blocked notice asks
#      the client to "reply here" in plain words, so a person's comment of any
#      shape after the gate was asked (not a bot, not one of the harness's own
#      Apps, not the notice itself) is the client's turn: POST /close (lane
#      plan, which also closes a defaulted row whose comment is not posted),
#      no comment, no release. The existing plan-blocked flow (BH-7719) plans
#      the ticket again from that reply. An unreadable thread: no comment, no
#      release; the row is in the retry list next tick and is read again.
#      Then, for each row still to default, WRITE THEN SEND: post one comment on the ticket
#      ("No reply by <deadline> UTC, so we applied the default: <answer>.") as
#      the App, then POST /comment-posted (1). A PLAN gate with no comment
#      channel (a product board, a slice key) is never defaulted: the client
#      answers on the board, where this lane cannot read, so the sweep POSTs
#      /close (lane plan) and releases nothing (BH-9581 refute review). Any
#      other lane's gate with no comment channel, and every tackler gate (its
#      question is on the console card only, never on the thread), is
#      /comment-posted 2 and no comment. A `Tackler <id> <answer>` reply closes
#      the tackler gate at once (bin/unblock-reply.sh close_tackler_gate), so
#      the sweep sees only a gate nobody answered. Then
#      hg_release <lane> <repo> <key> <answer> with HG_ANSWERED_BY=default and
#      HG_REASON=<reason>. A failed post: no stamp, no release; the row comes
#      back in the retry list next tick, and the default is never applied
#      twice. A failed release: one log line; the comment already told the
#      person.
#   3b. For each returned row of the needs-human lane with a comment channel,
#      FIRST read the ticket thread (BH-9581 review and refute review). The
#      hold comment tells the person to reply `HUMAN-STEP-DONE: ...` or
#      `RESUME`, and that comment lifts the pause (bin/lib/hold.sh). Such a
#      comment after the ask from a trusted author (BH-12122: the rule of
#      bin/lib/comment-trust.sh, as hold.sh reads it): POST /close (lane
#      needs-human), no comment, no release. An unreadable thread, or an author
#      whose permission is unreadable: one log line, no comment, no release,
#      retried next tick. Step 4 closes the same gates before their deadline.
#   4. THE REPLY INTAKE. GET /api/human-gates/open; the ANSWERABLE gates only
#      (lane not hold/parked: a hold or parked gate is closed by removing its
#      label, and bin/human-gate-reask.sh asks it again). For at most the
#      settings row human_gate.reply_scan_max tickets (oldest gate first,
#      issues boards only), read the comments after the oldest answerable
#      gate's created_at. A comment counts only when its author is a person
#      (never a bot) with author_association OWNER, MEMBER or COLLABORATOR
#      (the filter of bin/lib/console-qa-gate.sh), and its first line starts
#      `ANSWER:` or `ANSWER g-<id>:`. ONE COMMENT ANSWERS ONE GATE:
#      `ANSWER g-<id>:` answers gate <id> when it is an open answerable gate
#      of this ticket created before the comment; a plain `ANSWER:` answers
#      only when the ticket has exactly one open answerable gate, created
#      before the comment (two or more: one log line, nothing answered). The
#      newest such comment per gate wins: POST /answer {id, by: reply}, then
#      hg_release for that row's lane, with HG_ANSWERED_BY=reply and
#      HG_ANSWERER=<login>@users.noreply.github.com.
#      Before the ANSWER: read, an open needs-human gate of the ticket whose
#      step a trusted person did on the thread (step 3b's rule) is closed (POST
#      /close). An author whose permission is unreadable: one log line, the gate
#      stays open, and the ANSWER: read still runs (BH-12122).
#      A conductor gate is not read here (BH-9581 review): no answer lifts a
#      conductor park, and a PR thread is open to read-only members, so its
#      note comes from the owner-checked console `Gate g-<id>` alone.
#   5. One summary line in logs/human-gate-sweep.log:
#      human-gate-sweep: defaulted N, posted P, released R, retry Q, more=<bool>, replied C, nochannel X, stepdone D; replies: scanned S, answered A
#      (C = plan gates closed in step 3 because the client replied;
#      X = plan gates with no readable thread, closed, never defaulted;
#      stepdone = needs-human gates closed because a person did the step)
# Exit 0 always, except a usage error.
set -uo pipefail
H="${HARNESS:-/root/harness}"
SELF="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=bin/lib/env-path.sh
. "$H/bin/lib/env-path.sh" 2>/dev/null || . "$SELF/lib/env-path.sh" 2>/dev/null \
  || harness_env_dir() { printf '%s\n' "${1:-$H}/env"; }
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
[ -r "$HENV/global.env" ] && { set -a; . "$HENV/global.env" 2>/dev/null; set +a; }
# shellcheck disable=SC1091
{
  . "$H/bin/lib/lane-gate.sh" 2>/dev/null || . "$SELF/lib/lane-gate.sh" 2>/dev/null || true
  . "$SELF/lib/gh-app-auth.sh" 2>/dev/null || true
}
# shellcheck source=bin/lib/human-gate.sh
. "$SELF/lib/human-gate.sh" || { echo "human-gate-sweep: cannot load bin/lib/human-gate.sh" >&2; exit 1; }
# shellcheck source=bin/lib/tracker.sh
. "$SELF/lib/tracker.sh" || { echo "human-gate-sweep: cannot load bin/lib/tracker.sh" >&2; exit 1; }
# Thread reads and posts go through the GitHub Issues adapter (BH-7919 seam).
# shellcheck source=bin/lib/tracker/github-issues.sh
. "$SELF/lib/tracker/github-issues.sh" || { echo "human-gate-sweep: cannot load bin/lib/tracker/github-issues.sh" >&2; exit 1; }
HGS_TMP=$(mktemp -d "${TMPDIR:-/tmp}/hgs.XXXXXX") || { echo "human-gate-sweep: no temp dir" >&2; exit 1; }
trap 'rm -rf "$HGS_TMP"' EXIT
# shellcheck source=bin/lib/harness-self.sh
. "$SELF/lib/harness-self.sh" 2>/dev/null || true
# The patterns that lift a needs-human pause (HOLD_HUMAN_DONE_RE,
# HOLD_LIFT_LEAD_RE). Not loaded: a needs-human gate's thread reads as
# unreadable, so it is never defaulted over a done step.
# shellcheck source=bin/lib/hold.sh
. "$SELF/lib/hold.sh" 2>/dev/null || true
# Not loaded: the facts step is one log line, and the rest of the tick runs.
# shellcheck disable=SC1091
{
  . "$SELF/lib/human-facts.sh" 2>/dev/null || true
  . "$SELF/lib/human-facts-act.sh" 2>/dev/null || true
  . "$SELF/lib/human-facts-end.sh" 2>/dev/null || true
}
command -v jq >/dev/null 2>&1 || { echo "human-gate-sweep: jq is required" >&2; exit 1; }
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit human-gate-sweep
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply human-gate-sweep

mkdir -p "$H/logs" "$H/locks" 2>/dev/null
LOG="$H/logs/human-gate-sweep.log"
log() { printf '%s human-gate-sweep: %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LOG" 2>/dev/null; }
exec 9>"$H/locks/human-gate-sweep.lock" || exit 0
flock -n 9 || exit 0
JC=$(_hg_client) || { log "no jobs client (bin/jobs-client.sh); nothing done"; exit 0; }

# hgs_target <repo> <key> — "<owner/repo> <issue>" on stdout for a ticket with
# a GitHub comment channel; rc 1 = no channel (a product board, a slice key).
hgs_target() {
  local repo="$1" key="$2" bp slug n
  if [[ "$repo" == */* ]]; then
    n="${key##*-}"; [[ "$key" =~ ^[A-Z]+-[0-9]+$ ]] || return 1
    printf '%s %s\n' "$repo" "$n"; return 0
  fi
  [[ "$key" =~ ^[A-Z]+-([0-9]+)$ ]] || return 1
  n="${BASH_REMATCH[1]}"
  bp=$(HARNESS="${SELF%/bin}" tracker_board_prefix "$repo" 2>/dev/null) || return 1
  slug=$("$SELF/fleet-conf.sh" "$repo" repo 2>/dev/null) || return 1
  [ "$bp" = - ] && [[ "$slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
  printf '%s %s\n' "$slug" "$n"
}

# hgs_replied <slug> <issue> <since-iso> — prints how many comments a PERSON
# made or edited on the issue after <since-iso>: not a bot, not one of the
# harness's own Apps (bin/lib/harness-self.sh, the _pb_answers_since rule of
# bin/lib/plan-blocked.sh), and not the plan-blocked notice itself (its body
# starts "We stopped before building this one.", whatever identity posted it).
# rc 1 = the thread could not be read.
# hgs_read <slug> <issue> <since-iso> <out-file> — the comments made or edited
# since <since-iso> into <out-file>, as the App, through the adapter
# (trk_gh_comments_since). rc = gh_rest's (0 = read).
hgs_read() {
  local rc=0
  command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$1" || true; }
  TRK_SLUG="$1" trk_gh_comments_since "$2" "$3" > "$4" 2>/dev/null || rc=$?
  command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset
  return "$rc"
}

hgs_replied() {
  local raw rc=0 apps='[]' def
  command -v harness_self_apps_json >/dev/null 2>&1 && apps=$(harness_self_apps_json)
  # Read as ${VAR-} (set -u safe when bin/lib/harness-self.sh did not load),
  # never ${VAR:-default}: the lanes-registry knob scan counts that shape as an
  # env knob, and this is a library export, not a knob.
  def="${HARNESS_SELF_JQ_DEF-}"
  [ -n "$def" ] || def='def hs_ours($apps): false;'
  hgs_read "$1" "$2" "$3" "$HGS_TMP/replied.json" || rc=$?
  [ "$rc" = 0 ] || return 1
  raw=$(cat "$HGS_TMP/replied.json")
  jq -er --arg s "$3" --argjson apps "${apps:-[]}" "$def"'
    if type != "array" then error("not an array") else . end
    | [ .[] | select(((.user.type // "") | tostring | ascii_downcase) != "bot"
                     and (((.user.login // "") | tostring) | endswith("[bot]") | not)
                     and (hs_ours($apps) | not))
            | select(([(.created_at // ""), (.updated_at // "")] | max) > $s)
            | select((.body // "") | tostring | startswith("We stopped before building this one.") | not) ]
    | length' <<<"$raw" 2>/dev/null || return 1
}

# hgs_step_done_jq <since-iso> <owner/repo> — reads a comments JSON array on
# stdin and prints how many comments a TRUSTED person made or edited after
# <since-iso> that do the needs-human step the way the hold comment tells them
# to: a line that starts `HUMAN-STEP-DONE:` (or a `## Hub probe ... PASS`
# heading), HOLD_HUMAN_DONE_RE, or a comment that opens with a lift word such as
# RESUME, HOLD_LIFT_LEAD_RE. Both are bin/lib/hold.sh's own patterns, the ones
# that lift the pause, and so is the author rule (BH-12122): OWNER, MEMBER or
# COLLABORATOR, or an ambiguous author GitHub says can write (hold__trust). Not
# a bot, not one of the harness's own Apps (the hgs_replied filter).
# rc 1 = not a JSON array, or bin/lib/hold.sh did not load.
# rc 2 = no trusted word, and a permission could not be read: not known, never
# "no word". stdout = the logins.
# Call it in $( ) only: hold__arm exports the App token, and the subshell is
# what keeps it out of the rest of the tick.
hgs_step_done_jq() {
  local c n apps='[]' defs args
  # ${VAR-}, never ${VAR:-}: these are library exports, not knobs, and the
  # lanes-registry knob scan counts the ${VAR:- shape as an env knob.
  [ -n "${HOLD_HUMAN_DONE_RE-}" ] && [ -n "${HOLD_LIFT_LEAD_RE-}" ] && [ -n "${HOLD__TRUST_JQ_DEFS-}" ] \
    && command -v hold__trust >/dev/null 2>&1 || return 1
  c=$(cat)
  jq -e 'type == "array"' >/dev/null 2>&1 <<<"$c" || return 1
  command -v harness_self_apps_json >/dev/null 2>&1 && apps=$(harness_self_apps_json)
  defs="${HARNESS_SELF_JQ_DEF-}"
  [ -n "$defs" ] || defs='def hs_ours($apps): false;'
  # The names hold__trust reads, as HOLD__PR_JQ_DEFS gives them for a PR thread.
  defs="$defs"'
    def unq: .;
    def decide: if test($done) or test($lead) then "done" else "none" end;
    def people($c): [ $c | to_entries[]
      | select(.value | ((.user.type // "") | tostring | ascii_downcase) != "bot"
                        and (((.user.login // "") | tostring) | endswith("[bot]") | not)
                        and (hs_ours($apps) | not)
                        and (([(.created_at // ""), (.updated_at // "")] | max) > $s))
      | {body: ((.value.body // "") | tostring), i: .key} ];
  '
  args=(--arg s "$1" --argjson apps "${apps:-[]}" --arg done "$HOLD_HUMAN_DONE_RE" --arg lead "$HOLD_LIFT_LEAD_RE")
  hold__arm "${2:-}"
  hold__trust "$c" null "${2:-}" '["done"]' "$defs" "${args[@]}"
  n=$(jq -rn "${args[@]}" --argjson writers "$HOLD__WRITERS" "$HOLD__NOT_OURS_DEF$CT_JQ_RULES$defs$HOLD__TRUST_JQ_DEFS"'
    input as $c
    | [ people($c)[] | select((.body | decide) == "done") | select(believed($c; $apps; $writers)) ]
    | length' <<<"$c" 2>/dev/null) || return 1
  if [ "$n" = 0 ] && [ "$HOLD__UNREAD" != '[]' ]; then
    jq -r 'join(", ")' <<<"$HOLD__UNREAD"
    return 2
  fi
  printf '%s\n' "$n"
}

# hgs_step_done <slug> <issue> <since-iso> — hgs_step_done_jq over the issue's
# comments, with its rc and stdout. rc 1 = the thread could not be read.
hgs_step_done() {
  local rc=0
  hgs_read "$1" "$2" "$3" "$HGS_TMP/stepdone.json" || rc=$?
  [ "$rc" = 0 ] || return 1
  hgs_step_done_jq "$3" "$1" < "$HGS_TMP/stepdone.json"
}

# hgs_post <slug> <issue> <body> — one comment as the App, through the adapter
# (trk_gh_comment); rc = the POST's.
hgs_post() {
  local rc=0
  printf '%s' "$3" > "$HGS_TMP/post.md" || return 1
  command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$1" || true; }
  TRK_SLUG="$1" trk_gh_comment "$2" "$HGS_TMP/post.md" >/dev/null 2>&1 || rc=$?
  command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset
  return "$rc"
}

# ── 1b. the facts step ───────────────────────────────────────────────────────
# hgs_facts_rows — the plan_blocked rows that name a blocker, one line each:
# phase_at, project, key, question (tab-separated). Reads GitHub nothing.
hgs_facts_rows() {
  local p out at key q kind
  while IFS= read -r p; do
    [ "$(HARNESS="${SELF%/bin}" tracker_board_prefix "$p" 2>/dev/null)" = - ] || continue
    if ! out=$("$JC" lifecycle-stuck "$p" 2>/dev/null </dev/null) || ! jq -e '(.rows | type) == "array"' >/dev/null 2>&1 <<<"$out"; then
      log "facts: $p: lifecycle-stuck failed; its tickets wait for the next tick"; continue
    fi
    [ "$(jq -r '.truncated.plan_blocked // false' <<<"$out")" = true ] \
      && log "facts: $p: the plan_blocked list is truncated at $(jq -r '.limit' <<<"$out") rows; the newest are not seen this tick"
    kind=""
    while IFS=$'\t' read -r at key q; do
      [ -n "$(hf_parse "$q")" ] || continue
      # fleet.conf says `-` for a Linear or Jira project too, so ask the seam,
      # once, and only for a project that has a row to check.
      [ -n "$kind" ] || kind=$(tracker_kind "$p" 2>/dev/null </dev/null) || kind=none
      [ "$kind" = github-issues ] || break
      printf '%s\t%s\t%s\t%s\n' "$at" "$p" "$key" "$q"
    done < <(jq -r '.rows[] | select(.phase == "plan_blocked" and (.question | type) == "string"
                                     and (.ticket_key | test("^[A-Z][A-Z0-9]*-[0-9]+$")))
                    | [.phase_at, .ticket_key, (.question | gsub("[\\r\\n\\t]"; " "))] | join("\t")' <<<"$out" 2>/dev/null)
  done < <("$SELF/fleet-conf.sh" --projects 2>/dev/null)
}

hgs_facts() {
  local max at p key q ans fact ev act end tgt own rc
  local n=0 yes=0 no=0 unk=0 reb=0 fail=0 rep=0 closed=0 left=0
  # Fallback 50 of the settings row human_facts.scan_max (tickets per tick).
  max=$(hf_knob human_facts.scan_max 50 1 200)
  while IFS=$'\t' read -r at p key q; do
    [ "$n" -lt "$max" ] || { left=$((left + 1)); continue; }
    n=$((n + 1))
    IFS=$'\t' read -r ans fact ev act end < <(hf_check "$p" "$key" plan "$q" </dev/null)
    case "$ans" in
      yes) ;;
      no) no=$((no + 1)); continue ;;
      *) unk=$((unk + 1)); continue ;;
    esac
    # The ticket itself: a closed one is never moved to planned.
    if ! tgt=$(hgs_target "$p" "$key") || ! hf_state_var own "${tgt% *}" "${tgt#* }" </dev/null; then
      unk=$((unk + 1))
      log "facts: unknown: $p $key: the ticket itself is unreadable (HTTP ${GH_REST_STATUS:-000}${GH_REST_REASON:+ $GH_REST_REASON}); it waits"
      continue
    fi
    yes=$((yes + 1))
    [ "$own" = open ] || { closed=$((closed + 1)); continue; }
    # 9>&-: a launched build must not hold human-gate-sweep.lock.
    hfa_run "$p" "$key" "$act" "$fact" "$(jq -r '.arg' <<<"$end")" "$ev" >/dev/null </dev/null 9>&-; rc=$?
    case "$rc" in
      0) reb=$((reb + 1)); log "facts: $p $key: $ev; moved to planned" ;;
      3) rep=$((rep + 1)) ;;
      *) fail=$((fail + 1)); log "facts: $p $key: $ev; hfa_run $act rc $rc, not rebuilt" ;;
    esac
  done < <(hgs_facts_rows | LC_ALL=C sort)
  log "facts: checked $n, yes $yes, no $no, unknown $unk, rebuilt $reb, failed $fail, repeat $rep, closed-ticket $closed, left $left"
}

# No row or an outage reads as on (the seed is 1).
if [ "$(_hg_setting human_facts.enabled)" != 0 ]; then
  if command -v hf_check >/dev/null 2>&1 && command -v hfa_run >/dev/null 2>&1 && command -v hfe_tick >/dev/null 2>&1; then
    hgs_facts
    hfe_tick </dev/null
  else
    log "facts: bin/lib/human-facts*.sh did not load; the step is skipped"
  fi
fi

# ── 2-3. the default at the deadline ─────────────────────────────────────────
DEF=0 POSTED=0 REL=0 RETRY=0 MORE=false REPLIED=0 NOCHAN=0 STEPDONE=0
out=$("$JC" human-gate-sweep '{}' 2>/dev/null); src=$?
if [ "$src" = 2 ]; then
  log "POST /api/human-gates/sweep answered 404 (not deployed yet); no default applied"
elif [ "$src" != 0 ] || ! jq -e '(.defaulted | type) == "array" and (.retry | type) == "array"' >/dev/null 2>&1 <<<"$out"; then
  log "POST /api/human-gates/sweep failed (rc $src); no default applied this tick"
else
  [ "$(jq -r '.off // false' <<<"$out")" = true ] && log "kill flag human_gate.default.enabled is 0; no default applied"
  DEF=$(jq '.defaulted | length' <<<"$out"); RETRY=$(jq '.retry | length' <<<"$out")
  MORE=$(jq -r '.more // false' <<<"$out")
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    id=$(jq -r '.id' <<<"$g"); repo=$(jq -r '.repo' <<<"$g"); key=$(jq -r '.key' <<<"$g")
    lane=$(jq -r '.lane' <<<"$g"); reason=$(jq -r '.reason // ""' <<<"$g")
    ans=$(jq -r '.answer // .default_answer // ""' <<<"$g"); dl=$(jq -r '.deadline_at // ""' <<<"$g")
    q=$(jq -r '.question // ""' <<<"$g"); asked=$(jq -r '.created_at // ""' <<<"$g")
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    if [ "$lane" = plan ] && tgt=$(hgs_target "$repo" "$key"); then
      if [ -z "$asked" ] || ! nrep=$(hgs_replied "${tgt% *}" "${tgt#* }" "$asked"); then
        log "gate $id ($lane $repo $key): the thread of ${tgt% *}#${tgt#* } is unreadable; no default comment, nothing released, retried next tick"
        continue
      fi
      if [ "${nrep:-0}" != 0 ]; then
        cb=$(jq -nc --arg r "$repo" --arg k "$key" '{repo: $r, key: $k, lane: "plan", why: "the client replied on the thread"}')
        if cres=$("$JC" human-gate-close "$cb" 2>/dev/null); then
          REPLIED=$((REPLIED + 1))
          log "gate $id ($lane $repo $key): $nrep reply(ies) on ${tgt% *}#${tgt#* } since $asked; closed $(jq -r '.changed // 0' <<<"$cres" 2>/dev/null) plan gate(s), no default, nothing released"
        else
          log "gate $id ($lane $repo $key): the client replied, but POST /close failed; no default comment, nothing released, retried next tick"
        fi
        continue
      fi
    fi
    # A needs-human gate whose step a person already did (BH-9581 review and
    # refute review: wrong-data). The hold comment on the ticket tells the
    # person to reply `HUMAN-STEP-DONE: ...` or `RESUME`, and that comment
    # lifts the pause (bin/lib/hold.sh). So before any default, read the
    # thread: a trusted person's done or lift after the ask closes the gate
    # (POST /close, lane needs-human, which also closes this defaulted row whose
    # comment is not posted): no "No reply" comment, nothing released. An
    # unreadable thread, or a done word from an author whose permission is
    # unreadable (rc 2): no comment, no release, retried next tick. An
    # outsider's word is no word, so the default applies (BH-12122).
    if [ "$lane" = needs-human ] && tgt=$(hgs_target "$repo" "$key"); then
      sdrc=1; nrep=""
      [ -z "$asked" ] || { nrep=$(hgs_step_done "${tgt% *}" "${tgt#* }" "$asked"); sdrc=$?; }
      if [ "$sdrc" = 2 ]; then
        log "gate $id ($lane $repo $key): not known if $nrep may write to ${tgt% *}, so the done word on ${tgt% *}#${tgt#* } is not counted; no default comment, nothing released, retried next tick"
        continue
      elif [ "$sdrc" != 0 ]; then
        log "gate $id ($lane $repo $key): the thread of ${tgt% *}#${tgt#* } is unreadable; no default comment, nothing released, retried next tick"
        continue
      fi
      if [ "${nrep:-0}" != 0 ]; then
        cb=$(jq -nc --arg r "$repo" --arg k "$key" '{repo: $r, key: $k, lane: "needs-human", why: "a person posted HUMAN-STEP-DONE or RESUME on the thread"}')
        if cres=$("$JC" human-gate-close "$cb" 2>/dev/null); then
          STEPDONE=$((STEPDONE + 1))
          log "gate $id ($lane $repo $key): the step is done on ${tgt% *}#${tgt#* } since $asked; closed $(jq -r '.changed // 0' <<<"$cres" 2>/dev/null) needs-human gate(s), no default, nothing released"
        else
          log "gate $id ($lane $repo $key): the step is done, but POST /close failed; no default comment, nothing released, retried next tick"
        fi
        continue
      fi
    fi
    if [ "$lane" = plan ] && ! hgs_target "$repo" "$key" >/dev/null; then
      # A plan gate with no thread this lane can read (a product board, a
      # slice key) is never defaulted (BH-9581 refute review: wrong-data). The
      # client answers on the board, in plain words, and nothing here can see
      # that turn, so a default would overwrite an answer that may exist and
      # requeue a ticket that may be built already. The gate closes instead:
      # it leaves the open list and the digest, and the board triage owns the
      # answer. /close also closes this defaulted row (comment_posted 0).
      cb=$(jq -nc --arg r "$repo" --arg k "$key" '{repo: $r, key: $k, lane: "plan", why: "no thread this lane can read; the client answers on the board"}')
      if cres=$("$JC" human-gate-close "$cb" 2>/dev/null); then
        NOCHAN=$((NOCHAN + 1))
        log "gate $id ($lane $repo $key): no comment channel; closed $(jq -r '.changed // 0' <<<"$cres" 2>/dev/null) plan gate(s), no default, nothing released"
      else
        log "gate $id ($lane $repo $key): no comment channel, and POST /close failed; nothing released, retried next tick"
      fi
      continue
    fi
    # A tackler gate is asked on the console card alone, never on the ticket
    # thread, so "No reply by ..." on the thread is a false statement to the
    # client (BH-9581 refute review: wrong-data). It is /comment-posted 2, as a
    # gate with no channel. Its default "hold: keep it parked" releases nothing.
    if [ "$lane" != tackler ] && tgt=$(hgs_target "$repo" "$key"); then
      body="No reply by ${dl:0:10} ${dl:11:5} UTC, so we applied the default: $(_hg_one "$ans").

The question was: $(_hg_one "$q")"
      if ! hgs_post "${tgt% *}" "${tgt#* }" "$body"; then
        log "gate $id ($lane $repo $key): the default comment on ${tgt% *}#${tgt#* } failed; retried next tick, nothing released"
        continue
      fi
      posted=1
    else
      posted=2
    fi
    if ! "$JC" human-gate-comment-posted "$id" "$posted" >/dev/null 2>&1; then
      log "gate $id ($lane $repo $key): POST /comment-posted $posted failed; nothing released, retried next tick"
      continue
    fi
    [ "$posted" = 1 ] && POSTED=$((POSTED + 1))
    HG_ANSWERED_BY=default HG_REASON="$reason" hg_release "$lane" "$repo" "$key" "$ans" >/dev/null 2>"$H/logs/.human-gate-sweep.err"; rrc=$?
    if [ "$rrc" = 0 ]; then REL=$((REL + 1))
    else
      log "gate $id ($lane $repo $key): hg_release rc $rrc: $(head -1 "$H/logs/.human-gate-sweep.err" 2>/dev/null)"
      # The row is now defaulted (closed) and, with posted 1, the client read
      # "we applied the default". A release that did not run leaves the ticket
      # stalled with no open gate, so it is an alert, not only a sweep log line
      # (BH-9581 refute review).
      "$SELF/alert-line.sh" --project "$repo" --id "human-gate-release-$id" \
        "human-gate-sweep: gate $id ($lane $repo $key) is defaulted (comment_posted $posted) but hg_release rc $rrc did not release it; requeue $key by hand: $(head -1 "$H/logs/.human-gate-sweep.err" 2>/dev/null)" >/dev/null 2>&1
    fi
  done < <(jq -c '(.defaulted + .retry)[]' <<<"$out" 2>/dev/null)
fi

# ── 4. the reply intake ──────────────────────────────────────────────────────
# Fallback 20 of the settings row human_gate.reply_scan_max (GitHub reads per tick).
SCAN=$(_hg_setting human_gate.reply_scan_max) || SCAN=""
[[ "$SCAN" =~ ^[0-9]{1,3}$ ]] || SCAN=20
SCANNED=0 ANSWERED=0
open=$("$JC" human-gate-open 2>/dev/null); orc=$?
if [ "$orc" = 2 ]; then
  log "GET /api/human-gates/open answered 404 (not deployed yet); no reply read"
elif [ "$orc" != 0 ] || ! jq -e '(.gates | type) == "array"' >/dev/null 2>&1 <<<"$open"; then
  log "GET /api/human-gates/open failed (rc $orc); no reply read"
else
  # The answerable gates (lane not hold/parked), grouped by ticket: one read
  # per ticket, bounded by its oldest answerable gate's created_at.
  tickets=$(jq -c '[.gates[] | select(.lane != "hold" and .lane != "parked" and .lane != "conductor") | {id, repo, key, lane, reason, created_at}]
                   | group_by([.repo, .key]) | map({repo: .[0].repo, key: .[0].key, since: (map(.created_at) | min), gates: .})
                   | sort_by(.since) | .[]' <<<"$open" 2>/dev/null)
  while IFS= read -r tk; do
    [ -n "$tk" ] || continue
    [ "$SCANNED" -lt "$SCAN" ] || break
    repo=$(jq -r '.repo' <<<"$tk"); key=$(jq -r '.key' <<<"$tk"); since=$(jq -r '.since' <<<"$tk")
    tgt=$(hgs_target "$repo" "$key") || continue
    SCANNED=$((SCANNED + 1))
    grc=0; hgs_read "${tgt% *}" "${tgt#* }" "$since" "$HGS_TMP/answers.json" || grc=$?
    raw=$(cat "$HGS_TMP/answers.json" 2>/dev/null)
    [ "$grc" = 0 ] || { log "$repo $key: comments of ${tgt% *}#${tgt#* } unreadable; retried next tick"; continue; }
    # The needs-human gates of this ticket whose step a trusted person did on the
    # thread (hgs_step_done_jq after the oldest such gate): POST /close, so a
    # done step leaves the open list and the digest within one tick, not at
    # its deadline (BH-9581 refute review).
    nh_since=$(jq -r '[.gates[] | select(.lane == "needs-human") | .created_at] | min // empty' <<<"$tk")
    nd=0; sdrc=0
    [ -z "$nh_since" ] || { nd=$(hgs_step_done_jq "$nh_since" "${tgt% *}" <<<"$raw"); sdrc=$?; }
    if [ "$sdrc" = 2 ]; then
      log "$repo $key: not known if $nd may write to ${tgt% *}, so the done word on ${tgt% *}#${tgt#* } is not counted; the needs-human gate stays open, retried next tick"
    elif [ "$sdrc" = 0 ] && [ "${nd:-0}" != 0 ]; then
      cb=$(jq -nc --arg r "$repo" --arg k "$key" '{repo: $r, key: $k, lane: "needs-human", why: "a person posted HUMAN-STEP-DONE or RESUME on the thread"}')
      if cres=$("$JC" human-gate-close "$cb" 2>/dev/null); then
        STEPDONE=$((STEPDONE + $(jq -r '.changed // 0' <<<"$cres" 2>/dev/null || echo 0)))
        log "$repo $key: the step is done on ${tgt% *}#${tgt#* }; closed $(jq -r '.changed // 0' <<<"$cres" 2>/dev/null) needs-human gate(s)"
        tk=$(jq -c '.gates |= map(select(.lane != "needs-human"))' <<<"$tk")
      else
        log "$repo $key: the step is done, but POST /close failed; retried next tick"
      fi
    fi
    # One target per comment: the gate it names, or the ticket's only gate.
    # Then the newest comment per target gate.
    hits=$(jq -c --argjson tk "$tk" '
        ($tk.gates) as $g
        | [ .[]? | select((.created_at // "") >= $tk.since)
            | select((.user.type // "") != "Bot" and ((.user.login // "") | endswith("[bot]") | not))
            | select((.author_association // "") | test("^(OWNER|MEMBER|COLLABORATOR)$"))
            | ((.body // "") | split("\n")[0] | capture("^ANSWER(?: g-(?<id>[0-9]+))?:")) as $m
            | . as $c
            | (if $m.id then [$g[] | select((.id | tostring) == $m.id)]
               elif ($g | length) == 1 then $g else [] end) as $t
            | if ($t | length) == 1 and ($t[0].created_at <= $c.created_at) then {gate: $t[0], c: $c}
              elif ($m.id | not) and ($g | length) > 1 then {ambiguous: ($g | length), c: $c}
              else empty end ]
        | ([ .[] | select(.gate) ] | group_by(.gate.id) | map(sort_by(.c.created_at) | last) | .[]),
          ([ .[] | select(.ambiguous) ] | sort_by(.c.created_at) | last // empty | {ambiguous})' <<<"$raw" 2>/dev/null)
    while IFS= read -r hit; do
      [ -n "$hit" ] || continue
      if [ "$(jq -r '.ambiguous // empty' <<<"$hit")" != "" ]; then
        log "$repo $key: a plain ANSWER: with $(jq -r '.ambiguous' <<<"$hit") open gates; nothing answered (reply ANSWER g-<id>:)"
        continue
      fi
      gid=$(jq -r '.gate.id' <<<"$hit"); lane=$(jq -r '.gate.lane' <<<"$hit"); reason=$(jq -r '.gate.reason // ""' <<<"$hit")
      who=$(jq -r '.c.user.login // ""' <<<"$hit")
      ans=$(jq -r '.c.body' <<<"$hit" | sed -E '1s/^ANSWER( g-[0-9]+)?:[[:space:]]*//')
      ans=$(_hg_one "$ans"); ans="${ans:0:1000}"
      [[ "$gid" =~ ^[0-9]+$ ]] && [ -n "$ans" ] && [[ "$who" =~ ^[A-Za-z0-9-]+$ ]] || continue
      res=$("$JC" human-gate-answer "$(jq -nc --argjson id "$gid" --arg a "$ans" '{id: $id, answer: $a, by: "reply"}')" 2>/dev/null) \
        || { log "$repo $key: POST /answer for gate $gid failed; retried next tick"; continue; }
      n=$(jq -r '.changed // 0' <<<"$res" 2>/dev/null)
      [ "${n:-0}" != 0 ] || continue
      ANSWERED=$((ANSWERED + n))
      HG_ANSWERED_BY=reply HG_REASON="$reason" HG_ANSWERER="$who@users.noreply.github.com" HG_GATE_ID="$gid" \
        hg_release "$lane" "$repo" "$key" "$ans" >/dev/null 2>"$H/logs/.human-gate-sweep.err"; rrc=$?
      log "$repo $key: answered by $who on the thread ($lane); release rc $rrc, gate $gid $(head -1 "$H/logs/.human-gate-sweep.err" 2>/dev/null)"
    done <<<"$hits"
  done <<<"$tickets"
fi
rm -f "$H/logs/.human-gate-sweep.err"
log "defaulted $DEF, posted $POSTED, released $REL, retry $RETRY, more=$MORE, replied $REPLIED, nochannel $NOCHAN, stepdone $STEPDONE; replies: scanned $SCANNED, answered $ANSWERED"
exit 0
