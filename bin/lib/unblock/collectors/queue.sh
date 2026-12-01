#!/bin/bash
# shellcheck shell=bash
# bin/lib/unblock/collectors/queue.sh — the queue family's stall collector for
# the unblock agent (BH-7723, UNB-1). Sourced, never run. On source it only
# loads bin/lib/unblock/prr.sh (functions only) and defines functions.
#
# It READS and prints JSONL stall records. It makes 0 model calls, and its one
# write is the change gate's commit of change marks (BH-10197).
# Every GitHub call is `gh_rest GET` (the caller sources bin/lib/gh-rest.sh and
# arms the identity). The other inputs are read through functions the caller
# may have loaded: vd_standing (bin/lib/verdicts.sh), mc_attempt_has and
# mc_requeued_mark (bin/lib/mc/), setting_get (bin/lib/jobs/settings.sh). A
# function that is not loaded makes its field null (unknown), never false.
#
#   ub_collect_queue <project> <owner/repo>
#     The UNB-0 collector entry: bin/lib/unblock/collect.sh (ubc_collect)
#     sources this file in a subshell and calls ub_collect_<family> with these
#     two args. When gh_rest or vd_standing is not loaded yet it sources
#     $HARNESS/bin/lib/gh-rest.sh and bin/lib/verdicts.sh (the tick loads
#     neither). Prints the stall records of one repo, then rc 0. rc 1 only with no
#     $HARNESS/$H (D43) or a bad slug. A list that was not read prints one
#     {kind:"queue-unreadable", project, repo, input} record: an unread list is
#     never "nothing stalled". Two record kinds:
#
#     pr-ejected (U1, U2, U3): one per member of a merge batch draft that
#       failed (batch_state "failed" or "dead_shards") inside the window, while
#       the member is open and unmerged now. Fields: kind, project, repo, pr,
#       subject ("<repo>#<n>"), head (now), draft, batch_state, culprit (the one
#       culprit when the batch failed with exactly one, else null),
#       culprit_count, failed_paths, fail_lines (at most 40), own_ci
#       (green|red|running|none, from the tool's head_ci), verdict_on_head
#       (the standing word, "none" when nothing stands, null unread),
#       mergeable_state, ejected_on_head, requeued_on_head (bool, null
#       unknown), labels, stall_at (the draft's closed_at), truncated,
#       inputs_unreadable.
#     pr-approved-idle (U4): one per open, non-draft PR outside the queue
#       (no merge-queue, queued or checking label) with a MERGE or
#       MERGE-WITH-NOTES row standing on its head. Fields: kind, project,
#       repo, pr, subject, head, verdict_on_head, verdict_at,
#       verdict_has_notes, idle_min, approved_idle_min, standing_approval (the
#       row's value, "none" with no row, null unread), mergeable_state, checks
#       (green|running|red|none), changes_requested_open, touches_tests,
#       labels, stall_at (verdict_at), truncated, inputs_unreadable.
#
#     BH-8390 (UNB-7), three more:
#     pr-ejected on a FAILED batch also carries (bin/lib/unblock/signals.sh):
#       signals [{class, check, tokens}] (reg cat map pdb trace suite unread),
#       owned, signal (the first owned class), owns_failure (true, false only
#       when the whole diff was read and every signal is decidable, else
#       null), owners (the listed PRs that own a signal), owner_count,
#       trace_own_new, fix_brief, ticket (BH-<n> from ticket/bh-<n>),
#       fixrounds (pr_attempt_count kind fixround, null unread) and
#       fixround_max (UNBLOCK_FIXROUND_MAX). Per listed PR it reads
#       pulls/<n> and pulls/<n>/files (with the patches), and greps the hub
#       checkout's copy of each failing suite for the PR's file names.
#     pr-empty-block (U13-EMPTY, U13-EMPTY-CARD): one per open PR that
#       logs/lead-review-land.log says got a BLOCK report with no `- [BLOCK`
#       line. Fields: pr, head (now), logged_head12, head_current,
#       request_id (the newest), empty_blocks (lines for that PR and head),
#       verdict_on_head, priority (UNBLOCK_RERQ_PRIORITY), notes and
#       empty_block_max (UNBLOCK_EMPTY_BLOCK_MAX).
#     pr-verdict-old-head (U13-RESTAMP): an open PR outside the queue with
#       nothing standing on its head while its newest lead/human verdict is a
#       MERGE or MERGE-WITH-NOTES on an older head. Fields: old_head,
#       old_verdict, lead_request_open (null unread), lead_request_id (the
#       matched open request's id; null when none matched, the list was
#       unread, or the match has no id: BH-9446), idle_min (since the head
#       commit), restamp_idle_min (UNBLOCK_RESTAMP_IDLE_MIN), request_id
#       "none" (act.sh: no reset, a new request), priority.
#
#     A sub-read that fails sets its field to null and names it in
#     inputs_unreadable. Open PRs whose verdict was not read print one
#     {kind:"queue-unreadable", input:"verdicts", prs:[...]} record. A full page of 100 sets truncated:true on every
#     record of that list; a capped per-PR read is null, never "none found".
#
#   ubq_batch_drafts <owner/repo> <tmpdir>
#     The closed, unmerged mergify[bot] drafts on mergify/merge-queue/* closed
#     inside the window, as JSONL {draft, closed_at, truncated}. rc 1 unread.
#   ubq_batch_failure <owner/repo> <draft>
#     THE ONE SEAM to the #7714 batch_failure MCP tool: runs its handler from
#     $HARNESS/mcp/tools/batch-failure.mjs with node and prints its
#     structuredContent. rc 1 when the tool file, node or the console config is
#     missing, the answer isError, or it does not parse as an object.
#     The seam env (BH-8748), set for the node call only: HARNESS_CONSOLE_URL
#     (from CONSOLE_URL when unset) and HARNESS_MCP_GITHUB_TOKEN (when unset,
#     minted per call by `bin/gh-token.sh --read <owner/repo>`, so any repo
#     works). On rc 1 it sets UBQ_BF_REASON to one code, never node's text:
#       lane defects (one cause for every draft): no-harness-root,
#         tool-missing, node-missing, module-missing, console-url-missing,
#         github-token-missing;
#       per draft: precheck:<code>, tool-error[:<code>], bad-output,
#         tool-crash.
#     A per-draft failure (BH-10650) is collected per reason (`unknown` when
#     the seam set none). After the drafts loop ONE queue-unreadable record is
#     printed per reason: subject "queue:<repo>:batch_failure:<reason>" (no
#     draft number), head "window:<UTC bucket start>" (UNBLOCK_UNREAD_BUCKET_H,
#     so one U12 key and one card per reason per bucket however the draft set
#     changes), input "batch_failure:<first draft>", reason, drafts:[...], count.
#     GONE (BH-10650): a reply {gone:true} (the tool proved the repo readable
#     and the closed draft, or its head, answers 404) drops the draft with one
#     "UBQ_GONE <repo> draft <n> (<reason>)" log line: no record, no card, no
#     model call. A lane defect stops the reads for
#     that repo and prints ONE record after the drafts loop:
#     {kind:"queue-unreadable", project, repo, input:"batch_failure:<first>",
#      subject_kind:"lane", subject:"queue:<repo>:batch_failure", reason,
#      lane_defect:true, seam_file:"mcp/tools/batch-failure.mjs",
#      drafts:[...]}. The tick folds it into one ALERT
#     (bin/lib/unblock/seam-defect.sh), never a card per draft.
#     A REFUSED TOKEN (2026-11-28): per-draft reason tool-error:github_http_401,
#     _403 or _404. The closed list just returned that draft, so GitHub did
#     not lose it: it refused the token of this read (401 = not valid, 403 or
#     404 = it can not see the repo). The other drafts are still read. After
#     the drafts loop ONE record per cause is printed, with the same shape as
#     the lane-defect record: reason "token-refused:github_http_<code>",
#     input "batch_failure:<first refused draft>", lane_defect:true, drafts.
#     project-3 had 8 cards and 5 "NEEDS OPERATOR" alerts for 8 passed batches that
#     day; cromford had 31 such reads with 401.
#   ubq_drop_own < JSONL
#     Drops every record that carries a `<!-- tackler:` marker in any string,
#     or a `staff:` label: the agent never acts on its own trail.
#
# Knobs (env, set from the lane registry; code defaults are the fallbacks):
#   UNBLOCK_BATCH_WINDOW_H (6)      the drafts read, in hours
#   UNBLOCK_UNREAD_BUCKET_H (24)    the U12 key bucket of a grouped unreadable record
#   UNBLOCK_APPROVED_IDLE_MIN (20)  copied into approved_idle_min for U4
#   UNBLOCK_FIXROUND_MAX (2)        copied into fixround_max (U13 fix rounds)
#   UNBLOCK_LEAD_LOG_LINES (2000)   the lead-review-land.log lines read
#   UNBLOCK_RERQ_PRIORITY (900)     the lead request priority U13 asks for
#   UNBLOCK_RESTAMP_IDLE_MIN (20)   copied into restamp_idle_min
#   UNBLOCK_EMPTY_BLOCK_MAX (1)     copied into empty_block_max (U13-EMPTY re-requests)
#   UNBLOCK_SIGNAL_LINES (8)        failure lines kept per signal and in a brief
#   UNBLOCK_BRIEF_MAX_CHARS (1800)  the longest fix_brief
#   UNBLOCK_PATCH_MAX_CHARS (20000) the patch text kept per file for ownership
# Clock seam: UNBLOCK_NOW (epoch seconds).
#
# THE STEP (BH-10158): lane.unblock.gh_source (bin/lib/unblock/prr.sh).
#   ubp_read (the PR record in step record, a miss reads GitHub): the open
#   list (<repo>#open@queue), each pulls/<n> (<repo>#<n>@pull:ejected,
#   :owners, :approved, :empty-block) and the CI word of a head (<repo>#<n>@ci,
#   _ubq_checks's word from prr_ci_state).
#   ubp_cached (step record: served while the head is the same and no `pr`
#   wake came): the closed list (repo-wide key) and pulls/<n>/reviews.
#   Step record only: pulls/<n>/files is pr_record_files and the head commit
#   time is pr_record_head_commit_time (each reads GitHub once per head).
#   Stay on GitHub in every step: _ubq_owners's files WITH patches and
#   ubq_batch_failure (the record holds neither).
#
# THE CHANGE GATE (BH-10197, bin/lib/unblock/change-gate.sh, site queue). After
# the open list, one check per tick for the PRs the U4 loop reads (issue =
# <n> from a ticket/bh-<n> branch). In step record a PR that is not due takes
# changes_requested_open (cr), touches_tests (tt) and the head commit time
# (cdate) from its unblock_change_marks row: no reviews, files or commit read.
# A field the row lacks is read alone. The verdict, mergeable_state, the CI
# word and every clock field are read each tick, so the records do not change.
# A failed check in step record is one queue-unreadable record with input
# change-gate, and no pr-approved-idle or pr-verdict-old-head record for that
# repo this tick (unknown, never unchanged). One commit per tick stores the
# marks of the PRs whose gated reads all succeeded. Steps off and shadow read
# every PR as before.
# gh-rest: no-graphql

# The record reads (BH-10158). No lib: today's GitHub reads.
# shellcheck source=bin/lib/unblock/prr.sh
. "${BASH_SOURCE[0]%/*}/../prr.sh" 2>/dev/null || true
declare -F ubp_read >/dev/null || ubp_read() { local o="$2" g="$4"; shift 5; "$g" "$o" "$@"; }
declare -F ubp_cached >/dev/null || ubp_cached() { shift 5; "$@"; }
_ubq_step() { if declare -F ubp_step >/dev/null; then ubp_step; else echo off; fi; }
# The change gate (BH-10197). No lib: every PR is read (step off).
# shellcheck source=bin/lib/unblock/change-gate.sh
. "${BASH_SOURCE[0]%/*}/../change-gate.sh" 2>/dev/null || true
if ! declare -F ubg_check >/dev/null; then
  ubg_check() { return 3; }; ubg_skip() { return 1; }; ubg_stored() { return 1; }; ubg_fresh() { return 1; }
  ubg_put() { :; }; ubg_commit() { :; }; ubg_log() { :; }
fi

# The GitHub side of each read (prr_read's github-fn, or ubp_cached's cmd).
_ubq_pull_gh() { gh_rest GET "repos/$2/pulls/$3" > "$1" 2>/dev/null; }
_ubq_open_gh() { gh_rest GET "repos/$2/pulls?state=open&per_page=100" > "$1"; }
_ubq_get() { gh_rest GET "$2" > "$1"; }
# _ubq_ci_gh <file> <slug> <n> <head> — {"word": _ubq_checks of the check-runs}.
_ubq_ci_gh() {
  local w rc=0
  gh_rest GET "repos/$2/commits/$4/check-runs?per_page=100" > "$1.raw" || rc=$?
  if [ "$rc" = 0 ] && w=$(_ubq_checks "$1.raw"); then printf '{"word":%s}\n' "$w" > "$1"
  elif [ "$rc" = 0 ]; then rc=1; fi
  rm -f "$1.raw"
  return "$rc"
}

_ubq_root() { printf '%s' "${HARNESS:-${H:-}}"; }
_ubq_now() { printf '%s' "${UNBLOCK_NOW:-$(date -u +%s)}"; }
_ubq_int() { # _ubq_int <value> <default>
  case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac
}

ubq_batch_drafts() {
  local slug="$1" d="$2" f win
  f="$d/closed.json"
  ubp_cached "$slug" - - closed-list "$f" _ubq_get "$f" "repos/$slug/pulls?state=closed&sort=updated&direction=desc&per_page=100" || return 1
  jq -e 'type == "array"' "$f" >/dev/null 2>&1 || return 1
  win=$(_ubq_int "${UNBLOCK_BATCH_WINDOW_H:-}" 6)
  jq -c --argjson now "$(_ubq_now)" --argjson win "$win" '
    (length >= 100) as $t
    | .[] | select(.user.login == "mergify[bot]" and ((.head.ref // "") | startswith("mergify/merge-queue/"))
                   and .merged_at == null and (.closed_at | type) == "string"
                   and ((.closed_at | fromdateiso8601) >= ($now - $win * 3600)))
    | {draft: .number, closed_at, truncated: $t}' "$f"
}

# node gets the tool path, the repo and the draft as arguments, never inside
# the program text. The tool's own console config comes from the environment
# (mcp/lib/config.mjs), as it does for the MCP server. On a failure the shim
# writes ONE stderr line `ubq-reason: <code>` and exits 1. It writes only the
# code, never a message: a message can carry a URL.
_UBQ_BF_JS='
import { pathToFileURL } from "node:url";
import { dirname, join } from "node:path";
const [tool, repo, draft] = process.argv.slice(1);
const fail = (code) => { process.stderr.write("ubq-reason: " + code + "\n"); process.exit(1); };
const word = (c) => (typeof c === "string" && /^[a-z0-9_-]{1,48}$/.test(c) ? c : "");
// The code part of a tool text: `invalid_arguments: repo` -> invalid_arguments.
// A text that is not a code (spaces, JSON) fails word() and gives "".
const head = (s) => (typeof s === "string" ? s.split(":")[0] : "");
let mod, cfgmod;
try {
  mod = await import(pathToFileURL(tool).href);
  cfgmod = await import(pathToFileURL(join(dirname(tool), "..", "lib", "config.mjs")).href);
} catch (e) { fail(e && e.code === "ERR_MODULE_NOT_FOUND" ? "module-missing" : "tool-crash"); }
const t = (mod.tools || []).find((x) => x.name === "batch_failure");
if (!t) fail("tool-missing");
const args = { repo, draft: Number(draft) };
let ctx;
try { ctx = { cfg: cfgmod.loadConfig(process.env) }; }
catch (e) { fail(cfgmod.ConfigError && e instanceof cfgmod.ConfigError ? "console-url-missing" : "tool-crash"); }
let r;
try {
  const pc = t.precheck ? await t.precheck(args, ctx) : null;
  if (pc) fail("precheck:" + (word(head(String(pc))) || "refused"));
  r = await t.handler(args, ctx);
} catch (e) { fail("tool-crash"); }
const sc = r && r.structuredContent;
if (r && r.isError) {
  // The tool fails with fail(t) (mcp/tools/batch-failure.mjs): the code is the
  // text of content[0], and there is no structuredContent. Its notFound reply
  // carries the code in structuredContent.error instead. Read both.
  const txt = Array.isArray(r.content) && r.content[0] ? r.content[0].text : "";
  const c = word(sc && sc.error) || word(head(txt));
  if (c === "github_auth_not_configured") fail("github-token-missing");
  fail(c ? "tool-error:" + c : "tool-error");
}
if (!sc) fail("bad-output");
process.stdout.write(JSON.stringify(sc));
'

# The reasons that are one cause for every draft of a repo (BH-8748): the
# collector folds them into one lane-defect record, never one per draft.
_UBQ_LANE_DEFECTS=" no-harness-root tool-missing node-missing module-missing console-url-missing github-token-missing "
_ubq_lane_defect() { case "$_UBQ_LANE_DEFECTS" in *" $1 "*) return 0 ;; esac; return 1; }
# _ubq_token_refused <reason>: prints 401, 403 or 404 and returns 0 when the
# reason is GitHub's refusal of the read's token; rc 1 for any other reason.
_ubq_token_refused() {
  case "${1:-}" in
    tool-error:github_http_401|tool-error:github_http_403|tool-error:github_http_404) printf '%s' "${1##*_}" ;;
    *) return 1 ;;
  esac
}

ubq_batch_failure() {
  local h tool out err tok code rc=0
  UBQ_BF_REASON=""
  h=$(_ubq_root); [ -n "$h" ] || { UBQ_BF_REASON=no-harness-root; return 1; }
  tool="$h/mcp/tools/batch-failure.mjs"
  [ -r "$tool" ] || { UBQ_BF_REASON=tool-missing; return 1; }
  command -v node >/dev/null 2>&1 || { UBQ_BF_REASON=node-missing; return 1; }
  # The seam env (BH-8748), for the node call only: the console URL from the
  # lane's CONSOLE_URL, and a per-run App token for THIS repo. An operator-set
  # value wins. A failed mint is not a pre-check: the tool then answers
  # github_auth_not_configured, which is the reason.
  tok="${HARNESS_MCP_GITHUB_TOKEN:-}"
  if [ -z "$tok" ] && [ -x "$h/bin/gh-token.sh" ]; then
    tok=$("$h/bin/gh-token.sh" --read "$1" 2>/dev/null | head -n1) || tok=""
  fi
  err=$(mktemp "${TMPDIR:-/tmp}/ubq-bf.XXXXXX") || { UBQ_BF_REASON=tool-crash; return 1; }
  out=$(HARNESS_CONSOLE_URL="${HARNESS_CONSOLE_URL:-${CONSOLE_URL:-}}" HARNESS_MCP_GITHUB_TOKEN="$tok" \
        node --input-type=module -e "$_UBQ_BF_JS" "$tool" "$1" "$2" 2>"$err") || rc=$?
  code=$(sed -n 's/^ubq-reason: //p' "$err" 2>/dev/null | head -n1)
  rm -f "$err"
  if [ "$rc" != 0 ]; then
    [[ $code =~ ^[a-z0-9_:-]{1,64}$ ]] || code=tool-crash
    UBQ_BF_REASON=$code
    return 1
  fi
  jq -e 'type == "object"' >/dev/null 2>&1 <<< "$out" || { UBQ_BF_REASON=bad-output; return 1; }
  printf '%s\n' "$out"
}

ubq_drop_own() {
  jq -c 'select(([.. | strings | select(contains("<!-- tackler:"))] | length) == 0
                and ([(.labels // [])[] | strings | select(startswith("staff:"))] | length) == 0)'
}

# _ubq_verdict <slug> <num> <head>: prints "<word>\t<created_at>"; "none" when
# nothing stands; rc 1 (unknown) when the read failed or no reader is loaded.
_ubq_verdict() {
  local line rc=0
  type vd_standing >/dev/null 2>&1 || return 1
  line=$(vd_standing "$1" "$2" "$3") || rc=$?
  case "$rc" in
    0) printf '%s\t%s\n' "$(cut -f1 <<< "$line")" "$(cut -f4 <<< "$line")" ;;
    1) printf 'none\t\n' ;;
    *) return 1 ;;
  esac
}

# _ubq_mc <kind> <key> <head>: true|false|null.
_ubq_mc() {
  local rc=0 v
  case "$1" in
    ejected)
      type mc_attempt_has >/dev/null 2>&1 || { echo null; return; }
      mc_attempt_has "ejected $2 $3" >/dev/null 2>&1 || rc=$?
      case "$rc" in 0) echo true ;; 1) echo false ;; *) echo null ;; esac ;;
    requeued)
      type mc_requeued_mark >/dev/null 2>&1 || { echo null; return; }
      v=$(mc_requeued_mark "$2" "$3" 2>/dev/null) || { echo null; return; }
      if [ -n "$v" ]; then echo true; else echo false; fi ;;
  esac
}

# _ubq_unreadable <project> <slug> <input> [reason]: a non-empty reason rides
# on the record as `reason` (BH-8748).
_ubq_unreadable() { jq -nc --arg p "$1" --arg r "$2" --arg i "$3" --arg why "${4:-}" '{kind: "queue-unreadable", project: $p, repo: $r, input: $i,
  subject_kind: "lane", subject: ("queue:" + $r + ":" + $i)} + (if $why != "" then {reason: $why} else {} end)'; }
# _ubq_seam_record <project> <slug>: the ONE record for a lane defect of the
# batch_failure seam (BH-8748), with every draft it left unread. The tick folds
# it into one ALERT (bin/lib/unblock/seam-defect.sh), never a card per draft.
_ubq_seam_record() {
  jq -nc --arg p "$1" --arg r "$2" --arg i "batch_failure:$_UBQ_SEAM_FIRST" --arg why "$_UBQ_SEAM_DEAD" \
    --argjson drafts "$(printf '%s\n' "${_UBQ_SEAM_DRAFTS[@]+"${_UBQ_SEAM_DRAFTS[@]}"}" | jq -Rsc 'split("\n") | map(select(. != "") | tonumber)')" \
    '{kind: "queue-unreadable", project: $p, repo: $r, input: $i, subject_kind: "lane",
      subject: ("queue:" + $r + ":batch_failure"), reason: $why, lane_defect: true,
      seam_file: "mcp/tools/batch-failure.mjs", drafts: $drafts}'
}
# _ubq_refused_records <project> <slug>: ONE record per HTTP code for the
# drafts whose read GitHub refused (_UBQ_REFUSED entries "<code> <draft>").
# The record has the lane-defect shape, so the tick folds it into one ALERT
# per project and cause per window (bin/lib/unblock/seam-defect.sh).
_ubq_refused_records() {
  local code e list first
  for code in 401 403 404; do
    list=()
    for e in "${_UBQ_REFUSED[@]+"${_UBQ_REFUSED[@]}"}"; do
      [ "${e%% *}" = "$code" ] && list+=("${e#* }")
    done
    [ "${#list[@]}" -gt 0 ] || continue
    first=${list[0]}
    jq -nc --arg p "$1" --arg r "$2" --arg i "batch_failure:$first" --arg why "token-refused:github_http_$code" \
      --argjson drafts "$(printf '%s\n' "${list[@]}" | jq -Rsc 'split("\n") | map(select(. != "") | tonumber)')" \
      '{kind: "queue-unreadable", project: $p, repo: $r, input: $i, subject_kind: "lane",
        subject: ("queue:" + $r + ":batch_failure"), reason: $why, lane_defect: true,
        seam_file: "mcp/tools/batch-failure.mjs", drafts: $drafts}'
  done
}
# _ubq_unread_records <project> <slug>: ONE record per reason for the drafts
# whose batch_failure read failed (_UBQ_UNREAD entries "<reason> <draft>"),
# reasons in first-seen order (BH-10650). The subject names the reason, not a
# draft. `head` is "window:<UTC start of the bucket>", one bucket per
# UNBLOCK_UNREAD_BUCKET_H hours counted from the epoch (24 = the UTC day), so
# U12 (key: repo, subject, head, kind; the ledger keeps a key 180 days) makes
# one card per repo and reason per bucket. A draft joining the set, a draft
# ageing out of UNBLOCK_BATCH_WINDOW_H or a flaky reason on other drafts keeps
# the key; the next bucket gets a new key, so a lasting cause is never
# silenced for 180 days. The drafts and count ride in the record.
_ubq_unread_records() {
  local e s why list first dup bucket seen=()
  bucket=$(_ubq_int "${UNBLOCK_UNREAD_BUCKET_H:-}" 24)
  [ "$bucket" -ge 1 ] || bucket=24
  for e in "${_UBQ_UNREAD[@]+"${_UBQ_UNREAD[@]}"}"; do
    why=${e% *}   # the draft number is the last word; a reason may hold spaces
    dup=0
    for s in "${seen[@]+"${seen[@]}"}"; do [ "$s" = "$why" ] && { dup=1; break; }; done
    [ "$dup" = 0 ] || continue
    seen+=("$why")
    list=()
    for e in "${_UBQ_UNREAD[@]}"; do [ "${e% *}" = "$why" ] && list+=("${e##* }"); done
    first=${list[0]}
    jq -nc --arg p "$1" --arg r "$2" --arg i "batch_failure:$first" --arg why "$why" \
      --argjson now "$(_ubq_now)" --argjson bucket "$bucket" \
      --argjson drafts "$(printf '%s\n' "${list[@]}" | jq -Rsc 'split("\n") | map(select(. != "") | tonumber)')" \
      '{kind: "queue-unreadable", project: $p, repo: $r, input: $i, subject_kind: "lane",
        subject: ("queue:" + $r + ":batch_failure:" + $why), reason: $why,
        head: ("window:" + (((($now / ($bucket * 3600)) | floor) * $bucket * 3600) | todateiso8601)),
        drafts: $drafts, count: ($drafts | length)}'
  done
}
# _ubq_log <text>: the tick's log (ubt_log) when the caller defines it, else stderr.
_ubq_log() { if declare -F ubt_log >/dev/null; then ubt_log "$*"; else printf '%s\n' "$*" >&2; fi; }
# _ubq_unreadable_pr <project> <slug> <input> <num>: the same marker for one
# PR (subject_kind pr), so a read that failed is a stall record, never silence.
_ubq_unreadable_pr() {
  jq -nc --arg p "$1" --arg r "$2" --arg i "$3" --argjson n "$4" \
    '{kind: "queue-unreadable", project: $p, repo: $r, input: $i, pr: $n, subject: "\($r)#\($n)", subject_kind: "pr"}'
}

_ubq_ejected() { # _ubq_ejected <project> <slug> <tmpdir> <draft json>
  local proj="$1" slug="$2" d="$3" dj="$4" draft bf n pf h head mstate labels open v vword ej rq unread
  draft=$(jq -r .draft <<< "$dj")
  bf="$d/bf-$draft.json"
  # BH-8748: after a lane defect no draft of this repo is read; it is listed.
  if [ -n "${_UBQ_SEAM_DEAD:-}" ]; then _UBQ_SEAM_DRAFTS+=("$draft"); return 0; fi
  UBQ_BF_REASON=""
  if ! ubq_batch_failure "$slug" "$draft" > "$bf"; then
    if _ubq_lane_defect "${UBQ_BF_REASON:-}"; then
      _UBQ_SEAM_DEAD=$UBQ_BF_REASON _UBQ_SEAM_FIRST=$draft
      _UBQ_SEAM_DRAFTS+=("$draft")
    elif _ubq_token_refused "${UBQ_BF_REASON:-}" >/dev/null; then
      # no card for this draft: one record per cause after the loop
      _UBQ_REFUSED+=("$(_ubq_token_refused "$UBQ_BF_REASON") $draft")
    else
      # no card per draft: one record per reason after the loop (BH-10650)
      _UBQ_UNREAD+=("${UBQ_BF_REASON:-unknown} $draft")
    fi
    return 0
  fi
  # BH-10650: GitHub no longer serves this closed Mergify draft (the tool
  # proved the repo readable). Nothing to unblock: one log line, no record.
  if jq -e 'type == "object" and .gone == true' "$bf" >/dev/null 2>&1; then
    _ubq_log "UBQ_GONE $slug draft $draft ($(jq -r '.reason // "gone"' "$bf" 2>/dev/null))"
    return 0
  fi
  jq -e '.batch_state == "failed" or .batch_state == "dead_shards"' "$bf" >/dev/null 2>&1 || return 0
  # BH-8390: on a red batch, what failed and which member owns it.
  local sigf="$d/sig-$draft.json" ownf ownj owners fr frmax
  echo null > "$sigf"
  if jq -e '.batch_state == "failed"' "$bf" >/dev/null 2>&1 && declare -F ub_signals_classify >/dev/null; then
    if ! { ub_signals_classify "$(_ubq_int "${UNBLOCK_SIGNAL_LINES:-}" 8)" < "$bf" > "$sigf" 2>/dev/null \
           && jq -e 'type == "array"' "$sigf" >/dev/null 2>&1; }; then
      echo null > "$sigf"; _ubq_unreadable "$proj" "$slug" "signals:$draft"
    fi
  fi
  owners=null
  if [ "$(cat "$sigf")" != null ]; then
    _ubq_owners "$slug" "$d" "$bf" "$sigf" "$draft"
    owners=$(jq -sc '[.[] | select(.owns == true) | .pr]' "$d"/own-"$draft"-*.json 2>/dev/null) || owners=null
  fi
  frmax=$(_ubq_int "${UNBLOCK_FIXROUND_MAX:-}" 2)
  for n in $(jq -r '.prs[]?.pr | numbers' "$bf"); do
    unread=()
    pf="$d/pull-$n.json"
    head=null mstate=null labels=null
    if { [ -s "$pf" ] || ubp_read "$slug#$n@pull:ejected" "$pf" ub_pull_record _ubq_pull_gh ub_pull_norm "$slug" "$n" labels,mergeable_state; } \
       && jq -e 'type == "object"' "$pf" >/dev/null 2>&1; then
      open=$(jq -r '.state == "open" and (.merged // false) == false' "$pf")
      [ "$open" = true ] || continue
      head=$(jq -c '.head.sha // null' "$pf"); mstate=$(jq -c '.mergeable_state // null' "$pf")
      labels=$(jq -c '[.labels[]?.name]' "$pf")
    else
      unread+=(pull)
    fi
    vword=null ej=null rq=null
    if [ "$head" != null ]; then
      h=$(jq -r . <<< "$head")
      if v=$(_ubq_verdict "$slug" "$n" "$h"); then vword=$(jq -Rc 'split("\t")[0]' <<< "$v"); else unread+=(verdict); fi
      ej=$(_ubq_mc ejected "$slug#$n" "$h"); rq=$(_ubq_mc requeued "$slug#$n" "$h")
    fi
    jq -e '.complete == true' "$bf" >/dev/null 2>&1 || unread+=(batch_failure)
    ownf="$d/own-$draft-$n.json"; ownj=null; fr=null
    if [ -s "$ownf" ]; then
      ownj=$(jq -c '{owned, signal, owns_failure: .owns, trace_own_new, fix_brief: .brief, ticket}' "$ownf" 2>/dev/null) || ownj=null
      [ "$(jq -r '.files_read' "$ownf" 2>/dev/null)" = true ] || unread+=(files)
      fr=$(_ubq_fixrounds "$slug" "$n")
      [ "$fr" = null ] && unread+=(fixrounds)
    fi
    jq -c --arg proj "$proj" --arg slug "$slug" --argjson n "$n" --argjson head "$head" --argjson dj "$dj" \
      --argjson mstate "$mstate" --argjson labels "$labels" --argjson v "$vword" --argjson ej "$ej" --argjson rq "$rq" \
      --argjson sig "$(cat "$sigf")" --argjson own "$ownj" --argjson owners "$owners" --argjson fr "$fr" --argjson frmax "$frmax" \
      --argjson unread "$(printf '%s\n' "${unread[@]+"${unread[@]}"}" | jq -Rsc 'split("\n") | map(select(. != ""))')" '
      def ci: if type == "object" then (.state // .conclusion) else . end | ascii_downcase? // null
        | if . == null or . == "" or . == "none" then "none"
          elif IN("success", "green", "passed") then "green"
          elif IN("pending", "running", "in_progress", "queued", "expected", "waiting") then "running"
          else "red" end;
      def num: if type == "object" then .pr // .number else . end;
      (.complete == true) as $ok
      | ((.culprits // []) | map(num)) as $cul
      | (.prs[] | select(.pr == $n)) as $m
      | {kind: "pr-ejected", project: $proj, repo: $slug, pr: $n, subject: "\($slug)#\($n)", head: $head,
         draft: $dj.draft,
         batch_state: (if $ok then .batch_state else null end),
         culprit: (if $ok and .batch_state == "failed" and ($cul | length) == 1 then $cul[0] else null end),
         culprit_count: (if $ok then ($cul | length) else null end),
         failed_paths: ([.failed_checks[]?.paths[]?] | unique),
         fail_lines: ([.failed_checks[]?.lines[]?] | .[0:40]),
         own_ci: (if $ok then ($m.head_ci | ci) else null end),
         verdict_on_head: $v, mergeable_state: $mstate,
         ejected_on_head: $ej, requeued_on_head: $rq, labels: $labels,
         stall_at: $dj.closed_at, truncated: $dj.truncated, inputs_unreadable: $unread}
      + (if $sig == null then {} else
          ($own // {owned: null, signal: null, owns_failure: null, trace_own_new: null, fix_brief: null, ticket: null}) as $o
          | {signals: [$sig[] | {class, check, tokens}], owned: $o.owned, signal: $o.signal,
             owns_failure: $o.owns_failure, owners: $owners,
             owner_count: (if $owners == null then null else ($owners | length) end),
             trace_own_new: $o.trace_own_new, fix_brief: $o.fix_brief,
             ticket: $o.ticket, fixrounds: $fr, fixround_max: $frmax} end)' "$bf"
  done
}

# _ubq_fixrounds <slug> <num>: the PR's fix rounds across every head
# (pr_attempt_count, kind fixround: the kind bin/lib/br/record.sh writes; the
# worker matches it exactly), or null when not loaded or unread.
_ubq_fixrounds() {
  local n rc=0
  type pr_attempt_count >/dev/null 2>&1 || { echo null; return; }
  n=$(pr_attempt_count "$1" "$2" fixround 2>/dev/null) || rc=$?
  case "$rc:$n" in 0:[0-9]*|2:[0-9]*) echo "$n" ;; *) echo null ;; esac
}

# _ubq_suite_reads <signals-file> <files-file>: {<suite>: [member files its
# text names]} for each `suite` signal token the hub checkout carries (the
# suite's inputs). {} when the files were not read.
_ubq_suite_reads() {
  local root suite f out='{}' hit
  root=$(_ubq_root)
  jq -e 'type == "array"' "$2" >/dev/null 2>&1 || { echo '{}'; return; }
  while IFS= read -r suite; do
    [ -n "$suite" ] && [[ $suite =~ ^tests/[A-Za-z0-9._/-]+\.sh$ ]] && [ -r "$root/$suite" ] || continue
    hit='[]'
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      grep -qF -- "$f" "$root/$suite" 2>/dev/null && hit=$(jq -c --arg f "$f" '. + [$f]' <<< "$hit")
    done < <(jq -r '.[].filename // empty' "$2")
    out=$(jq -c --arg s "$suite" --argjson h "$hit" '. + {($s): $h}' <<< "$out")
  done < <(jq -r '.[] | select(.class == "suite") | .tokens[]' "$1" | sort -u)
  printf '%s\n' "$out"
}

# _ubq_owners <slug> <tmpdir> <bf-file> <signals-file> <draft>: one
# own-<draft>-<n>.json per listed PR (ub_signals_own plus pr, ticket and
# files_read). The pull is read into pull-<n>.json, which _ubq_ejected reuses.
_ubq_owners() {
  local slug="$1" d="$2" bf="$3" sigf="$4" draft="$5" n pf ff mf ticket files complete
  for n in $(jq -r '.prs[]?.pr | numbers' "$bf"); do
    pf="$d/pull-$n.json"; ff="$d/files-$n.json"; mf="$d/member-$draft-$n.json"
    ubp_read "$slug#$n@pull:owners" "$pf" ub_pull_record _ubq_pull_gh ub_pull_norm "$slug" "$n" labels,mergeable_state || : > "$pf"
    ticket=$(jq -r '(.head.ref // "") | capture("^ticket/bh-(?<n>[0-9]+([.][0-9]+)?)(-r[0-9]+)?$") | "BH-\(.n)"' "$pf" 2>/dev/null)
    files=false complete=false
    if gh_rest GET "repos/$slug/pulls/$n/files?per_page=100" > "$ff" 2>/dev/null && jq -e 'type == "array"' "$ff" >/dev/null 2>&1; then
      files=true; complete=$(jq 'length < 100' "$ff")
    else
      echo null > "$ff"
    fi
    jq -n --argjson n "$n" --argjson draft "$draft" --arg t "$ticket" --argjson complete "$complete" \
      --argjson pmax "$(_ubq_int "${UNBLOCK_PATCH_MAX_CHARS:-}" 20000)" \
      --slurpfile bf "$bf" --slurpfile f "$ff" --argjson reads "$(_ubq_suite_reads "$sigf" "$ff")" '
      ($bf[0]) as $b | ($f[0]) as $files
      | {pr: $n, draft: $draft, ticket: (if $t == "" then null else $t end), complete: $complete, reads: $reads,
         files: (if ($files | type) == "array" then [$files[] | {filename, status, patch: ((.patch // "") | .[0:$pmax])}] else null end),
         culprit_checks: [$b.failed_checks[]? | select(((.culprits // []) | map(if type == "object" then (.pr // .number) else . end) | index($n)) != null) | .name]}' \
      > "$mf" 2>/dev/null || continue
    ub_signals_own "$sigf" "$mf" "$(_ubq_int "${UNBLOCK_BRIEF_MAX_CHARS:-}" 1800)" "$(_ubq_int "${UNBLOCK_SIGNAL_LINES:-}" 8)" 2>/dev/null \
      | jq -c --argjson n "$n" --arg t "$ticket" --argjson fr "$files" \
          '. + {pr: $n, ticket: (if $t == "" then null else $t end), files_read: $fr}' > "$d/own-$draft-$n.json" \
      || rm -f "$d/own-$draft-$n.json"
  done
}

_ubq_checks() { # _ubq_checks <check-runs file>: green|running|red|none, or null (capped)
  jq -c '(.check_runs // []) as $c
    | if (.total_count // 0) > ($c | length) then null
      elif any($c[]; .status == "completed" and ((.conclusion // "") | IN("success", "neutral", "skipped") | not)) then "red"
      elif any($c[]; .status != "completed") then "running"
      elif ($c | length) == 0 then "none" else "green" end' "$1"
}

# _ubq_touches_tests <slug> <num> <head> <tmpdir>: true when a changed path is
# a test path; null when none is and the list may be cut (a full page of 100
# on GitHub, 3,000 paths from pr_record_files); else false. rc 1 unread. In
# step record the paths come from pr_record_files (BH-10158; it reads GitHub
# once per head and stores the list), else from GitHub's first page.
_ubq_touches_tests() {
  local slug="$1" n="$2" head="$3" d="$4"
  if [ "$(_ubq_step)" = record ] && declare -F pr_record_files >/dev/null; then
    pr_record_files "$slug" "$n" "$head" "$d/paths-$n.txt" >/dev/null 2>&1 || return 1
    jq -R -s -c 'split("\n") | map(select(. != "")) | any(.[]; test("(^|/)tests?/|\\.test\\.|\\.spec\\.|_test\\.")) as $hit
      | if $hit then true elif length >= 3000 then null else false end' "$d/paths-$n.txt"
    return
  fi
  gh_rest GET "repos/$slug/pulls/$n/files?per_page=100" > "$d/files-$n.json" || return 1
  jq -c 'any(.[].filename; test("(^|/)tests?/|\\.test\\.|\\.spec\\.|_test\\.")) as $hit
    | if $hit then true elif length >= 100 then null else false end' "$d/files-$n.json"
}

_ubq_approved() { # _ubq_approved <project> <slug> <tmpdir>
  local proj="$1" slug="$2" d="$3" f t n head labels v word at idle knob sa rc mstate checks cr tt unread
  local -a vunread=()
  f="$d/open.json"
  if ! ubp_read "$slug#open@queue" "$f" ub_open_record _ubq_open_gh ub_open_norm "$slug" || ! jq -e 'type == "array"' "$f" >/dev/null 2>&1; then
    _ubq_unreadable "$proj" "$slug" open-pulls; return 0
  fi
  t=$(jq 'length >= 100' "$f")
  # The change gate: one check for the PRs this loop reads.
  local g="$d/gate-queue" grc=0 nc fresh
  mkdir -p "$g"
  jq -c '.[] | select((.draft // false) == false)
      | [.labels[]?.name] as $l
      | select(($l | index("merge-queue") or index("queued") or index("checking")) | not)
      | ((.head.sha // "") | ascii_downcase) as $h | select($h != "")
      | ([(.head.ref // "") | capture("^ticket/bh-(?<n>[1-9][0-9]{0,8})(-r[0-9]+)?$"; "i").n] | first) as $i
      | {pr: .number, head: $h} + (if $i == null then {} else {issue: ($i | tonumber)} end)' "$f" > "$g/items.jsonl" 2>/dev/null
  ubg_check "$slug" queue "$g/items.jsonl" "$g" || grc=$?
  if [ "$grc" = 1 ] && [ "$(_ubq_step)" = record ]; then
    _ubq_unreadable "$proj" "$slug" change-gate
    ubg_log "$g" "$(grep -c . "$g/items.jsonl")"
    return 0
  fi
  knob=$(_ubq_int "${UNBLOCK_APPROVED_IDLE_MIN:-}" 20)
  sa=null
  if type setting_get >/dev/null 2>&1; then
    rc=0; v=$(setting_get "unblock.standing_approval.$proj") || rc=$?
    case "$rc" in 0) sa=$(jq -Rc . <<< "$v") ;; 2) sa='"none"' ;; esac
  fi
  while IFS=$'\t' read -r n head labels; do
    [ -n "$n" ] || continue
    v=$(_ubq_verdict "$slug" "$n" "$head") || { vunread+=("$n"); continue; }
    word=${v%%$'\t'*}; at=${v#*$'\t'}
    if [ "$word" = none ]; then _ubq_old_head "$proj" "$slug" "$d" "$n" "$head" "$labels" "$g"; continue; fi
    case "$word" in MERGE|MERGE-WITH-NOTES) ;; *) ubg_put "$g" "$n" "$head" '{}'; continue ;; esac
    unread=()
    [ "$sa" = null ] && unread+=(standing_approval)
    idle=$(jq -n --arg at "$at" --argjson now "$(_ubq_now)" '(try ($at | fromdateiso8601) catch null) as $e | if $e == null then null else (($now - $e) / 60 | floor) end')
    [ "$idle" = null ] && unread+=(verdict_at)
    mstate=null checks=null cr=null tt=null
    if ubp_read "$slug#$n@pull:approved" "$d/pull-$n.json" ub_pull_record _ubq_pull_gh ub_pull_norm "$slug" "$n" mergeable_state; then
      mstate=$(jq -c '.mergeable_state // null' "$d/pull-$n.json")
    else unread+=(pull); fi
    if ubp_read "$slug#$n@ci" "$d/checks-$n.json" ub_ci_record _ubq_ci_gh ub_ci_norm "$slug" "$n" "$head" \
       && checks=$(jq -c '.word' "$d/checks-$n.json" 2>/dev/null) && [ -n "$checks" ]; then
      [ "$checks" = null ] && unread+=(checks)
    else checks=null; unread+=(checks); fi
    # The GitHub-only reads, through the change gate (BH-10197).
    nc=$(ubg_fresh "$g" "$n") || nc=""
    fresh='{}'
    if ubg_skip "$g" "$n" cr tt; then
      cr=$(ubg_stored "$g" "$n" cr); tt=$(ubg_stored "$g" "$n" tt)
    else
      if cr=$(ubg_stored "$g" "$n" cr); then :
      elif UBP_FRESH=$nc ubp_cached "$slug" "$n" "$head" reviews "$d/reviews-$n.json" _ubq_get "$d/reviews-$n.json" "repos/$slug/pulls/$n/reviews?per_page=100" \
         && cr=$(jq -c 'if length >= 100 then null else
                   [.[] | select(.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED"))]
                   | group_by(.user.login) | map(sort_by(.submitted_at) | last) | any(.state == "CHANGES_REQUESTED") end' "$d/reviews-$n.json"); then
        [ "$cr" = null ] && unread+=(reviews)
        fresh=$(jq -c --argjson v "$cr" '. + {cr: $v}' <<<"$fresh")
      else cr=null; unread+=(reviews); fi
      if tt=$(ubg_stored "$g" "$n" tt); then :
      elif tt=$(_ubq_touches_tests "$slug" "$n" "$head" "$d"); then
        [ "$tt" = null ] && unread+=(files)
        fresh=$(jq -c --argjson v "$tt" '. + {tt: $v}' <<<"$fresh")
      else tt=null; unread+=(files); fi
      # Store only when every gated read of the PR succeeded (D9).
      [ "$cr" != null ] && [ "$tt" != null ] && ubg_put "$g" "$n" "$head" "$fresh"
    fi
    jq -nc --arg proj "$proj" --arg slug "$slug" --argjson n "$n" --arg head "$head" --arg word "$word" --arg at "$at" \
      --argjson idle "$idle" --argjson knob "$knob" --argjson sa "$sa" --argjson mstate "$mstate" --argjson checks "$checks" \
      --argjson cr "$cr" --argjson tt "$tt" --argjson labels "$labels" --argjson t "$t" \
      --argjson unread "$(printf '%s\n' "${unread[@]+"${unread[@]}"}" | jq -Rsc 'split("\n") | map(select(. != ""))')" '
      {kind: "pr-approved-idle", project: $proj, repo: $slug, pr: $n, subject: "\($slug)#\($n)", head: $head,
       verdict_on_head: $word, verdict_at: $at, verdict_has_notes: ($word == "MERGE-WITH-NOTES"),
       idle_min: $idle, approved_idle_min: $knob, standing_approval: $sa, mergeable_state: $mstate,
       checks: $checks, changes_requested_open: $cr, touches_tests: $tt, labels: $labels,
       stall_at: $at, truncated: $t, inputs_unreadable: $unread}'
  done < <(jq -r '.[] | select((.draft // false) == false)
                 | [.labels[]?.name] as $l
                 | select(($l | index("merge-queue") or index("queued") or index("checking")) | not)
                 | (.head.sha // "") as $h | select($h != "")
                 | [.number, $h, ($l | tojson)] | @tsv' "$f")
  # An open PR whose verdict was not read is not "not approved": name them.
  if [ "${#vunread[@]}" -gt 0 ]; then
    _ubq_unreadable "$proj" "$slug" verdicts | jq -c --argjson prs "$(printf '%s\n' "${vunread[@]}" | jq -sc .)" '. + {prs: $prs}'
  fi
  # One commit of the marks, AFTER the reads (a failed commit moves no mark).
  ubg_commit "$g"
  ubg_log "$g" 0
}

# THE TWO JOBS SEAMS (BH-8390), each rc 1 when unread or not loaded:
#   ubq_verdict_rows <slug> <num>  GET /api/verdicts?repo=&pr= (the PR's
#                                  verdict history, newest first)
#   ubq_lead_open <slug>           GET /api/lead-reviews?status=requested,running&repo=
ubq_verdict_rows() {
  type _jobs_req >/dev/null 2>&1 || return 1
  JOBS_ALERT=0 _jobs_req GET "/api/verdicts?repo=$1&pr=$2" 2>/dev/null
}
ubq_lead_open() {
  type _jobs_req >/dev/null 2>&1 || return 1
  JOBS_ALERT=0 _jobs_req GET "/api/lead-reviews?status=requested,running&repo=$1" 2>/dev/null
}

# _ubq_old_head <project> <slug> <tmpdir> <num> <head> <labels-json> [gate-dir]: one
# pr-verdict-old-head record when nothing stands on the head, the PR's newest
# lead or human verdict is a MERGE or MERGE-WITH-NOTES on an OLDER head (a
# restamp or a main merge moved the head), and no lead request is open for
# this head. A verdict history that is unread or does not parse is one
# queue-unreadable record for the PR (subject_kind pr), never silence.
# [gate-dir]: the change gate of _ubq_approved (BH-10197) for the head commit
# time (field cdate).
_ubq_old_head() {
  local proj="$1" slug="$2" d="$3" n="$4" head="$5" labels="$6" g="${7:-}" cfresh=1 rows old lo=null lid=null cdate idle=null knob pri
  local -a unread=()
  # The change gate (BH-10197): a PR that leaves before the commit read has no
  # gated read; a failed commit read below takes the put back.
  [ -n "$g" ] && ubg_put "$g" "$n" "$head" '{}'
  rows=$(ubq_verdict_rows "$slug" "$n") || { _ubq_unreadable_pr "$proj" "$slug" verdict-history "$n"; return 0; }
  old=$(jq -c --arg h "$head" '[(if type == "object" then .rows else . end)[]? | select(type == "object" and ((.source // "") | IN("lead", "human")))]
      | first // null | if . == null or .head_sha == $h then null else {verdict, head_sha, id, created_at} end' <<< "$rows" 2>/dev/null) \
    || { _ubq_unreadable_pr "$proj" "$slug" verdict-history "$n"; return 0; }
  [ -n "$old" ] && [ "$old" != null ] || return 0
  case "$(jq -r '.verdict // ""' <<< "$old")" in MERGE|MERGE-WITH-NOTES) ;; *) return 0 ;; esac
  if [ ! -s "$d/lead-open.json" ]; then ubq_lead_open "$slug" > "$d/lead-open.json" || echo null > "$d/lead-open.json"; fi
  lo=$(jq -c --argjson n "$n" --arg h "$head" 'if type == "object" and (.requests | type) == "array" and (.truncated // false) == false
        then any(.requests[]; .pr == $n and .head_sha == $h) else null end' "$d/lead-open.json" 2>/dev/null) || lo=null
  [ "$lo" = null ] && unread+=(lead_requests)
  # BH-9446: the id of the open request that matched (null: nothing matched,
  # the list was unread, or the match has no id). U13-RESTAMP reads an open
  # request with a null id as not open.
  lid=$(jq -c --argjson n "$n" --arg h "$head" 'if type == "object" and (.requests | type) == "array" and (.truncated // false) == false
        then (first(.requests[] | select(.pr == $n and .head_sha == $h)) // {}) | .id
          | (if type == "number" then tostring else . end)
          | if type == "string" and . != "" and . != "none" then . else null end
        else null end' "$d/lead-open.json" 2>/dev/null) || lid=null
  [ -n "$lid" ] || lid=null
  if [ -n "$g" ] && ubg_skip "$g" "$n" cdate && cdate=$(ubg_stored "$g" "$n" cdate) && cdate=$(jq -r 'strings' <<<"$cdate") && [ -n "$cdate" ]; then
    # BH-10197: the PR is not due; the head commit time comes from its row.
    cfresh=0
    idle=$(jq -n --arg at "$cdate" --argjson now "$(_ubq_now)" '(try ($at | fromdateiso8601) catch null) as $e | if $e == null then null else (($now - $e) / 60 | floor) end')
  elif [ "$(_ubq_step)" = record ] && declare -F pr_record_head_commit_time >/dev/null; then
    # BH-10158: step record reads the head commit time from the PR record
    # (one GitHub read per head, stored).
    cdate=""
    pr_record_head_commit_time "$slug" "$n" "$head" > "$d/commit-$n.txt" 2>/dev/null && cdate=$(head -1 "$d/commit-$n.txt")
    idle=$(jq -n --arg at "$cdate" --argjson now "$(_ubq_now)" '(try ($at | fromdateiso8601) catch null) as $e | if $e == null then null else (($now - $e) / 60 | floor) end')
  elif gh_rest GET "repos/$slug/commits/$head" > "$d/commit-$n.json" 2>/dev/null; then
    cdate=$(jq -r '.commit.committer.date // ""' "$d/commit-$n.json" 2>/dev/null)
    idle=$(jq -n --arg at "$cdate" --argjson now "$(_ubq_now)" '(try ($at | fromdateiso8601) catch null) as $e | if $e == null then null else (($now - $e) / 60 | floor) end')
  fi
  [ "$idle" = null ] && unread+=(head_commit)
  if [ -n "$g" ] && [ "$cfresh" = 1 ]; then
    rm -f "$g/put-$n.json"
    [ "$idle" != null ] && ubg_put "$g" "$n" "$head" "$(jq -nc --arg c "$cdate" '{cdate: $c}')"
  fi
  knob=$(_ubq_int "${UNBLOCK_RESTAMP_IDLE_MIN:-}" 20)
  pri=$(_ubq_int "${UNBLOCK_RERQ_PRIORITY:-}" 900)
  jq -nc --arg proj "$proj" --arg slug "$slug" --argjson n "$n" --arg head "$head" --argjson old "$old" --argjson lo "$lo" --argjson lid "$lid" \
    --argjson idle "$idle" --argjson knob "$knob" --argjson pri "$pri" --argjson labels "$labels" \
    --argjson unread "$(printf '%s\n' "${unread[@]+"${unread[@]}"}" | jq -Rsc 'split("\n") | map(select(. != ""))')" '
    {kind: "pr-verdict-old-head", project: $proj, repo: $slug, pr: $n, subject: "\($slug)#\($n)", head: $head,
     verdict_on_head: "none", old_head: $old.head_sha, old_verdict: $old.verdict, old_verdict_id: $old.id,
     old_verdict_at: $old.created_at, lead_request_open: $lo, lead_request_id: $lid, idle_min: $idle, restamp_idle_min: $knob,
     request_id: "none", priority: $pri, labels: $labels, stall_at: $old.created_at, truncated: false,
     inputs_unreadable: $unread}'
}

# _ubq_empty_block <project> <slug> <tmpdir>: one pr-empty-block record per
# open PR that bin/lead-review-land.sh logged "BLOCK report has no finding
# line" for, in the last UNBLOCK_LEAD_LOG_LINES lines of
# logs/lead-review-land.log. empty_blocks counts those lines for the PR and
# head; request_id is the newest one. No log file = no record; a log that
# exists and cannot be read = one queue-unreadable record.
_ubq_empty_block() {
  local proj="$1" slug="$2" d="$3" root log nl ev pr h12 rid cnt pf head open labels v vword pri ebmax
  local -a unread=()
  root=$(_ubq_root); log="$root/logs/lead-review-land.log"
  [ -e "$log" ] || return 0
  [ -r "$log" ] || { _ubq_unreadable "$proj" "$slug" lead-review-land-log; return 0; }
  nl=$(_ubq_int "${UNBLOCK_LEAD_LOG_LINES:-}" 2000)
  pri=$(_ubq_int "${UNBLOCK_RERQ_PRIORITY:-}" 900)
  ebmax=$(_ubq_int "${UNBLOCK_EMPTY_BLOCK_MAX:-}" 1)
  while IFS=$'\t' read -r pr h12 rid cnt; do
    [ -n "$pr" ] || continue
    unread=()
    pf="$d/eb-pull-$pr.json"
    ubp_read "$slug#$pr@pull:empty-block" "$pf" ub_pull_record _ubq_pull_gh ub_pull_norm "$slug" "$pr" labels \
      && jq -e 'type == "object"' "$pf" >/dev/null 2>&1 \
      || { _ubq_unreadable "$proj" "$slug" "pull:$pr"; continue; }
    open=$(jq -r '.state == "open" and (.merged // false) == false' "$pf")
    [ "$open" = true ] || continue
    head=$(jq -r '.head.sha // ""' "$pf"); labels=$(jq -c '[.labels[]?.name]' "$pf")
    vword=null
    if v=$(_ubq_verdict "$slug" "$pr" "$head"); then vword=$(jq -Rc 'split("\t")[0]' <<< "$v"); else unread+=(verdict); fi
    jq -nc --arg proj "$proj" --arg slug "$slug" --argjson n "$pr" --arg head "$head" --arg h12 "$h12" --arg rid "$rid" \
      --argjson cnt "$cnt" --argjson v "$vword" --argjson pri "$pri" --argjson labels "$labels" --argjson ebmax "$ebmax" \
      --argjson unread "$(printf '%s\n' "${unread[@]+"${unread[@]}"}" | jq -Rsc 'split("\n") | map(select(. != ""))')" '
      {kind: "pr-empty-block", project: $proj, repo: $slug, pr: $n, subject: "\($slug)#\($n)", head: $head,
       logged_head12: $h12, head_current: ($head | startswith($h12)), request_id: $rid, empty_blocks: $cnt,
       empty_block_max: $ebmax,
       verdict_on_head: $v, priority: $pri, notes: "write each finding as a - [BLOCK <class>] line",
       labels: $labels, truncated: false, inputs_unreadable: $unread}'
  done < <(tail -n "$nl" "$log" 2>/dev/null | jq -Rnr --arg slug "$slug" '
      [inputs | capture("(?<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#(?<pr>[0-9]+) @(?<h12>[0-9a-f]{12}) lead review (?<id>[A-Za-z0-9_-]+): BLOCK report has no finding line")
       | select(.repo == $slug)]
      | group_by(.pr + " " + .h12) | .[] | [.[0].pr, .[0].h12, (last | .id), length] | @tsv')
}

ub_collect_queue() {
  local proj="${1:-}" slug="${2:-}" d dj root
  root=$(_ubq_root)
  [ -n "$root" ] || return 1
  # shellcheck disable=SC1091
  declare -F gh_rest >/dev/null || . "$root/bin/lib/gh-rest.sh" 2>/dev/null || true
  # shellcheck disable=SC1091
  declare -F vd_standing >/dev/null || . "$root/bin/lib/verdicts.sh" 2>/dev/null || true
  # shellcheck source=bin/lib/unblock/signals.sh
  declare -F ub_signals_classify >/dev/null || . "$root/bin/lib/unblock/signals.sh" 2>/dev/null || true
  [ -n "$proj" ] && [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  d=$(mktemp -d "${TMPDIR:-/tmp}/ubq.XXXXXX") || return 1
  declare -F ubp_prepare >/dev/null && ubp_prepare
  {
    _UBQ_SEAM_DEAD="" _UBQ_SEAM_FIRST=""; _UBQ_SEAM_DRAFTS=(); _UBQ_REFUSED=(); _UBQ_UNREAD=()
    if ubq_batch_drafts "$slug" "$d" > "$d/drafts.jsonl"; then
      while IFS= read -r dj; do
        [ -n "$dj" ] && _ubq_ejected "$proj" "$slug" "$d" "$dj"
      done < "$d/drafts.jsonl"
      [ -n "$_UBQ_SEAM_DEAD" ] && _ubq_seam_record "$proj" "$slug"
      [ "${#_UBQ_REFUSED[@]}" -gt 0 ] && _ubq_refused_records "$proj" "$slug"
      [ "${#_UBQ_UNREAD[@]}" -gt 0 ] && _ubq_unread_records "$proj" "$slug"
    else
      _ubq_unreadable "$proj" "$slug" closed-pulls
    fi
    _ubq_approved "$proj" "$slug" "$d"
    _ubq_empty_block "$proj" "$slug" "$d"
  } | ubq_drop_own
  rm -rf "$d"
  return 0
}
