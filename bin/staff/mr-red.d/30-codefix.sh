# bin/staff/mr-red.d/30-codefix.sh — Mr Red levers 3 and 4: a product-code fix
# by a pool agent session, and a main-side ticket when that fix loops
# (BH-9541, BH-9532.2). bin/staff/mr-red.sh sources it.
# owner: BH-9532.2
#
# MATCH: an item of class pr-red that mrf_fixable passes (no resolver claim,
# no migration-gate check, every failed log read), and no `done` main-ticket
# row for the same (repo, target, red_check).
# APPROACH: main-ticket when mrr_ticket_why has a reason (the codefix approach
# is at staff.mr-red.loop_same_fix_max rows, or a code fix of this head ended in
# a final failed row); merge-conflict when the only red is mergeable:dirty or
# lever 20 ended this head in a merge conflict; else codefix. A retry is
# <approach>:r<k> (mrr_next_try) and works as its base.
# ACT (hub): main-ticket = one issue on the repo (labels
# staff.mr-red.main_ticket_labels, marker <!-- mr-red:main-ticket <k12> -->),
# rc 0. An issue filed for the same red check in main_ticket_dedupe_h hours is
# linked instead (deduped: true, no POST). A POST with no answer may have made
# the issue: failed issue-post-unread, which is final. Any other approach = mrf_dispatch codefix, rc 3 (the payload rides in
# the row when a mr-red run of the project is already live; mrf_drain).
# WORK (pool; it also takes a payload any lever dispatches with lever codefix,
# target_kind pr or main). A payload of kind fix-main-red comes from the freeze
# lever (40-freeze.sh, _mrf_handoff): mrr_codefix_main_red maps its red sha to the
# head and its target (the hotfix issue, never a PR) to main, then the same steps
# run. A red or fingerprint that is no sha = failed bad-payload.
#   1 mrf_work_start: still needed, a usable base, a same-repo head, no hold on
#     the ticket (else declined); a worktree at the payload head (else failed
#     no-clone or no-worktree).
#   2 the red/green commands from fixed forms (mrf_verify_cmds). None =
#     declined no-repro-command (merge-conflict mode goes on without one, but
#     a failed job log it cannot read = failed logs-unread; so does a red main,
#     whose logs the hub has not read); green on the
#     unfixed tree = declined not-red-here; a check that cannot run = failed
#     check-could-not-run. No agent call in those cases.
#   3 the model: lane_role_model stage.mr-red-fix. No route = not-configured.
#     The prompt is written, and mrf_gate_open and mrf_gate_hold run again: a
#     closed or queued PR, a moved head or a new hold = declined, no call. Then
#     _mrr_cf_spend_claim posts the claim row
#     (approach spend:<k12>): only the caller that made it goes on. The row
#     exists = no call, exit 0, the fix row untouched (the first machine can
#     still be in the call). An unread answer = failed spend-claim-unread.
#   4 one agent-call (stage mr-red-fix) in the worktree, with
#     prompts/staff/mr-red-fix.md, the item, the
#     staff.mr-red.prompt_log_lines (fallback 200) log lines around the first
#     failure line (mrf_log_window), the ticket body and the commands.
#     rc 74-79 = failed agent-refused:<rc> (nothing billed); rc 0 and no diff = failed agent-empty. The claim row goes to
#     state observed with {outcome, rc}: answered, refused or failed.
#     After an answered call this row is tried again (mrr_next_try: billed) only
#     when it holds its fix: evidence.kept (that try pushes the kept commit) or
#     evidence.branch (that try opens the PR of the pushed branch). Both are
#     below. The same fix is never bought twice.
#     In merge-conflict mode MERGE_HEAD must still be the base that was merged
#     before the call. The agent ended or changed the merge = failed
#     merge-state-lost, no push.
#   5 the gated list: every path the agent changed, without what the red run had
#     already written (the tree is cleaned after that run). Then the test-edit
#     gate: a changed tests/, *.test.*, *_test.*, *.spec.*, *.spec-*, e2e/,
#     __tests__/ or .github/workflows/ path needs report kind test-pins-ticket with a
#     ticket_line found in the ticket body (staff.mr-red.ticket_line_min_chars
#     characters or more, fallback 12), or kind check-defect with a
#     check_defect, and `TEST-CHANGE (<KEY>)` in the file. A deleted test
#     file never passes. Else the tree is reset: failed test-edit-unjustified.
#     In merge-conflict mode the gate reads the conflicted files plus every
#     other path the agent changed after the base's merge (index, tree, new).
#     A new file that the commands write is not in it: they run once on the PR
#     head before the merge, only to find these files.
#     Two rules of that mode come first. A conflicted test path = declined
#     conflicted-test, before the spend: the gate would refuse its resolution.
#     And every conflicted file needs a resolution (_mrr_cf_unresolved): no
#     markers left, and for a file git could not mark (one side deleted it, or
#     it is binary) a `resolved` entry of the report that matches the tree.
#     Else failed conflict-unresolved, no push.
#   6 the gated list is staged by name and the tree is made equal to the index
#     (mrf_stage), then the commit of the index with the trailer. The commit goes
#     into the row (_mrr_cf_keep) before the commands run again (plus the suites
#     the agent ran, same forms), so a check that cannot run does not drop it.
#     Not green = failed still-red, no push, and the row drops the fix.
#   7 a normal push of that commit (a file the green run wrote is not in it).
#     The PR tip is Mr Red's own fix commit: at
#     staff.mr-red.authority.force_push=on the new commit replaces
#     it (--force-with-lease); at off (the seed) it goes on top, plus, after the
#     green run, one dry_run=1 row (approach force-push) with the exact command.
#     The retry of a kept commit that replaces the tip reads the row again: not on
#     = failed kept-fix-force-push-off, no push. A failed
#     push reads the PR again first. The PR is closed (failed pr-closed-at-push),
#     its head moved, a push by someone else during the fix (failed
#     head-moved-at-push), or it cannot be read (failed pr-unread-at-push): no
#     own PR, no comment, no close, so no newer commit is dropped. The push failed
#     and the remote did not refuse it (mrf_push_refused: network, auth) =
#     failed push-failed, no close. Only a refusal on an unmoved open head =
#     branch mr-red/<n>-<fp12>, a replacement PR (Supersedes #<n>), a
#     comment with <!-- mr-red:replacement <fp12> --> and #<n> closed
#     (evidence old_pr_closed: false = GitHub did not close it). The row gets
#     the pushed branch before the POST. A POST that failed (push-failed) or gave
#     no answer (own-pr-unread) is transient: the next try opens the PR from that
#     branch (_mrr_cf_branch_retry), after it read the PRs of the branch.
#     target_kind main = Mr Red's own PR from mr-red/main-<fp12>; its body
#     starts with `Red main: #<n>` when the payload names a hotfix issue. Own PRs get
#     staff.mr-red.own_pr_labels, never the merge-queue label; Mr Red never
#     merges.
#   8 one `TEST-CHANGE: <file>: <why> (Mr Red, <KEY>)` line per test edit in
#     the PR body, deduped by marker.
#   9 report kind credential: at staff.mr-red.authority.secrets=off (the seed)
#     one dry_run=1 row (approach secret-reseat) with the command; at on, gh
#     secret set, as the repo's GitHub App, with the value on stdin from
#     staff.mr-red.secret_sources.
#     No value is ever in a row, a log or argv.
#  10 PATCH done: verified_red_at, verified_green_at, patch_id, pushed_sha,
#     kind, diagnosis, test_changes, pr. With no red/green command (a
#     merge-conflict item with no failed run) verified_green_at stays empty
#     and evidence green_check says "none".
# Note: docs/notes/2026-11-28-BH-9541-mr-red-fix.md.
# shellcheck source=bin/lib/mr-red-fix.sh
. "${HARNESS:-${H:-}}/bin/lib/mr-red-fix.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/../../lib/mr-red-fix.sh" 2>/dev/null || true
# shellcheck source=bin/lib/gh-rest.sh
command -v gh_rest >/dev/null 2>&1 || . "${HARNESS:-${H:-}}/bin/lib/gh-rest.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/../../lib/gh-rest.sh" 2>/dev/null || true
# The GitHub issue calls (the main-side ticket, the ticket read, the own PR's
# labels) go through the tracker seam (BH-7919), as 10-culprit.sh does.
# shellcheck source=bin/lib/tracker.sh
command -v tracker_kind >/dev/null 2>&1 || . "${HARNESS:-${H:-}}/bin/lib/tracker.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/../../lib/tracker.sh" 2>/dev/null || true
# shellcheck source=bin/lib/tracker/github-issues.sh
command -v trk_gh_create >/dev/null 2>&1 || . "${HARNESS:-${H:-}}/bin/lib/tracker/github-issues.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/../../lib/tracker/github-issues.sh" 2>/dev/null || true
# The own PR's body carries the BH-3987 trailer block.
# shellcheck source=bin/lib/pr-trailers.sh
[ "$(type -t pr_trailers_apply)" = function ] || . "${HARNESS:-${H:-}}/bin/lib/pr-trailers.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/../../lib/pr-trailers.sh" 2>/dev/null || true
# shellcheck source=bin/lib/lane-model.sh
. "${HARNESS:-${H:-}}/bin/lib/lane-model.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/../../lib/lane-model.sh" 2>/dev/null || true

# _mrr_cf_ticket_done <item> — rc 0 when a done main-ticket row exists for (repo, target, red_check).
_mrr_cf_ticket_done() {
  local it="$1" q t rc0
  rc0=$(jq -r '.checks[0] // ""' <<<"$it")
  q=$(jq -r '"repo=\(.repo|@uri)&target=\(.target|@uri)&lever=codefix&limit=100"' <<<"$it")
  t=$(mktemp "${TMPDIR:-/tmp}/mrr-cf.XXXXXX") || return 2
  mrr_actions_get "$q" > "$t" 9>&- || { rm -f "$t"; return 2; }
  jq -e --arg c "$rc0" 'any(.actions[]?; (.approach | sub(":r[0-9]+$"; "")) == "main-ticket" and .state == "done" and .red_check == $c)' "$t" >/dev/null 2>&1; local rc=$?
  rm -f "$t"; return "$rc"
}

mrr_codefix_match() {
  local it="$1"
  jq -e '.class == "pr-red"' <<<"$it" >/dev/null 2>&1 || return 1
  command -v mrf_fixable >/dev/null 2>&1 && mrf_fixable "$it" || return 1
  # An unread history still matches: the loop check then answers unread and
  # skips the lever (why=loop:codefix), so nothing acts without the history.
  _mrr_cf_ticket_done "$it"; case $? in 0) return 1 ;; *) return 0 ;; esac
}

mrr_codefix_approach() {
  local it="$1"
  if mrr_ticket_why "$it" >/dev/null; then echo main-ticket; return 0; fi
  if mrr_history_load "$it" && jq -e 'any(.[]; .evidence.why == "merge-conflict" or (.approach | startswith("merge-conflict")))' <<<"$MRR_HIST" >/dev/null 2>&1; then
    echo merge-conflict; return 0
  fi
  if jq -e '.checks == ["mergeable:dirty"]' <<<"$it" >/dev/null 2>&1; then echo merge-conflict; return 0; fi
  echo codefix
}

mrr_codefix_act() {
  local it="$1" act="$2" key appr repo labels t pay rc ev why
  key=$(jq -r .action_key <<<"$act"); appr=$(jq -r .approach <<<"$act"); repo=$(jq -r .repo <<<"$it")
  if [ "$(mrr_approach_base "$appr")" = main-ticket ]; then
    # Read again right before the write: one ticket per (repo, target, red_check).
    _mrr_cf_ticket_done "$it"; [ $? = 1 ] || return 1
    mrr_ticket_lookup "$it" || return 1
    if [ -n "$MRR_TICKET_ISSUE" ]; then mrf_patch "$key" "" "{\"issue\":$MRR_TICKET_ISSUE,\"deduped\":true}"; return; fi
    why=$(mrr_ticket_why "$it") || return 1
    labels=$(mrr_setting main_ticket_labels ai-build,hotfix 2>/dev/null)   # fallback ai-build,hotfix; row staff.mr-red.main_ticket_labels
    t=$(mktemp "${TMPDIR:-/tmp}/mrr-mt.XXXXXX") || return 1
    jq -n --argjson i "$it" --arg k "$key" --arg l "$labels" --arg w "$why" '
      {title: "Mr Red: the code fix for \($i.checks[0]) on \($i.target) did not work",
       body: ("The red check `\($i.checks[0])` on \($i.target) (\($i.repo)) is still red: \(if $w | startswith("looped") then "the same code fix " else "" end)\($w).\n\n"
              + "Head: \($i.head)\nChecks: \($i.checks | join(", "))\nPR: \($i.source.url // "")\n\n"
              + "Mr Red stopped pushing this fix. The cause is likely on main or in the test itself. Fix it on main.\n\n"
              + "<!-- mr-red:main-ticket \($k[0:12]) -->"),
       labels: ($l | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != "")))}' > "$t.json" || { rm -f "$t" "$t.json"; return 1; }
    # A TRK_DRY run logs the write, sends nothing and leaves $t empty.
    TRK_SLUG="$repo" trk_gh_create "$t.json" "$t" > /dev/null < /dev/null; rc=$?
    ev=$(jq -c '{issue: .number, issue_url: .html_url}' "$t" 2>/dev/null); [ -n "$ev" ] || ev='{}'
    if [ "$rc" = 0 ]; then mrf_patch "$key" "" "$ev"
    elif [[ ! ${GH_REST_STATUS:-000} =~ ^[45] ]]; then mrf_patch "$key" "" '{"why":"issue-post-unread"}'; fi
    rm -f "$t" "$t.json"
    [ "$rc" = 0 ] && return 0 || return 1
  fi
  pay=$(jq -c --arg k "$key" --arg a "$appr" '
    {lever: "codefix", action_key: $k, approach: $a, project, repo, target, target_kind: (.target_kind // "pr"),
     fingerprint, head, head_ref, head_repo, base, checks, failed_runs, ticket}' <<<"$it") || return 1
  mrf_dispatch codefix "$pay"; rc=$?
  case "$rc" in 0|3) return 3 ;; *) return 1 ;; esac
}

# _mrr_cf_is_test <path> — rc 0 for a test or workflow path.
_mrr_cf_is_test() {
  [[ $1 == tests/* || $1 == .github/workflows/* || $1 == *.test.* || $1 == *_test.* || $1 == *.spec.* || $1 == *.spec-* \
     || /$1 == */e2e/* || /$1 == */__tests__/* ]]
}
_mrr_cf_asserts() { grep -cE 'assert|expect\(|\beq |\bhas |\bok "|\bbad "' "$1" 2>/dev/null || true; }

# _mrr_cf_marked <file> — rc 0 when the file has conflict markers (7 or more
# signs: the attribute conflict-marker-size can make them longer).
_mrr_cf_marked() { [ -f "$1" ] && [ ! -L "$1" ] && grep -qE '^(<{7,}|>{7,}) ' "$1"; }

# _mrr_cf_side <path> <2|3> — the blob of one side of a conflict (2 the PR, 3
# the base) from $MRF_WTD/unmerged, or `gone` when that side has no file.
_mrr_cf_side() {
  awk -F'\t' -v p="$1" -v s="$2" 'substr($0, index($0, "\t") + 1) == p { split($1, a, " "); if (a[3] == s) { print a[2]; hit = 1; exit } } END { if (!hit) print "gone" }' "$MRF_WTD/unmerged"
}

# _mrr_cf_conflicts — stdin the conflicted files. Prints one line per file for
# the prompt, and writes the ones with no markers to $MRF_WTD/unmarked. Git
# marks neither a file that one side deleted nor a binary file: it leaves one
# side's file in the tree, so an untouched one looks resolved.
_mrr_cf_conflicts() {
  local f s w line
  : > "$MRF_WTD/unmarked"
  while IFS= read -r f; do
    if _mrr_cf_marked "$MRF_WT/$f"; then printf '%s: conflict markers\n' "$f"; continue; fi
    printf '%s\n' "$f" >> "$MRF_WTD/unmarked"
    line="$f: no markers;"
    for s in 2 3; do
      w=changed; [ "$(_mrr_cf_side "$f" "$s")" != gone ] || w=deleted
      [ "$s" = 2 ] && line+=" pr: $w," || line+=" base: $w"
    done
    printf '%s\n' "$line"
  done
}

# _mrr_cf_unresolved <report> — stdin the conflicted files. Prints the first one
# that nobody resolved, else nothing. Markers left = not resolved. A file of
# $MRF_WTD/unmarked needs a report entry {file, side, why} that is true of the
# tree: side pr or base = that side's blob (or no file, when it has none), side
# merged = a file that is neither side's.
_mrr_cf_unresolved() {
  local rep="$1" f side got pr base
  while IFS= read -r f; do
    if _mrr_cf_marked "$MRF_WT/$f"; then printf '%s\n' "$f"; return 0; fi
    grep -qxF -- "$f" "$MRF_WTD/unmarked" || continue
    side=$(jq -r --arg f "$f" '[.resolved[]? | select(type == "object" and .file == $f and (.why | type) == "string" and (.why | test("\\S")))] | last | .side // ""' <<<"$rep" 2>/dev/null)
    if [ -L "$MRF_WT/$f" ]; then got=$(readlink -n "$MRF_WT/$f" | git -C "$MRF_WT" hash-object --stdin 2>/dev/null)
    elif [ -f "$MRF_WT/$f" ]; then got=$(git -C "$MRF_WT" hash-object -- "$f" 2>/dev/null)
    elif [ -e "$MRF_WT/$f" ]; then got=""   # a directory (a submodule): not read here
    else got=gone; fi
    pr=$(_mrr_cf_side "$f" 2); base=$(_mrr_cf_side "$f" 3)
    case "$side" in
      pr) [ "$got" = "$pr" ] && continue ;;
      base) [ "$got" = "$base" ] && continue ;;
      merged) [ -n "$got" ] && [ "$got" != gone ] && [ "$got" != "$pr" ] && [ "$got" != "$base" ] && continue ;;
    esac
    printf '%s\n' "$f"; return 0
  done
}

# _mrr_cf_dry_row <pay> <approach> <evidence-json> — one dry_run=1 row.
_mrr_cf_dry_row() {
  mrf_post_row "$(jq -c --arg a "$2" --argjson e "$3" '{lever: "codefix", target, fingerprint, repo, project,
    target_kind: (.target_kind // "pr"), approach: $a, state: "not-configured", dry_run: 1, red_check: (.checks[0] // null),
    evidence_json: $e}' <<<"$1")" >/dev/null
}

# _mrr_cf_secret <pay> <name> — A12, the credential re-seat.
_mrr_cf_secret() {
  local pay="$1" name="$2" repo auth src file var val envd cmd root
  repo=$(jq -r .repo <<<"$pay")
  [[ $name =~ ^[A-Z][A-Z0-9_]{0,99}$ ]] || return 0
  auth=$(mrr_setting authority.secrets off 2>/dev/null)   # fallback off; row staff.mr-red.authority.secrets
  src=$(mrr_setting secret_sources '{}' 2>/dev/null | jq -r --arg n "$name" '.[$n] // ""' 2>/dev/null)   # fallback {}; row staff.mr-red.secret_sources
  cmd="gh secret set $name -R $repo  # value on stdin from ${src:-staff.mr-red.secret_sources (no source)}"
  if [ "$auth" != on ]; then
    _mrr_cf_dry_row "$pay" secret-reseat "$(jq -nc --arg c "$cmd" '{why: "authority.secrets=off", command: $c}')"; return 0
  fi
  file=${src%%:*}; var=${src#*:}
  root=$(_mrf_root) || return 0
  envd=$(harness_env_dir "$root" 2>/dev/null) || envd="$root/env"
  if [ -z "$src" ] || [[ ! $file =~ ^[A-Za-z0-9._-]+$ ]] || [[ ! $var =~ ^[A-Z][A-Z0-9_]*$ ]] || [ ! -r "$envd/$file" ]; then
    mrf_post_row "$(jq -c --arg c "$cmd" '{lever: "codefix", target, fingerprint, repo, project, target_kind: (.target_kind // "pr"),
      approach: "secret-reseat", state: "not-configured", dry_run: 0, red_check: (.checks[0] // null),
      evidence_json: {why: "no-secret-source", command: $c}}' <<<"$pay")" >/dev/null
    return 0
  fi
  val=$(sed -n "s/^\(export \)\{0,1\}$var=//p" "$envd/$file" | tail -1); val=${val#\"}; val=${val%\"}; val=${val#\'}; val=${val%\'}
  local k armed=0 rc=1
  k=$(mrf_post_row "$(jq -c --arg c "$cmd" '{lever: "codefix", target, fingerprint, repo, project, target_kind: (.target_kind // "pr"),
      approach: "secret-reseat", state: "started", dry_run: 0, red_check: (.checks[0] // null), evidence_json: {command: $c}}' <<<"$pay")") || return 0
  # As the repo's App (the mrf_job_log form): the lane's own token can lack the repo.
  if [ -n "$val" ]; then
    _mrf_auth_lib && gh_auth_for "$repo" && armed=1
    printf '%s' "$val" | gh secret set "$name" -R "$repo" >/dev/null 2>&1; rc=$?
    [ "$armed" = 0 ] || gh_auth_reset
  fi
  if [ "$rc" = 0 ]; then
    mrf_patch "$k" done '{"reseated":true}'
  else
    mrf_patch "$k" failed '{"why":"secret-set-failed"}'
  fi
  val=""
}

# _mrr_cf_spend_claim <payload> — the once-only claim before the paid call
# (BH-9541). One row of its own: approach spend:<first 12 of the fix row's
# action_key>, evidence.for = that key. The route inserts ON CONFLICT DO
# NOTHING on the unique action_key, so one caller only gets existing:false.
# Prints the claim row's key. rc 0 claimed: call. rc 1 the row was there: a
# call was made or is being made. rc 2 no readable answer (the POST may have
# landed): do not call.
_mrr_cf_spend_claim() {
  local body out
  body=$(jq -c '{lever: "codefix", target, fingerprint, repo, project, target_kind: (.target_kind // "pr"),
    approach: "spend:\(.action_key[0:12])", state: "started", dry_run: 0, red_check: (.checks[0] // null),
    evidence_json: {for: .action_key}}' <<<"$1") || return 2
  out=$(mrr_action_post "$body") || return 2
  jq -er 'select(.ok == true and (.existing | type) == "boolean") | .action.action_key' <<<"$out" 2>/dev/null || return 2
  jq -e '.existing == false' <<<"$out" >/dev/null 2>&1
}

# mrr_codefix_work <payload> — one payload in a subshell (its worktree goes on
# its EXIT), then the queued rows of the same repo (mrf_drain).
# The kind is read after mrf_payload: a slim argument has none.
mrr_codefix_work() {
  local pay fn=_mrr_cf_work1
  if pay=$(mrf_payload "$1"); then
    ! jq -e '.kind == "fix-main-red"' <<<"$pay" >/dev/null 2>&1 || fn=mrr_codefix_main_red
    ( "$fn" "$pay" )
  fi
  mrf_drain "$1"; return 0
}

# mrr_codefix_main_red <payload> — a red main from the freeze lever, in the fields
# that _mrr_cf_work1 reads. The target of the payload is the hotfix issue.
mrr_codefix_main_red() {
  local pay
  pay=$(jq -ce 'select((.fingerprint | type) == "string" and (.fingerprint | test("^[0-9a-f]{64}$")) and (.red | type) == "string" and (.red | test("^[0-9a-f]{40}$")))
    | .issue = (if (.target // "" | test("^#[0-9]+$")) then .target else null end)
    | .target = "main" | .target_kind = "main" | .head = .red | .head_ref = "" | .base = "main" | .ticket = ""' <<<"$1" 2>/dev/null) \
    || { mrf_patch "$(jq -r '.action_key // ""' <<<"$1")" failed '{"why":"bad-payload"}'; return 0; }
  _mrr_cf_work1 "$pay"
}
_mrr_cf_work1() {
  local pay="$1" key kind project repo n tk ticket body cmds red_at green_at model to root pf out rc report rkind
  local changed tc rs diag tests_ok=1 f sha pid tip lease="" pr_url="" ref fp12 base auth tlines mode conflicted="" logn why pre agent_committed=false verb left ckey try res=green opc="" lmin dry="" mhead=""
  root=$(_mrf_root) || return 1
  key=$(jq -r .action_key <<<"$pay"); kind=$(jq -r '.target_kind // "pr"' <<<"$pay")
  project=$(jq -r .project <<<"$pay"); repo=$(jq -r .repo <<<"$pay"); n=$(jq -r '.target | ltrimstr("#")' <<<"$pay")
  ticket=$(jq -r '.ticket // ""' <<<"$pay"); tk=${ticket:-PR-$n}
  ref=$(jq -r '.head_ref // ""' <<<"$pay"); [ "$kind" = main ] && ref=main
  fp12=$(jq -r '.fingerprint[0:12]' <<<"$pay")
  mrf_work_start "$pay" || return 0
  base=$MRF_BASE
  mode=$(jq -r '.approach // "codefix"' <<<"$pay"); try=${mode#"$(mrr_approach_base "$mode")"}; mode=${mode%"$try"}; try=${try/:/-}
  # A retry of a fix that is paid for: the row of an earlier try has its commit or
  # its pushed branch. No model, no claim, no call; for a branch no check either.
  if [ -n "$try" ]; then
    _mrr_cf_kept_load "$pay" "$mode"; rc=$?
    [ "$rc" != 2 ] || { mrf_patch "$key" failed '{"why":"unread"}'; return 0; }
    [ -z "$MRR_KEPT_BRANCH" ] || { _mrr_cf_branch_retry; return 0; }
  fi
  mrf_item_logs "$pay"
  # 2 the red repro, before any spend.
  cmds="$MRF_WTD/cmds"; mrf_verify_cmds "$MRF_WT" codefix > "$cmds"
  MRF_CHECK_OUT="$MRF_WTD/check.out"; : > "$MRF_CHECK_OUT"
  : > "$MRF_WTD/dirt"
  if [ "$mode" = merge-conflict ]; then
    # Red = the PR's base does not merge into the head. A clean merge is
    # lever 20's case: declined. The agent resolves the conflicted files.
    git -C "$MRF_WT" merge-base --is-ancestor "origin/$base" HEAD 2>/dev/null && { mrf_patch "$key" declined '{"why":"not-red-here"}'; return 0; }
    # Which files do the checks write? One run on the PR head, before the merge.
    # Its result says nothing about the conflict. A kept fix does not need it.
    if [ -s "$cmds" ] && [ "${MRF_LOGS_OK:-0}" = 1 ] && [ -z "${MRR_KEPT:-}" ]; then
      mrf_run_checks "$MRF_WT" "$cmds" >/dev/null
      mrf_dirt "$MRF_WT" > "$MRF_WTD/dirt"
      mrf_tree_clean "$MRF_WT" || { mrf_patch "$key" failed '{"why":"head-unread"}'; return 0; }
    fi
    if mrf_git_auth "$MRF_SLUG" gi_git -C "$MRF_WT" merge -q --no-commit --no-ff "origin/$base" >/dev/null 2>&1; then
      git -C "$MRF_WT" merge --abort >/dev/null 2>&1; mrf_patch "$key" declined '{"why":"not-red-here"}'; return 0
    fi
    conflicted=$(git -C "$MRF_WT" -c core.quotePath=false diff --name-only --diff-filter=U)
    # The merged base, as git recorded it: read again after the agent.
    mhead=$(git -C "$MRF_WT" rev-parse -q --verify MERGE_HEAD 2>/dev/null) || mhead=""
    [ -n "$conflicted" ] && [ -n "$mhead" ] || { git -C "$MRF_WT" merge --abort >/dev/null 2>&1; mrf_patch "$key" failed '{"why":"merge-failed"}'; return 0; }
    # An unread job log leaves the command list short: no spend, no push.
    [ "${MRF_LOGS_OK:-0}" = 1 ] || { git -C "$MRF_WT" merge --abort >/dev/null 2>&1; mrf_patch "$key" failed '{"why":"logs-unread"}'; return 0; }
    # A resolved test file is a test edit, and the gate below has no reason for
    # it: said now, not after the call is paid for.
    while IFS= read -r f; do
      _mrr_cf_is_test "$f" || continue
      git -C "$MRF_WT" merge --abort >/dev/null 2>&1
      mrf_patch "$key" declined "$(jq -nc --arg f "$f" '{why: "conflicted-test", file: $f}')"; return 0
    done <<<"$conflicted"
    git -C "$MRF_WT" -c core.quotePath=false ls-files -u > "$MRF_WTD/unmerged" 2>/dev/null \
      && { printf 'conflicted (pr = this branch, base = origin/%s):\n' "$base"; _mrr_cf_conflicts <<<"$conflicted"; } > "$MRF_CHECK_OUT" \
      || { git -C "$MRF_WT" merge --abort >/dev/null 2>&1; mrf_patch "$key" failed '{"why":"index-unread"}'; return 0; }
    # The index after the base's merge, before the agent: the gate below reads
    # every path the agent changes against it, not only the conflicted ones.
    git -C "$MRF_WT" -c core.quotePath=false ls-files -s > "$MRF_WTD/index.pre" 2>/dev/null || { git -C "$MRF_WT" merge --abort >/dev/null 2>&1; mrf_patch "$key" failed '{"why":"index-unread"}'; return 0; }
  else
    # For a PR the hub read every log before the dispatch. For main nobody did.
    [ -s "$cmds" ] || [ "$kind" != main ] || [ "${MRF_LOGS_OK:-0}" = 1 ] || { mrf_patch "$key" failed '{"why":"logs-unread"}'; return 0; }
    [ -s "$cmds" ] || { mrf_patch "$key" declined '{"why":"no-repro-command"}'; return 0; }
    res=$(mrf_run_checks "$MRF_WT" "$cmds")
    [ "$res" != norun ] || { mrf_norun_row "$key" '{}'; return 0; }
    [ "$res" = red ] || { mrf_patch "$key" declined '{"why":"not-red-here"}'; return 0; }
  fi
  red_at=$(mrf_now)
  # What the red run wrote into the tree is not the agent's work.
  if [ "$mode" != merge-conflict ]; then
    mrf_dirt "$MRF_WT" > "$MRF_WTD/dirt"
    mrf_tree_clean "$MRF_WT" || { mrf_patch "$key" failed '{"why":"head-unread"}' "$red_at"; return 0; }
  fi
  # The kept commit of the try before: the checks run on it again, then the push.
  if [ -n "${MRR_KEPT:-}" ]; then
    [ "$mode" = merge-conflict ] && git -C "$MRF_WT" merge --abort >/dev/null 2>&1
    out=$(mrf_git_auth "$MRF_SLUG" _mrr_cf_kept_restore "$key"); rc=$?
    [ "$rc" != 3 ] || { mrf_patch "$key" failed '{"why":"kept-fix-force-push-off"}' "$red_at"; return 0; }
    [ "$rc" = 0 ] || { mrf_patch "$key" failed '{"why":"kept-fix-unreadable"}' "$red_at"; return 0; }
    read -r sha pid <<<"$out"
    jq -r '.cmds // ""' <<<"$MRR_KEPT" | awk 'NF' > "$cmds"
    tc=$(jq -c '.test_changes // []' <<<"$MRR_KEPT"); rkind=$(jq -r '.kind // "product"' <<<"$MRR_KEPT"); rs=$(jq -c '.resolved // []' <<<"$MRR_KEPT")
    diag=$(jq -r '.diagnosis // ""' <<<"$MRR_KEPT"); agent_committed=$(jq -r '.agent_committed == true' <<<"$MRR_KEPT")
    res=green; [ ! -s "$cmds" ] || res=$(mrf_run_checks "$MRF_WT" "$cmds")
    [ "$res" != norun ] || { mrf_norun_row "$key" '{}' "$red_at"; return 0; }
    [ "$res" = green ] || { mrf_patch "$key" failed '{"why":"still-red","kept_fix":true}' "$red_at"; return 0; }
    if [ -s "$cmds" ]; then green_at=$(mrf_now); else green_at=""; fi
    lease=$(jq -r .head <<<"$pay")
    _mrr_cf_deliver; return 0
  fi
  # 3 the model route.
  model=$(lane_role_model stage.mr-red-fix 2>/dev/null); rc=$?
  if [ "$rc" != 0 ] || [ -z "$model" ]; then mrf_patch "$key" not-configured '{"why":"no-route stage.mr-red-fix"}' "$red_at"; return 0; fi
  # 4 the agent session.
  body=""
  if [[ $ticket =~ ^[A-Z]+-([0-9]+)$ ]]; then
    GH_REASON=backstop TRK_SLUG="$repo" trk_gh_issue_raw "${BASH_REMATCH[1]}" > "$MRF_WTD/ticket.json" 2>/dev/null && body=$(jq -r '.body // ""' "$MRF_WTD/ticket.json")
  fi
  pf="$MRF_WTD/prompt.md"; out="$MRF_WTD/agent.out"
  { cat "$root/prompts/staff/mr-red-fix.md" 2>/dev/null
    printf '\n## Item\n'; jq -c 'del(.action_key)' <<<"$pay"
    printf '\n## Ticket key\n%s\n' "$tk"
    logn=$(_mrf_knob prompt_log_lines 200)   # fallback 200; row staff.mr-red.prompt_log_lines
    printf '\n## Failing log '; mrf_log_window "$logn"
    printf '\n## Ticket body\n%s\n' "${body:-(none)}"
    printf '\n## Red/green commands (run from the repo root)\n'; cat "$cmds"
    printf '\n## Output of the commands on the unfixed tree\n'; cat "$MRF_CHECK_OUT"; } > "$pf"
  to=$(staff_knob mr-red fix_timeout_s 1800 2>/dev/null) || to=1800   # fallback 1800; row staff.mr-red.fix_timeout_s
  pre=$(git -C "$MRF_WT" rev-parse HEAD) || { mrf_patch "$key" failed '{"why":"head-unread"}' "$red_at"; return 0; }
  # The red run can take long: the gates that would refuse the push are read again, before the spend.
  mrf_gate_open "$pay" "$red_at" && mrf_gate_hold "$pay" "$red_at" || return 0
  # Nothing between the claim and the call can fail for a local reason.
  ckey=$(_mrr_cf_spend_claim "$pay"); rc=$?
  if [ "$rc" = 1 ]; then log "action=${key:0:12} spend already claimed; no call"; return 0; fi
  [ "$rc" = 0 ] || { mrf_patch "$key" failed '{"why":"spend-claim-unread"}' "$red_at"; return 0; }
  # No GitHub token: the lane run has one in GH_TOKEN (bin/project-lane-run.sh pl_token).
  # agent-call-tools: the fix session edits files in its own detached worktree and runs the red/green commands there; Mr Red commits, re-checks and pushes, never the agent
  ( cd "$MRF_WT" && env "${MRF_NO_GH[@]}" AGENT_CALL_LANE=staff-mr-red STAFF_AGENT=mr-red AGENT_CALL_FP="mr-red:$key" COST_RUN_ID="mr-red-fix:$key" \
      "$root/bin/agent-call.sh" mr-red-fix "$project" "$model" "$to" "$out" "@$pf" ) >/dev/null 2>&1
  rc=$?
  mrf_patch "$ckey" observed "$(jq -nc --argjson r "$rc" '{rc: $r, outcome: (if $r == 0 then "answered" elif $r >= 74 and $r <= 79 then "refused" else "failed" end)}')"
  if [ "$rc" -ge 74 ] && [ "$rc" -le 79 ]; then mrf_patch "$key" failed "{\"why\":\"agent-refused:$rc\"}" "$red_at"; return 0; fi
  [ "$rc" = 0 ] || { mrf_patch "$key" failed "{\"why\":\"agent-rc:$rc\"}" "$red_at"; return 0; }
  # The agent must not commit (BH-9541 refute review). A commit of its own
  # would hide a test edit from the gate below, which reads the uncommitted
  # tree. In codefix mode a moved HEAD goes back to $pre with the agent's
  # tree kept (soft), so every change it made goes through the gate and
  # into Mr Red's one commit. In merge-conflict mode a moved HEAD means the
  # agent concluded the merge itself: that is a failed row.
  if [ "$(git -C "$MRF_WT" rev-parse HEAD 2>/dev/null)" != "$pre" ]; then
    if [ "$mode" = merge-conflict ]; then
      git -C "$MRF_WT" merge --abort >/dev/null 2>&1; git -C "$MRF_WT" reset -q --hard "$pre" >/dev/null 2>&1
      mrf_patch "$key" failed '{"why":"agent-committed"}' "$red_at"; return 0
    fi
    git -C "$MRF_WT" reset -q --soft "$pre" || { mrf_patch "$key" failed '{"why":"agent-committed"}' "$red_at"; return 0; }
    agent_committed=true
  fi
  # The merge must still be there with the same base. Without it the commit has one
  # parent, or the parent the agent wrote. The file is compared as a whole: a
  # second line is a second merged commit.
  if [ "$mode" = merge-conflict ] \
     && [ "$(cat "$(git -C "$MRF_WT" rev-parse --path-format=absolute --git-path MERGE_HEAD 2>/dev/null)" 2>/dev/null)" != "$mhead" ]; then
    mrf_tree_clean "$MRF_WT"
    mrf_patch "$key" failed '{"why":"merge-state-lost"}' "$red_at"; return 0
  fi
  report=$(awk '/^```mr-red-report[[:space:]]*$/ { on = 1; next } on && /^```/ { exit } on' "$out" 2>/dev/null | jq -c 'select(type == "object")' 2>/dev/null | head -1)
  [ -n "$report" ] || report='{"kind":"product"}'
  rkind=$(jq -r '.kind // "product"' <<<"$report")
  [ "$rkind" = credential ] && _mrr_cf_secret "$pay" "$(jq -r '.secret_name // ""' <<<"$report")"
  if [ "$mode" = merge-conflict ]; then
    # The agent's edits: the conflicted files, plus any other path whose index
    # entry moved since the base's merge, that differs from the index in the tree,
    # or that is new (BH-9541 review). The base's own clean merge is not in it.
    # A merge that nobody resolved is never pushed.
    left=$(_mrr_cf_unresolved "$report" <<<"$conflicted")
    if [ -n "$left" ]; then
      git -C "$MRF_WT" merge --abort >/dev/null 2>&1
      mrf_patch "$key" failed "$(jq -nc --arg f "$left" '{why: "conflict-unresolved", file: $f}')" "$red_at"; return 0
    fi
    changed=$( { printf '%s\n' "$conflicted"
      git -C "$MRF_WT" -c core.quotePath=false ls-files -s 2>/dev/null | sort | comm -3 - <(sort "$MRF_WTD/index.pre") | sed 's/^\t//' | cut -f2-
      git -C "$MRF_WT" -c core.quotePath=false diff --name-only --no-renames 2>/dev/null
      git -C "$MRF_WT" -c core.quotePath=false ls-files --others --exclude-standard 2>/dev/null; } | awk 'NF && !s[$0]++')
    # Left out: a new file that the checks write on the PR head too. A path of
    # index.pre stays: it is a conflicted file or a file of the base. The agent can
    # have staged a dropped file, so it leaves the index; mrf_stage then cleans it
    # from the tree.
    : > "$MRF_WTD/dropped"
    changed=$(awk -v out="$MRF_WTD/dropped" '
      FILENAME == "-" { if ($0 in n) print > out; else print; next }
      { p = substr($0, index($0, "\t") + 1) }
      FILENAME ~ /\/dirt$/ { if ($1 == "new") n[p]; next }
      { delete n[p] }' "$MRF_WTD/dirt" "$MRF_WTD/index.pre" - <<<"$changed")
    tr '\n' '\0' < "$MRF_WTD/dropped" | git -C "$MRF_WT" update-index --force-remove -z --stdin >/dev/null 2>&1 \
      || { mrf_patch "$key" failed '{"why":"commit-failed"}' "$red_at"; return 0; }
  else
    # Left out: a new file that the red run made too, and a tracked file with the
    # content that run gave it (the agent ran the same check). A moved test file
    # is a deleted one.
    changed=$(mrf_dirt "$MRF_WT" | awk -F'\t' 'FILENAME != "-" { if ($1 == "new") n[$2]; d[$0]; next } !($2 in n) && !($0 in d) { print substr($0, index($0, "\t") + 1) }' "$MRF_WTD/dirt" -)
  fi
  if [ -z "$changed" ]; then
    if [ "$rkind" = credential ]; then mrf_patch "$key" declined '{"why":"credential","kind":"credential"}' "$red_at"
    else mrf_patch "$key" failed '{"why":"agent-empty"}' "$red_at"; fi
    return 0
  fi
  # 5 the test-edit gate.
  tc='[]'
  lmin=$(_mrf_knob ticket_line_min_chars 12)   # fallback 12; row staff.mr-red.ticket_line_min_chars
  while IFS= read -r f; do
    [ -n "$f" ] && _mrr_cf_is_test "$f" || continue
    local del=0 before after loosened ok=0
    [ -e "$MRF_WT/$f" ] || del=1
    case "$rkind" in
      test-pins-ticket) jq -e --arg b "$body" --argjson m "$lmin" '(.ticket_line // "" | gsub("^\\s+|\\s+$"; "")) as $l | ($l | length) >= $m and ($b | contains($l))' <<<"$report" >/dev/null 2>&1 && ok=1 ;;
      check-defect) jq -e '(.check_defect // "") | length > 0' <<<"$report" >/dev/null 2>&1 && ok=1 ;;
    esac
    [ "$del" = 0 ] && grep -qF "TEST-CHANGE ($tk)" "$MRF_WT/$f" || ok=0
    [ "$ok" = 1 ] || tests_ok=0
    before=$(git -C "$MRF_WT" show "HEAD:$f" 2>/dev/null > "$MRF_WTD/before.t" && _mrr_cf_asserts "$MRF_WTD/before.t")
    after=$([ "$del" = 0 ] && _mrr_cf_asserts "$MRF_WT/$f")
    loosened=false
    { [ "$del" = 1 ] || [ "${after:-0}" -lt "${before:-0}" ] || jq -e --arg f "$f" 'any(.test_changes[]?; .file == $f and .loosened == true)' <<<"$report" >/dev/null 2>&1; } && loosened=true
    tc=$(jq -c --arg f "$f" --argjson r "$report" --arg b "${before:-0}" --arg a "${after:-0}" --argjson l "$loosened" '
      . + [(($r.test_changes // []) | map(select(.file == $f)) | first // {}) as $x
           | {file: $f, before: ($x.before // "\($b) assertion lines"), after: ($x.after // "\($a) assertion lines"),
              why: ($x.why // $r.ticket_line // $r.check_defect // null), loosened: $l}]' <<<"$tc")
  done <<<"$changed"
  if [ "$tests_ok" = 0 ]; then
    [ "$mode" = merge-conflict ] && git -C "$MRF_WT" merge --abort >/dev/null 2>&1
    git -C "$MRF_WT" reset -q 2>/dev/null; git -C "$MRF_WT" checkout -q -- . 2>/dev/null; git -C "$MRF_WT" clean -qfd 2>/dev/null
    mrf_patch "$key" failed "$(jq -nc --argjson t "$tc" --arg k "$rkind" --argjson c "$agent_committed" '{why: "test-edit-unjustified", kind: $k, test_changes: $t, agent_committed: $c}')" "$red_at"
    return 0
  fi
  # 6 stage the gated list and nothing else, and commit it. The suites the agent
  # ran (same fixed forms) join the commands. In codefix mode the index starts at HEAD.
  { [ "$mode" = merge-conflict ] || git -C "$MRF_WT" reset -q; } && mrf_stage "$MRF_WT" <<<"$changed" \
    || { mrf_patch "$key" failed '{"why":"commit-failed"}' "$red_at"; return 0; }
  jq -r '.ran[]? // empty' <<<"$report" 2>/dev/null | while read -r f; do
    [[ $f == tests/*.sh ]] && _mrf_path_ok "$f" && [ -f "$MRF_WT/$f" ] && printf 'suite %s\n' "$f"
  done >> "$cmds"
  awk '!s[$0]++' "$cmds" > "$cmds.u" && mv -f "$cmds.u" "$cmds"
  # The lease is the head this fix was built on.
  lease=$(jq -r .head <<<"$pay")
  tip=$(git -C "$MRF_WT" rev-parse HEAD)
  if [ "$kind" = pr ] && [ "$mode" != merge-conflict ] && grep -qE '^Mr-Red-Action: [0-9a-f]{64}$' <<<"$(git -C "$MRF_WT" log -1 --format=%B HEAD)" \
     && [ "$(git -C "$MRF_WT" rev-list --parents -n1 HEAD | wc -w)" = 2 ]; then
    # One parent only: lever 20's merge-main commit carries the trailer too,
    # and a soft reset of a merge would fold main's changes into the fix.
    auth=$(mrr_setting authority.force_push off 2>/dev/null)   # fallback off; row staff.mr-red.authority.force_push
    if [ "$auth" = on ]; then git -C "$MRF_WT" reset -q --soft HEAD^ && lease=$tip
    else verb=push; dry="git ${verb} --force-with-lease=refs/heads/$ref:$tip origin HEAD:refs/heads/$ref"; fi
  fi
  out=$(mrf_commit "$MRF_WT" "mr-red: code fix for $(jq -r '.checks[0] // ""' <<<"$pay") ($tk)" "$key") \
    || { mrf_patch "$key" failed '{"why":"commit-failed"}' "$red_at"; return 0; }
  read -r sha pid <<<"$out"
  # The diagnosis is cut: fallback 500; row staff.mr-red.diagnosis_chars
  diag=$(jq -r '.diagnosis // ""' <<<"$report" | cut -c1-"$(_mrf_knob diagnosis_chars 500)")
  rs=$([ "$mode" = merge-conflict ] && jq -c --rawfile u "$MRF_WTD/unmarked" '($u | split("\n")) as $U | [.resolved[]? | select(type == "object" and (.file as $f | $U | index($f) != null)) | {file, side}]' <<<"$report" || echo '[]')
  # The fix is paid for: it goes into the row before anything can fail.
  _mrr_cf_keep
  # 7 green again. A check that cannot run leaves the fix in the row for the next
  # try. A red one is final: the row drops the fix.
  res=green; [ ! -s "$cmds" ] || res=$(mrf_run_checks "$MRF_WT" "$cmds")
  [ "$res" != norun ] || { mrf_norun_row "$key" "$(jq -nc --argjson t "$tc" '{test_changes: $t}')" "$red_at"; return 0; }
  if [ "$res" != green ]; then
    # fallback 2000; row staff.mr-red.evidence_output_chars
    mrf_patch "$key" failed "$(jq -nc --argjson t "$tc" --rawfile o "$MRF_CHECK_OUT" --argjson oc "$(_mrf_knob evidence_output_chars 2000)" '{why: "still-red", kept: null, test_changes: $t, output: ($o | .[0:$oc])}')" "$red_at"
    return 0
  fi
  # A merge-conflict item with no failed run has no red/green command: the
  # only check that ran is "no conflict markers". Then verified_green_at stays
  # empty and the row says so (BH-9541 refute review).
  if [ -s "$cmds" ]; then green_at=$(mrf_now); else green_at=""; fi
  [ -z "$dry" ] || _mrr_cf_dry_row "$pay" force-push "$(jq -nc --arg c "$dry" '{why: "authority.force_push=off", command: $c}')"
  _mrr_cf_deliver
}

# _mrr_cf_deliver [<pushed branch>] — the commit at HEAD to the PR's branch, or to
# Mr Red's own PR, and the end of the row. With <pushed branch> the fix is on that
# branch: no push, only the own PR. Reads the locals of _mrr_cf_work1.
# evidence.kept stays only on an end that a retry can deliver (push-failed,
# pr-unread-at-push, unread).
_mrr_cf_deliver() {
  local pushed="${1:-}"
  tlines=$(jq -r --arg k "$tk" '.[] | "TEST-CHANGE: \(.file): \(.why // "see the diff") (Mr Red, \($k))"' <<<"$tc")
  # A machine that comes back late: the row is closed, so another try may run.
  mrf_row_open "$pay" "$red_at" "$green_at" || return 0
  if [ "$kind" = main ]; then
    _mrr_cf_own_pr "$pay" "${pushed:-mr-red/main-$fp12$try}" main "Mr Red: fix main red $(jq -r '.checks[0] // ""' <<<"$pay")" "$tlines" "$(jq -r 'if .issue then "Red main: \(.issue)" else "" end' <<<"$pay")" "$pushed" || { _mrr_cf_own_pr_failed; return 0; }
  elif [ -z "$pushed" ] && mrf_push "$MRF_WT" "$ref" "$lease"; then
    while IFS= read -r f; do
      [ -n "$f" ] && mrf_pr_body_line "$repo" "$n" "$f" "<!-- mr-red:test-change ${key:0:12} $(printf '%s' "$f" | cut -d: -f2 | tr -d ' ') -->"
    done <<<"$tlines"
  else
    # A10 only for a refusal on the head this fix was built on (BH-9541 review).
    why=""; [ -n "$pushed" ] || why=$(_mrr_cf_push_why "$pay")
    if [ -n "$why" ]; then
      mrf_patch "$key" failed "$(jq -nc --arg w "$why" --arg p "$pid" '{why: $w, patch_id: $p} + (if $w | IN("push-failed", "pr-unread-at-push") then {} else {kept: null} end)')" "$red_at" "$green_at"
      return 0
    fi
    _mrr_cf_own_pr "$pay" "${pushed:-mr-red/$n-$fp12$try}" "$base" "Mr Red: fix for #$n ($(jq -r '.checks[0] // ""' <<<"$pay"))" "$tlines" "Supersedes #$n" "$pushed" \
      || { _mrr_cf_own_pr_failed; return 0; }
    printf 'Mr Red could not push to this branch, so the fix is in %s.\n\n<!-- mr-red:replacement %s -->\n' "$MRR_CF_PR_URL" "$fp12" > "$MRF_WTD/c.md"
    gh_rest_comment "$repo" "$n" "$MRF_WTD/c.md" || true
    # Not closed = two open PRs with one change: the row says so.
    if gh_rest PATCH "repos/$repo/pulls/$n" -f state=closed >/dev/null; then opc=true; else opc=false; fi
  fi
  pr_url=${MRR_CF_PR_URL:-}
  mrf_patch "$key" done "$(jq -nc --arg p "$pid" --arg s "$sha" --arg k "$rkind" --argjson t "$tc" --arg u "$pr_url" --argjson c "$agent_committed" \
    --arg d "$diag" --arg g "$green_at" --arg oc "$opc" --argjson rs "$rs" --arg kf "${MRR_KEPT_KEY:-}" \
    '{patch_id: $p, pushed_sha: $s, kind: $k, diagnosis: $d, test_changes: $t, agent_committed: $c, kept: null}
     + (if $kf == "" then {} else {kept_from: $kf[0:12]} end) + (if $u == "" then {} else {pr: $u} end)
     + (if $oc == "" then {} else {old_pr_closed: ($oc == "true")} end) + (if $rs == [] then {} else {resolved: $rs} end)
     + (if $g == "" then {green_check: "none: no red/green command for this item"} else {} end)')" "$red_at" "$green_at"
  [ -z "${MRR_KEPT_KEY:-}" ] || mrf_patch "$MRR_KEPT_KEY" "" '{"kept":null}' || true
  return 0
}

# _mrr_cf_own_pr_failed — the end of a row whose own PR did not open. With the
# branch pushed the fix is reachable there ($MRR_CF_BRANCH_EV, sent once more here
# in case the PATCH before the POST failed). Without it evidence.kept stays.
_mrr_cf_own_pr_failed() {
  local st=failed; [ "$MRR_CF_PR_WHY" != own-pr-closed ] || st=declined
  mrf_patch "$key" "$st" "$(jq -nc --arg w "$MRR_CF_PR_WHY" --argjson e "$MRR_CF_BRANCH_EV" '$e + {why: $w}')" "$red_at" "$green_at"
}

# THE PUSHED BRANCH. The fix of an own PR is on origin before the PR exists. So the
# row gets {branch, branch_sha, patch_id, kind, diagnosis, test_changes, resolved,
# agent_committed} and both check times right after the push, and drops
# evidence.kept. A POST that fails, or a machine that is lost after it, then costs
# no second call: mrr_next_try reads evidence.branch as a held fix.
# _mrr_cf_branch_note <branch> — writes them. Sets MRR_CF_BRANCH_EV.
_mrr_cf_branch_note() {
  MRR_CF_BRANCH_EV=$(jq -nc --arg b "$1" --arg s "$sha" --arg p "$pid" --arg k "$rkind" --arg d "$diag" --argjson t "$tc" --argjson r "$rs" --argjson a "$agent_committed" \
    '{branch: $b, branch_sha: $s, patch_id: $p, kind: $k, diagnosis: $d, test_changes: $t, resolved: $r, agent_committed: $a, kept: null}')
  mrf_patch "$key" "" "$MRR_CF_BRANCH_EV" "$red_at" "$green_at" || log "action=${key:0:12} branch $1 not recorded (HTTP ${JOBS_HTTP:-none})"
  return 0
}

# _mrr_cf_branch_retry — the retry of a row whose fix is on Mr Red's own branch
# ($MRR_KEPT_BRANCH, from _mrr_cf_kept_load). The branch was pushed after a green
# run and the PR's head did not move (mrf_work_start), so no check runs again: the
# check times are the ones of that run. Reads and sets the locals of _mrr_cf_work1.
_mrr_cf_branch_retry() {
  local br=$MRR_KEPT_BRANCH who=$n ls
  [ "$kind" != main ] || who=main
  sha=$(jq -r '.branch_sha // ""' <<<"$MRR_KEPT")
  # Only a name that _mrr_cf_deliver makes: a PR of any other branch is not Mr Red's.
  if [[ ! $br =~ ^mr-red/"$who"-"$fp12"(-r[0-9]+)?$ ]] || [[ ! $sha =~ ^[0-9a-f]{40}$ ]]; then mrf_patch "$key" failed '{"why":"own-branch-bad"}'; return 0; fi
  ls=$(mrf_git_auth "$MRF_SLUG" git -C "$MRF_WT" ls-remote origin "refs/heads/$br" 2>/dev/null) || { mrf_patch "$key" failed '{"why":"unread"}'; return 0; }
  # No tip = someone deleted the branch.
  [ "${ls%%[[:space:]]*}" = "$sha" ] || { mrf_patch "$key" failed '{"why":"own-branch-moved"}'; return 0; }
  read -r red_at green_at <<<"$(jq -r '"\(.red_at // "-") \(.green_at // "-")"' <<<"$MRR_KEPT")"
  red_at=${red_at#-}; green_at=${green_at#-}
  pid=$(jq -r '.patch_id // "none"' <<<"$MRR_KEPT"); tc=$(jq -c '.test_changes // []' <<<"$MRR_KEPT"); rkind=$(jq -r '.kind // "product"' <<<"$MRR_KEPT")
  rs=$(jq -c '.resolved // []' <<<"$MRR_KEPT"); diag=$(jq -r '.diagnosis // ""' <<<"$MRR_KEPT"); agent_committed=$(jq -r '.agent_committed == true' <<<"$MRR_KEPT")
  _mrr_cf_branch_note "$br"
  _mrr_cf_deliver "$br"
}

# THE KEPT FIX. An answered call is billed and never made again. So the commit is
# stored in evidence.kept of its row: {sha, mode, pack, cmds, kind, diagnosis,
# test_changes, resolved, agent_committed}. pack = a thin git pack in base64 of
# what the head and the base do not have. mrr_next_try gives a billed row with
# evidence.kept its :r<k> tries, and the work of that try starts from the pack.
# A pack over staff.mr-red.kept_fix_max_chars is not stored: the log says so and
# the row gets no retry, as every billed row without a kept fix.
_mrr_cf_keep() {
  local f max; f="$MRF_WTD/kept.b64"; max=$(_mrf_knob kept_fix_max_chars 9000)   # fallback 9000; row staff.mr-red.kept_fix_max_chars
  printf '%s\n' "$sha" "^$pre" "^origin/$base" | git -C "$MRF_WT" pack-objects --revs --thin --stdout -q 2>/dev/null | base64 | tr -d '\n' > "$f"
  if [ ! -s "$f" ] || [ "$(wc -c < "$f")" -gt "$max" ]; then log "action=${key:0:12} fix not kept ($(wc -c < "$f") chars, limit $max)"; return 0; fi
  mrf_patch "$key" "" "$(jq -nc --rawfile p "$f" --rawfile c "$cmds" --arg s "$sha" --arg m "$mode" --arg k "$rkind" --arg d "$diag" --argjson t "$tc" \
    --argjson r "$rs" --argjson a "$agent_committed" '{kept: {sha: $s, mode: $m, pack: $p, cmds: $c, kind: $k, diagnosis: $d, test_changes: $t, resolved: $r, agent_committed: $a}}')" \
    || log "action=${key:0:12} fix not kept (HTTP ${JOBS_HTTP:-none})"
  return 0
}

# _mrr_cf_kept_load <payload> <mode> — sets MRR_KEPT and MRR_KEPT_KEY from the
# newest codefix row of this head that holds a fix of that mode: its evidence.kept,
# or its pushed branch. For a branch it also sets MRR_KEPT_BRANCH, and MRR_KEPT is
# the evidence plus red_at and green_at. rc 0 found, 1 none, 2 not read (the
# caller must not pay for a new call).
_mrr_cf_kept_load() {
  local out r
  MRR_KEPT=""; MRR_KEPT_KEY=""; MRR_KEPT_BRANCH=""
  out=$(mrr_actions_get "$(jq -r '"fingerprint=\(.fingerprint)&target=\(.target | @uri)&limit=100"' <<<"$1")") || return 2
  r=$(jq -c --arg m "$2" 'if (.actions | type) != "array" then error("no actions") else . end
    | [.actions[] | select(.lever == "codefix") | . as $a | if (.evidence.kept | type) == "object" then select(.evidence.kept.mode == $m) | {fix: .evidence.kept, branch: ""}
        elif (.evidence.branch | type) == "string" and .evidence.branch != "" then select((.approach | sub(":r[0-9]+$"; "")) == $m)
          | {fix: (.evidence + {red_at: .verified_red_at, green_at: .verified_green_at} | del(.payload)), branch: .evidence.branch}
        else empty end | . + {key: $a.action_key}][0] // {}' <<<"$out" 2>/dev/null) || return 2
  [ "$r" != "{}" ] || return 1
  MRR_KEPT_KEY=$(jq -r .key <<<"$r"); MRR_KEPT=$(jq -c .fix <<<"$r"); MRR_KEPT_BRANCH=$(jq -r .branch <<<"$r")
}

# _mrr_cf_kept_restore <action key> — the kept commit at HEAD of the worktree, with
# this row's trailer. Prints `<sha> <patch-id>`. rc 1 when it is not a commit on
# the payload's head or on its parent. On the parent it replaces the tip, so rc 3
# when staff.mr-red.authority.force_push is not on now: it can have changed since
# the fix was made.
_mrr_cf_kept_restore() {
  local s p1 tip
  s=$(jq -r '.sha // ""' <<<"$MRR_KEPT"); [[ $s =~ ^[0-9a-f]{40}$ ]] || return 1
  jq -r '.pack // ""' <<<"$MRR_KEPT" | base64 -d 2>/dev/null | git -C "$MRF_WT" index-pack --stdin --fix-thin >/dev/null 2>&1 || return 1
  tip=$(git -C "$MRF_WT" rev-parse HEAD) && p1=$(git -C "$MRF_WT" rev-parse -q --verify "$s^1") || return 1
  if [ "$p1" != "$tip" ]; then
    [ "$p1" = "$(git -C "$MRF_WT" rev-parse -q --verify 'HEAD^1')" ] || return 1
    [ "$(mrr_setting authority.force_push off 2>/dev/null)" = on ] || return 3   # fallback off; row staff.mr-red.authority.force_push
  fi
  git -C "$MRF_WT" reset -q --hard "$s" >/dev/null 2>&1 && git -C "$MRF_WT" clean -ffdq >/dev/null 2>&1 || return 1
  git -C "$MRF_WT" log -1 --format=%B | sed "s/^Mr-Red-Action: .*/Mr-Red-Action: $1/" \
    | gi_git -C "$MRF_WT" commit -q --amend -F - >/dev/null 2>&1 || return 1
  s=$(git -C "$MRF_WT" rev-parse HEAD) || return 1
  printf '%s %s\n' "$s" "$(git -C "$MRF_WT" diff --no-ext-diff --no-textconv HEAD^1 HEAD | git patch-id --stable | cut -d' ' -f1)"
}

# _mrr_cf_push_why <pay> — after a failed push to the PR head: prints why the
# replacement path must NOT run (head-moved-at-push, pr-closed-at-push,
# pr-unread-at-push, push-failed), or nothing when it may run.
_mrr_cf_push_why() {
  local pay="$1" repo n head t
  repo=$(jq -r .repo <<<"$pay"); n=$(jq -r '.target | ltrimstr("#")' <<<"$pay"); head=$(jq -r '.head // ""' <<<"$pay")
  t="$MRF_WTD/pr-at-push.json"
  [[ $n =~ ^[0-9]+$ ]] && GH_REASON=write-readback gh_rest GET "repos/$repo/pulls/$n" > "$t" 2>/dev/null || { echo pr-unread-at-push; return 0; }
  [ "$(jq -r '.state // ""' "$t")" = open ] || { echo pr-closed-at-push; return 0; }
  [ "$(jq -r '.head.sha // ""' "$t")" = "$head" ] || { echo head-moved-at-push; return 0; }
  mrf_push_refused || { echo push-failed; return 0; }
  return 0
}

# _mrr_cf_own_pr <pay> <branch> <base> <title> <test-change lines> <first body line> [<pushed branch>]
# — push <branch>, record it in the row and open Mr Red's own PR with the
# own_pr_labels. With <pushed branch> there is no push: the PRs of the branch are
# read first, and an open one is used. Sets MRR_CF_PR_URL. On rc 1 MRR_CF_PR_WHY is
# push-failed (no PR exists), own-pr-unread (GitHub gave no readable answer: the PR
# may exist) or own-pr-closed (a person closed it: no new one).
_mrr_cf_own_pr() {
  local pay="$1" br="$2" base="$3" title="$4" tl="$5" first="$6" pushed="${7:-}" repo labels num="" l
  repo=$(jq -r .repo <<<"$pay"); MRR_CF_PR_URL=""; MRR_CF_PR_WHY=push-failed
  if [ -z "$pushed" ]; then
    MRR_CF_BRANCH_EV='{}'
    mrf_push "$MRF_WT" "$br" || return 1
    _mrr_cf_branch_note "$br"
  else
    _mrr_cf_own_pr_find || return 1
  fi
  [ -n "$num" ] || _mrr_cf_own_pr_open || return 1
  labels=$(mrr_setting own_pr_labels mr-red 2>/dev/null)   # fallback mr-red; row staff.mr-red.own_pr_labels
  while IFS= read -r l; do
    [ -n "$l" ] && { TRK_SLUG="$repo" trk_gh_label_add "$num" "$l" >/dev/null < /dev/null || true; }
  done < <(jq -rn --arg l "$labels" '$l | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))[]')
  return 0
}

# _mrr_cf_own_pr_find — the PRs of the pushed branch $br. rc 0 with num set: one is
# open. rc 0 with num empty: none was opened. rc 1: unread, or only a closed one.
# Reads and sets the locals of _mrr_cf_own_pr.
_mrr_cf_own_pr_find() {
  local r
  r=$(GH_REASON=write-readback gh_rest GET "repos/$repo/pulls?head=${repo%%/*}:$(jq -rn --arg b "$br" '$b | @uri')&state=all&per_page=10" \
    | jq -r --arg b "$br" 'if type != "array" then error("no list") else . end | map(select(.head.ref == $b))
      | (map(select(.state == "open")) | first) as $o | if $o != null then "open \($o.number) \($o.html_url)" elif . == [] then "none" else "closed" end' 2>/dev/null) || r=""
  case "$r" in
    "open "*) read -r _ num MRR_CF_PR_URL <<<"$r" ;;
    none) ;;
    closed) MRR_CF_PR_WHY=own-pr-closed; return 1 ;;
    *) MRR_CF_PR_WHY=own-pr-unread; return 1 ;;
  esac
}

# _mrr_cf_own_pr_open — the body and the POST of the own PR. Reads and sets the
# locals of _mrr_cf_own_pr.
_mrr_cf_own_pr_open() {
  local t="$MRF_WTD/pr.json" ticket; ticket=$(jq -r '.ticket // ""' <<<"$pay")
  jq -rn --arg f "$first" --arg tl "$tl" --arg fp "$(jq -r '.fingerprint[0:12]' <<<"$pay")" --arg c "$(jq -r '.checks | join(", ")' <<<"$pay")" '
    [(if $f == "" then empty else $f end), "Mr Red fixed the red check(s) \($c). The checks ran red on the old tree and green on this one.",
     (if $tl == "" then empty else $tl end), "<!-- mr-red:replacement \($fp) -->"] | join("\n\n")' > "$t.body" || return 1
  # >>> pr trailers (BH-3987)
  # The lane opened it, for the item's ticket (none for a main red). A failed
  # write is one stderr line and the PR opens without trailers.
  if [ "$(type -t pr_trailers_apply)" = function ]; then
    pr_trailers_apply "$t.body" lane:staff-mr-red "${ticket:-none}" \
      || echo "mr-red codefix: pr trailers: could not write $t.body — PR opened without trailers" >&2
  else
    echo "mr-red codefix: pr trailers: bin/lib/pr-trailers.sh not loaded — PR opened without trailers" >&2
  fi
  jq -n --arg t "$title" --arg h "$br" --arg b "$base" --rawfile body "$t.body" '{title: $t, head: $h, base: $b, body: $body}' > "$t" || return 1
  gh_rest POST "repos/$repo/pulls" --input "$t" > "$t.out" || { [[ ${GH_REST_STATUS:-000} =~ ^[45] ]] || MRR_CF_PR_WHY=own-pr-unread; return 1; }
  # <<< pr trailers
  num=$(jq -r '.number // empty' "$t.out"); MRR_CF_PR_URL=$(jq -r '.html_url // empty' "$t.out")
  [ -n "$num" ] || { MRR_CF_PR_WHY=own-pr-unread; return 1; }
  return 0
}
