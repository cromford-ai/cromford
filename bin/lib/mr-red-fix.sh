#!/bin/bash
# bin/lib/mr-red-fix.sh — BH-9541 (BH-9532.2): the shared side of Mr Red's two
# pushing levers, bin/staff/mr-red.d/20-mechanical.sh and 30-codefix.sh. It
# defines functions only, runs nothing on source and builds no path from an
# empty root: the root is ${HARNESS:-${H:-}}, and an empty root is rc 1.
# The callers load bin/jobs-client.sh, bin/lib/staff-contract.sh,
# bin/lib/gh-rest.sh and bin/lib/mr-red.sh first; jq and git are needed.
#
# HUB SIDE (the tick, while a lever matches):
#   mrf_job_log <repo> <job_id>   the path of the job's log, cut to
#                                 staff.mr-red.log_max_kb KB (fallback 512),
#                                 cached at state/mr-red/checks/log__<repo>__<id>.txt
#                                 (a completed job's log does not change). A
#                                 longer log keeps its first and its last half
#                                 of that size: failures print at the end. rc 2
#                                 = GitHub answered 404 (the job has no log);
#                                 rc 1 = unreadable for any other reason.
#   mrf_item_logs <item>          reads the log of every failed run of the item
#                                 (conclusion failure, timed_out, cancelled).
#                                 Sets MRF_LOGS (one path per line) and
#                                 MRF_LOGS_OK (1 every log read, 0 one failed).
#                                 Two runs have no log to read and do not count
#                                 as failed: a check run of another app (its
#                                 URL is no /actions/runs/ URL), and a cancelled
#                                 job with no log (404: it never started).
#                                 Memoized per fingerprint inside one shell.
#   mrf_log_text                  the MRF_LOGS text with the GitHub timestamp
#                                 prefix cut off each line.
#   mrf_log_window <n>            `(lines a to b of <total>)`, then at most <n>
#                                 lines of that text around its first failure
#                                 line (FAIL, FAILED, TIMEOUT, not ok, rc=<non-zero>
#                                 or ##[error]; a `FAIL: 0` count is none). No
#                                 such line = the last <n> lines.
#   mrf_mig_gated <item>          rc 0 when a check is in
#                                 staff.mr-red.migration_gate_checks.
#   mrf_fixable <item>            the gate of both pushing levers: class
#                                 pr-red, no resolver claim, not in the merge
#                                 queue (label queued or checking: hold_push
#                                 refuses that push), not migration gated, every
#                                 failed log read (else MRR_LOGS_UNREAD=1).
#   mrf_dispatch, mrf_drain, mrf_reoffer: the queue in the row (below).
#   mrf_payload <argument>        pool side: the payload of a lane-run argument
#                                 (below: THE PAYLOAD). rc 1 = there is no work.
#   mrf_gate_open <payload> [<red_at>]
#                                 mrf_still_needed, recorded: rc 0 go on, rc 1
#                                 the row has its end (done recovered, declined)
#                                 or was closed by someone else.
#   mrf_hold_verdict <item or payload>
#                                 hold_push_verdict of its project and head_ref,
#                                 the text on stdout: rc 0 clear, 1 held, 2 not
#                                 read. It writes no row, so the hub asks it too.
#   mrf_gate_hold <payload> [<red_at>]
#                                 mrf_hold_verdict, recorded: rc 1 = declined
#                                 held, or declined unread.
#   mrf_work_start <payload>      mrf_gate_open, the head gate, then
#                                 mrf_worktree at the payload head. rc 1 = the
#                                 row is recorded (declined, done recovered,
#                                 failed) and the work stops. Sets MRF_BASE,
#                                 the branch every merge, diff and check of
#                                 the work reads as origin/$MRF_BASE: main for
#                                 target_kind main, else the payload's base. No
#                                 base, or one _mrf_path_ok refuses = declined
#                                 base-unknown, never main. The head gate
#                                 (target_kind pr): head_repo must equal repo,
#                                 else declined fork-head (a fork branch is not
#                                 on origin, and a push of its name to origin
#                                 writes a base-repo branch); head_ref must not
#                                 be main, master or the base, else declined
#                                 head-ref-protected. A row that goes on gets
#                                 evidence work_started_at: that moves its
#                                 updated_at, the clock of mrr_stale_sweep.
#                                 Before that, mrf_gate_hold, the verdict that
#                                 the push obeys: no check, no agent call and no
#                                 push for a held ticket.
# POOL SIDE (bin/staff/mr-red.sh work):
#   mrf_still_needed <payload>    rc 0 needed; rc 1 not, why on stdout
#                                 (row-state, closed, head-moved, queued: the PR
#                                 is in the merge queue, resolver-claim, unread);
#                                 rc 2 the PR tip is
#                                 this action's own commit (a push landed and
#                                 the PATCH did not): stdout `recovered <sha>`.
#   mrf_git_auth <slug> <command...>
#                                 runs one command (git, or a function that
#                                 runs git) in a subshell with the repo's token
#                                 as an http.extraHeader for github.com, through
#                                 GIT_CONFIG_* env: never in argv, a URL, a row
#                                 or a log. The token is bin/gh-token.sh
#                                 --min-life staff.mr-red.git_token_min_life_s
#                                 (fallback 600). Used for the fetches, the
#                                 worktree, the blob fetch, a merge and the push;
#                                 the agent and the checks run outside it. No
#                                 token = the command runs bare. With
#                                 LANE_RUN_WARM_URL_BASE set (tests) no token is
#                                 read. git is the safe one (_mrf_git_safe).
#   _mrf_git_safe                 defines a function `git` in the current shell.
#                                 mrf_worktree calls it, so it holds for every git
#                                 command of the work: the clone is shared, and an
#                                 agent or a check can leave a command in its
#                                 config. Off: the hooks, fsmonitor, signatures,
#                                 every filter.*, and merge.*.driver (git's own
#                                 text merge runs); with the token header also the
#                                 credential helper, askpass and sshCommand. A
#                                 remote.*.uploadpack or receivepack cannot be
#                                 overridden: a command that can hold a token is
#                                 then refused (rc 128). The
#                                 tokens of MRF_NO_GH and MRF_NO_SECRET are out of
#                                 its environment, but not for a command under
#                                 mrf_git_auth or the clone's ensure that got no
#                                 token header (MRF_GIT_NET). A diff that prints a
#                                 patch needs --no-ext-diff --no-textconv: an empty
#                                 diff.external is an error in git. The agent and
#                                 the checks do not get this function.
#   mrf_worktree <project> <repo> <ref> <sha> <base>
#                                 lw_warm_ensure <project> makes or fetches the
#                                 clone (rc 3 = no clone, LW_WARM_WHY says why),
#                                 then fetches <base> to refs/remotes/origin/<base>
#                                 (a failed fetch is rc 1: an old ref is never
#                                 used), then makes a detached worktree of the
#                                 project checkout (${REPOS_ROOT}, else
#                                 <root>/../repos) at <sha>, removed on EXIT.
#                                 The clone is partial (blob:none), so the blobs
#                                 of the diffs to the base are fetched here: the
#                                 later local steps need no network. Sets
#                                 MRF_WT, MRF_REPO, MRF_SLUG.
#   mrf_verify_cmds <wt> <class>  the red/green commands, from fixed forms only
#                                 (never text copied out of a log), one
#                                 `<kind> <path>` per line, read from
#                                 mrf_log_text: `pdb .`, `suite tests/<x>.sh`,
#                                 `nosandbox tests/<x>.sh`, `check bin/<x>.sh`,
#                                 `nodetest <path>.test.js`. Each path must
#                                 match ^[A-Za-z0-9._/-]+$, hold no `..` and
#                                 exist in <wt>. The names on a failure line
#                                 (rc=<non-zero>, then FAIL, TIMEOUT, not ok)
#                                 come before the other names. At most
#                                 staff.mr-red.verify_cmds_max (fallback 5).
#   mrf_run_checks <wt> <cmds-file>
#                                 prints red, green or norun; the first 40
#                                 lines of output go to MRF_CHECK_OUT (a file).
#                                 norun = a command ended 124, 125, 126, 127 or
#                                 137, or the tree could not be prepared: that
#                                 is no proof of anything, it wins over red and
#                                 stops the list. First _mrf_prep: the tree's
#                                 own bin/compose-test-catalogs.sh, and npm ci
#                                 --ignore-scripts in the package of a nodetest
#                                 with no node_modules. No command gets the list
#                                 as its stdin, a GitHub token or the lane
#                                 secret. Each runs under `timeout
#                                 staff.mr-red.verify_timeout_s` (fallback 900).
#   mrf_tree_clean <wt>           the tree and the index go back to HEAD, and
#                                 each untracked file goes (ignored files stay):
#                                 what a check wrote is no part of a fix.
#   mrf_dirt <wt>                 `<hash>\t<path>` per path that differs from HEAD
#                                 (hash `new` = untracked, `gone` = deleted).
#                                 Paths are raw, never quoted by git.
#   mrf_stage <wt>                stdin: paths, one per line. Stages exactly these
#                                 (added, changed or deleted), then makes the tree
#                                 equal to the index: the green run tests what
#                                 is pushed. rc 1 = a path could not be staged.
#   mrf_commit <wt> <msg> <action_key>
#                                 commits the index only, with the trailer
#                                 `Mr-Red-Action: <key>`; prints `<sha>
#                                 <patch_id>` (git patch-id --stable of the
#                                 diff from the first parent).
#   mrf_push <wt> <ref> [<lease-sha>]
#                                 hold_push of HEAD to <ref>. The lease is the
#                                 head the work started from (the payload's),
#                                 never a tip read at push time: that lease
#                                 lets git drop a commit someone pushed during
#                                 the fix. No lease = `new` for Mr Red's own
#                                 mr-red/* branch, rc 4 for any other ref.
#                                 rc 0 pushed, 4 rejected. Never pushes to main, master,
#                                 HEAD or $MRF_BASE (the PR base): rc 4. The
#                                 push's stderr goes to $MRF_PUSH_ERR (a file).
#   mrf_row_open <payload> [<red_at> [<green_at>]]
#                                 right before a push: rc 0 the row is still
#                                 started or dispatched. rc 1 do not push: the
#                                 row was closed (one log line, the row is left
#                                 as it is), or it cannot be read (failed unread).
#   mrf_push_refused              rc 0 when $MRF_PUSH_ERR shows that the remote
#                                 refused the push (a hook, a protected branch,
#                                 no permission, non-fast-forward); rc 1 for any
#                                 other failure (network, auth, unknown).
#   mrf_pr_body_line <repo> <n> <line> <marker>
#                                 appends `<line> <marker>` to the PR body once.
#   mrf_patch <key> <state> <evidence-json> [<red_at> [<green_at>]]
#                                 PATCH /api/mr-red/actions/<key>; an empty
#                                 <state> keeps the row's state (evidence only).
#                                 The route refuses a row with too much evidence
#                                 (400). An end state is then sent once more with
#                                 less: strings cut to staff.mr-red.diagnosis_chars,
#                                 test_changes as {file, loosened}, no payload,
#                                 trimmed true. evidence.kept stays in the row;
#                                 only when this is refused too, a last send also
#                                 drops it. So the row always gets its end.
#   mrf_post_row <json>           POST /api/mr-red/actions; prints the key.
# Note: docs/notes/2026-11-28-BH-9541-mr-red-fix.md.
# The one raw `gh api` call (the job-log BYTES in mrf_job_log: not JSON, so not
# gh_rest) arms the repo's App token first and resets only what it armed.
# gh-identity: app-token

_mrf_root() { local r="${HARNESS:-${H:-}}"; [ -n "$r" ] || return 1; printf '%s\n' "$r"; }
mrf_now() { date -u +%FT%TZ; }
# gi_git: Mr Red pushes his commits, so they carry the fleet's commit identity.
# With no lib, gi_git is not a command and the commit fails: nothing is pushed.
# shellcheck source=bin/lib/git-identity.sh
. "${HARNESS:-${H:-}}/bin/lib/git-identity.sh" 2>/dev/null || . "${BASH_SOURCE[0]%/*}/git-identity.sh" 2>/dev/null || true
_mrf_knob() { # _mrf_knob <key> <fallback> — a staff.mr-red.<key> number row
  if command -v staff_knob >/dev/null 2>&1; then staff_knob mr-red "$1" "$2"; else printf '%s\n' "$2"; fi
}
# _mrf_auth_lib — bin/lib/gh-app-auth.sh (gh_auth_for, gh_auth_reset). rc 1 = not there.
_mrf_auth_lib() {
  declare -F gh_auth_for >/dev/null || . "${HARNESS:-${H:-}}/bin/lib/gh-app-auth.sh" 2>/dev/null || . "${BASH_SOURCE[0]%/*}/gh-app-auth.sh" 2>/dev/null
  declare -F gh_auth_for >/dev/null
}
_mrf_path_ok() { [[ ${1:-} =~ ^[A-Za-z0-9._/-]+$ ]] && [[ $1 != *..* ]] && [[ $1 != /* ]]; }

mrf_job_log() {
  local repo="${1:-}" id="${2:-}" root dir f kb tmp armed max size rc
  root=$(_mrf_root) || return 1
  [[ $repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ $id =~ ^[0-9]{1,20}$ ]] || return 1
  dir="$root/state/mr-red/checks"; f="$dir/log__${repo//\//_}__$id.txt"
  [ -s "$f" ] && { printf '%s\n' "$f"; return 0; }
  kb=$(_mrf_knob log_max_kb 512)   # fallback 512; row staff.mr-red.log_max_kb
  mkdir -p "$dir" 2>/dev/null || return 1
  # The C0 tick prunes *.json here; the logs are pruned at 2 x lookback_h
  # (fallback 24; row staff.mr-red.lookback_h), the same window.
  find "$dir" -maxdepth 1 -type f -name 'log__*.txt' -mmin +$(( $(_mrf_knob lookback_h 24) * 120 )) -delete 2>/dev/null
  tmp=$(mktemp "${TMPDIR:-/tmp}/mrf-log.XXXXXX") || return 1
  armed=0; _mrf_auth_lib && gh_auth_for "$repo" && armed=1
  if ! gh api --allow-escape-sequences "repos/$repo/actions/jobs/$id/logs" > "$tmp" 2>"$tmp.err" </dev/null; then
    gh api "repos/$repo/actions/jobs/$id/logs" > "$tmp" 2>>"$tmp.err" </dev/null || : > "$tmp" # escape-flag-exempt: bare retry for a gh too old to know the flag (the flagged read on the line above failed)
  fi
  [ "$armed" = 1 ] && gh_auth_reset
  if [ ! -s "$tmp" ]; then
    rc=1; grep -q 'HTTP 404' "$tmp.err" 2>/dev/null && rc=2
    rm -f "$tmp" "$tmp.err"; return "$rc"
  fi
  max=$((kb * 1024)); size=$(wc -c < "$tmp")
  if [ "$size" -le "$max" ]; then cat "$tmp" > "$f.tmp"
  else { head -c $((max / 2)) "$tmp"; printf '\n[mr-red: %s bytes of this log left out]\n' "$((size - max / 2 * 2))"; tail -c $((max / 2)) "$tmp"; } > "$f.tmp"; fi \
    && mv -f "$f.tmp" "$f"
  rm -f "$tmp" "$tmp.err"
  printf '%s\n' "$f"
}

# The failed runs that have a log to read (jq, on one run).
MRF_LOG_RUNS_JQ='select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "cancelled")
  | select((.html_url // "") | . == "" or test("/actions/runs/[0-9]")) | select(.id != null)'
mrf_item_logs() {
  local it="${1:-}" fp repo id p concl rc
  fp=$(jq -r '.fingerprint // ""' <<<"$it" 2>/dev/null)
  [ -n "$fp" ] && [ "${MRF_LOGS_FP:-}" = "$fp" ] && return 0
  MRF_LOGS=""; MRF_LOGS_OK=1; MRF_LOGS_FP="$fp"
  repo=$(jq -r '.repo // ""' <<<"$it")
  while IFS=$'\t' read -r id concl; do
    [ -n "$id" ] || continue
    p=$(mrf_job_log "$repo" "$id"); rc=$?
    if [ "$rc" = 0 ]; then MRF_LOGS+="$p"$'\n'
    elif [ "$rc" = 2 ] && [ "$concl" = cancelled ]; then :   # it never started: no log exists
    else MRF_LOGS_OK=0; fi
  done < <(jq -r '.failed_runs[]? | '"$MRF_LOG_RUNS_JQ"' | "\(.id)\t\(.conclusion)"' <<<"$it" 2>/dev/null)
  return 0
}

mrf_log_text() {
  local p
  while IFS= read -r p; do
    [ -n "$p" ] && [ -r "$p" ] && sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z //' "$p"
  done <<<"${MRF_LOGS:-}"
}

mrf_log_window() {
  mrf_log_text | awk -v n="${1:-200}" '
    { L[NR] = $0 }
    !hit { s = $0; gsub(/FAIL(ED)?[:= ]*0([^0-9]|$)/, " ", s)
      if (s ~ /##\[error\]/ || s ~ /(^|[^A-Za-z0-9_])rc=[1-9]/ || s ~ /(^|[^A-Za-z0-9_])(FAIL|FAILED|TIMEOUT|not ok)([^A-Za-z0-9_]|$)/) hit = NR }
    END {
      a = hit ? hit - int(n / 2) : NR - n + 1
      if (a > NR - n + 1) a = NR - n + 1
      if (a < 1) a = 1
      b = a + n - 1; if (b > NR) b = NR
      printf "(lines %d to %d of %d)\n", a, b, NR
      for (i = a; i <= b; i++) print L[i]
    }'
}

mrf_patch() {
  local key="${1:-}" st="${2:-}" ev="${3:-}" f rc less; [ -n "$ev" ] || ev='{}'
  f=$(mktemp "${TMPDIR:-/tmp}/mrf-patch.XXXXXX") || return 1
  jq -nc --arg s "$st" --argjson e "$ev" --arg r "${4:-}" --arg g "${5:-}" \
    '(if $s == "" then {} else {state: $s} end) + {evidence_json: $e} + (if $r == "" then {} else {verified_red_at: $r} end)
     + (if $g == "" then {} else {verified_green_at: $g} end)' > "$f" || { rm -f "$f"; return 1; }
  JOBS_HTTP=""; mrr_action_patch "$key" "$(cat "$f")" >/dev/null; rc=$?
  if [ "$rc" != 0 ] && [ "${JOBS_HTTP:-}" = 400 ] && [ -n "$st" ]; then
    less=$(jq -c --argjson n "$(_mrf_knob diagnosis_chars 500)" '.evidence_json |= (walk(if type == "string" then .[:$n] else . end)   # fallback 500; row staff.mr-red.diagnosis_chars
      | if (.test_changes | type) == "array" then .test_changes |= map({file, loosened}) else . end | . + {payload: null, resolved: null, trimmed: true})' "$f")
    JOBS_HTTP=""; mrr_action_patch "$key" "$less" >/dev/null; rc=$?
    if [ "$rc" != 0 ] && [ "${JOBS_HTTP:-}" = 400 ]; then mrr_action_patch "$key" "$(jq -c '.evidence_json.kept = null' <<<"$less")" >/dev/null; rc=$?; fi
  fi
  rm -f "$f"
  return "$rc"
}

mrf_post_row() {
  local out
  out=$(mrr_action_post "${1:-}") || return 1
  jq -er '.action.action_key' <<<"$out"
}

mrf_still_needed() {
  local pay="${1:-}" fp tgt kind repo n head key t st project ticket
  fp=$(jq -r '.fingerprint // ""' <<<"$pay"); tgt=$(jq -r '.target // ""' <<<"$pay")
  key=$(jq -r '.action_key // ""' <<<"$pay"); kind=$(jq -r '.target_kind // "pr"' <<<"$pay")
  repo=$(jq -r '.repo // ""' <<<"$pay"); head=$(jq -r '.head // ""' <<<"$pay")
  project=$(jq -r '.project // ""' <<<"$pay"); ticket=$(jq -r '.ticket // ""' <<<"$pay")
  t=$(mktemp "${TMPDIR:-/tmp}/mrf-need.XXXXXX") || { echo unread; return 1; }
  # 1 the row is still open (the tick PATCHes dispatched right after the enqueue).
  if ! mrr_actions_get "fingerprint=$fp&target=$(jq -rn --arg x "$tgt" '$x|@uri')&limit=100" > "$t"; then rm -f "$t"; echo unread; return 1; fi
  st=$(jq -r --arg k "$key" '[.actions[]? | select(.action_key == $k) | .state][0] // ""' "$t")
  case "$st" in dispatched|started) ;; *) rm -f "$t"; echo "row-state"; return 1 ;; esac
  if [ "$kind" = main ]; then
    if ! GH_REASON=backstop gh_rest GET "repos/$repo/commits/main" > "$t"; then rm -f "$t"; echo unread; return 1; fi
    [ "$(jq -r '.sha // ""' "$t")" = "$head" ] || { rm -f "$t"; echo head-moved; return 1; }
    rm -f "$t"; return 0
  fi
  n=${tgt#\#}
  [[ $n =~ ^[0-9]+$ ]] || { rm -f "$t"; echo unread; return 1; }
  if ! GH_REASON=backstop gh_rest GET "repos/$repo/pulls/$n" > "$t"; then rm -f "$t"; echo unread; return 1; fi
  [ "$(jq -r '.state // ""' "$t")" = open ] || { rm -f "$t"; echo closed; return 1; }
  local now_head; now_head=$(jq -r '.head.sha // ""' "$t")
  if [ "$now_head" != "$head" ]; then
    # A push of this action that landed before its PATCH: the tip carries the trailer.
    if GH_REASON=backstop gh_rest GET "repos/$repo/commits/$now_head" > "$t" \
       && jq -e --arg k "$key" '(.commit.message // "") | contains("Mr-Red-Action: " + $k)' "$t" >/dev/null 2>&1; then
      rm -f "$t"; echo "recovered $now_head"; return 2
    fi
    rm -f "$t"; echo head-moved; return 1
  fi
  # Retargeted after the tick: this payload fixes the PR against its old base. The
  # row is transient (mr-red-loop.sh), so the next tick tries again on the new one.
  if ! jq -e --arg b "$(jq -r '.base // ""' <<<"$pay")" '$b == "" or (.base.ref // "") == $b' "$t" >/dev/null 2>&1; then rm -f "$t"; echo base-moved; return 1; fi
  # In the merge queue: hold_push refuses the push (BH-10201), so nothing is spent.
  if jq -e 'any(.labels[]?.name; . == "queued" or . == "checking")' "$t" >/dev/null 2>&1; then rm -f "$t"; echo queued; return 1; fi
  # 4 no blocked-resolver fix round holds the ticket. Limit: fallback 500; row staff.mr-red.fix_rounds_read_limit
  # The route answers 400 over 500 (LIST_MAX of worker/jobs/src/routes/fix-rounds.js), so a larger row reads 500.
  if [ -n "$ticket" ] && [ -n "$project" ]; then
    local lim; lim=$(_mrf_knob fix_rounds_read_limit 500); [ "$lim" -le 500 ] 2>/dev/null || lim=500
    if ! _jobs_req GET "/api/fix-rounds?project=$project&status=claimed&limit=$lim" > "$t"; then rm -f "$t"; echo unread; return 1; fi
    if jq -e --arg k "$ticket" '[.fix_round_jobs[]? | select((.cap_key // "" | ascii_upcase) == ($k | ascii_upcase))] | length > 0' "$t" >/dev/null 2>&1; then
      rm -f "$t"; echo resolver-claim; return 1
    fi
  fi
  rm -f "$t"; return 0
}

mrf_cleanup() {
  [ -n "${MRF_WT:-}" ] && [ -n "${MRF_REPO:-}" ] && git -C "$MRF_REPO" worktree remove --force "$MRF_WT" >/dev/null 2>&1
  [ -n "${MRF_WTD:-}" ] && rm -rf "$MRF_WTD"
  MRF_WT=""; MRF_WTD=""
}

# _mrf_git_safe — defines `git` in the current shell. The env config is read after the
# clone's own config, so it wins. The names are read on each call: an agent or a check
# can add a filter or a driver to the shared clone during the work.
_mrf_git_safe() {
  git() (
    # The options before the subcommand say which repository: `git -c k=v -C <dir>` too.
    at=(); o=("$@")
    for ((n = 0; n < ${#o[@]}; n++)); do
      case "${o[n]}" in
        -C|--git-dir|--work-tree) at+=("${o[n]}" "${o[n + 1]:-}"); n=$((n + 1)) ;;
        -c|--namespace|--config-env) n=$((n + 1)) ;;
        --git-dir=*|--work-tree=*) at+=("${o[n]}") ;;
        -*) ;;
        *) break ;;
      esac
    done
    i=${GIT_CONFIG_COUNT:-0}; hdr=0
    for ((n = 0; n < i; n++)); do
      v="GIT_CONFIG_KEY_$n"; v=${!v:-}; case "${v,,}" in http.*extraheader) hdr=1 ;; esac
    done
    # With no token header, a command that needs the network keeps the environment:
    # the box's own credential helper can need it.
    if [ "$hdr" = 1 ] || [ "${MRF_GIT_NET:-0}" != 1 ]; then
      for v in "${MRF_NO_GH[@]}" "${MRF_NO_SECRET[@]}"; do case "$v" in -u|GIT_CONFIG_COUNT) ;; *) unset "$v" ;; esac; done
    fi
    put() { export "GIT_CONFIG_KEY_$i=$1" "GIT_CONFIG_VALUE_$i=$2"; i=$((i + 1)); }
    for v in core.fsmonitor=false core.hooksPath=/dev/null core.alternateRefsCommand=true commit.gpgSign=false \
      log.showSignature=false merge.verifySignatures=false push.gpgSign=false submodule.recurse=false gc.auto=0 maintenance.auto=false; do
      put "${v%%=*}" "${v#*=}"
    done
    # No stdin: some callers pipe data to git.
    while IFS= read -r -d '' v; do
      case "$v" in
        *.required) put "$v" false ;;
        merge.*) put "$v" 'git merge-file --marker-size=%L -L ours -L base -L theirs %A %O %B' ;;
        # git takes the first value of these, so the env cannot win: no run with a token.
        remote.*) [ "$hdr${MRF_GIT_NET:-0}" = 00 ] || { echo "mr-red: $v is set in the clone: git is refused" >&2; exit 128; } ;;
        *) put "$v" "" ;;
      esac
    done < <(command git ${at[@]+"${at[@]}"} config -z --name-only \
      --get-regexp '^(filter\..*\.(clean|smudge|process|required)|merge\..*\.driver|remote\..*\.(uploadpack|receivepack))$' </dev/null 2>/dev/null)
    if [ "$hdr" = 1 ]; then
      put credential.helper ""
      export GIT_ASKPASS=/bin/false GIT_SSH_COMMAND=ssh GIT_ALLOW_PROTOCOL=file:http:https:ssh   # no git://: core.gitProxy is a command
    fi
    export GIT_CONFIG_COUNT=$i
    command git "$@"
  )
}

mrf_git_auth() {
  local slug="${1:-}" root tok=""
  shift
  if [ -n "$slug" ] && [ -z "${LANE_RUN_WARM_URL_BASE:-}" ] && root=$(_mrf_root); then
    tok=$("$root/bin/gh-token.sh" --min-life "$(_mrf_knob git_token_min_life_s 600)" "$slug" 2>/dev/null)   # fallback 600; row staff.mr-red.git_token_min_life_s
  fi
  (
    _mrf_git_safe
    if [ -n "$tok" ]; then
      export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://github.com/.extraHeader
      GIT_CONFIG_VALUE_0="Authorization: Basic $(printf 'x-access-token:%s' "$tok" | base64 -w 0)"
      export GIT_CONFIG_VALUE_0
    fi
    export GIT_TERMINAL_PROMPT=0
    MRF_GIT_NET=1
    "$@"
  )
}

# _mrf_hydrate <wt> <base> — read the diffs that the later steps read (the PR's,
# the one to the base's tip, the head commit's), so a partial clone has the blobs.
_mrf_hydrate() {
  git -C "$1" diff --no-ext-diff --no-textconv "origin/$2...HEAD" >/dev/null 2>&1 && git -C "$1" diff --no-ext-diff --no-textconv HEAD "origin/$2" >/dev/null 2>&1 || return 1
  ! git -C "$1" rev-parse -q --verify 'HEAD^' >/dev/null 2>&1 || git -C "$1" diff --no-ext-diff --no-textconv 'HEAD^' HEAD >/dev/null 2>&1
}

mrf_worktree() {
  local project="${1:-}" repo="${2:-}" ref="${3:-}" sha="${4:-}" base="${5:-}" root rr n
  root=$(_mrf_root) || return 1
  [[ $project =~ ^[a-z0-9][a-z0-9._-]*$ ]] && [[ $sha =~ ^[0-9a-f]{40}$ ]] && _mrf_path_ok "$base" || return 1
  _mrf_git_safe
  rr="${REPOS_ROOT:-${root%/*}/repos}"
  MRF_REPO="$rr/$project"; MRF_PROJECT="$project"; MRF_SLUG="$repo"
  # shellcheck source=bin/lib/lane-run-warm.sh
  declare -F lw_warm_ensure >/dev/null || . "$root/bin/lib/lane-run-warm.sh" 2>/dev/null || . "${BASH_SOURCE[0]%/*}/lane-run-warm.sh" 2>/dev/null \
    || { LW_WARM_WHY="bin/lib/lane-run-warm.sh not found"; return 3; }
  MRF_GIT_NET=1 REPOS_ROOT="$rr" lw_warm_ensure "$project" || return 3
  [ -e "$MRF_REPO/.git" ] || { LW_WARM_WHY="no clone of $project after the ensure"; return 3; }
  mrf_git_auth "$repo" git -C "$MRF_REPO" fetch -q origin "+refs/heads/$base:refs/remotes/origin/$base" >/dev/null 2>&1 || return 1
  if [ -n "$ref" ] && _mrf_path_ok "$ref"; then
    mrf_git_auth "$repo" git -C "$MRF_REPO" fetch -q origin "+refs/heads/$ref:refs/remotes/origin/$ref" >/dev/null 2>&1 || true
  fi
  # In a partial clone the test of a missing commit is a fetch, so it has the token.
  if ! mrf_git_auth "$repo" git -C "$MRF_REPO" cat-file -e "$sha^{commit}" 2>/dev/null; then
    n="${MRF_PR_NUMBER:-}"
    [[ $n =~ ^[0-9]+$ ]] && mrf_git_auth "$repo" git -C "$MRF_REPO" fetch -q origin "refs/pull/$n/head" >/dev/null 2>&1
    git -C "$MRF_REPO" cat-file -e "$sha^{commit}" 2>/dev/null || return 1
  fi
  MRF_WTD=$(mktemp -d "${TMPDIR:-/tmp}/mr-red-wt.XXXXXX") || return 1
  MRF_WT="$MRF_WTD/wt"
  trap 'mrf_cleanup' EXIT
  mrf_git_auth "$repo" git -C "$MRF_REPO" worktree add -q --detach "$MRF_WT" "$sha" >/dev/null 2>&1 || { mrf_cleanup; return 1; }
  mrf_git_auth "$repo" _mrf_hydrate "$MRF_WT" "$base" || { mrf_cleanup; return 1; }
  return 0
}

_mrf_suites() { grep -oE '(^|[^A-Za-z0-9._/-])tests/[A-Za-z0-9._/-]+\.sh' <<<"$1" | grep -oE 'tests/.*'; }
mrf_verify_cmds() {
  local wt="${1:-}" class="${2:-}" text p names
  text=$(mrf_log_text)
  # Every name in the log, the ones on a failure line first: a shard log names
  # its passing suites too, and only verify_cmds_max commands run.
  names=$(grep -E '(^|[^A-Za-z0-9_])rc=[1-9]' <<<"$text"
    grep -E '(^|[^A-Za-z0-9_])(FAIL|FAILED|TIMEOUT|not ok)([^A-Za-z0-9_]|$)' <<<"$text")
  {
    case "$class" in
      plan-bind) printf 'pdb .\n' ;;
      sandbox) { _mrf_suites "$names"; _mrf_suites "$text"; } | sed 's/^/nosandbox /' ;;
      catalog-state-paths) printf 'suite tests/pool-state-paths.bh-7431-test.sh\n' ;;
      catalog-escalate) printf 'suite tests/ci-plan-spa-worker.bh-4969-test.sh\n' ;;
      catalog-prompt-markers) printf 'suite tests/rules-fewest-tickets.bh-8739-test.sh\n' ;;
      catalog-knob-row) printf 'suite tests/lanes-registry-test.sh\n' ;;
    esac
    for p in "$names" "$text"; do
      [ "$class" = sandbox ] || _mrf_suites "$p" | sed 's/^/suite /'
      grep -oE '(^|[^A-Za-z0-9._/-])bin/[A-Za-z0-9._/-]+\.sh --check' <<<"$p" | grep -oE 'bin/[^ ]*' | sed 's/^/check /'
      grep -oE '(^|[^A-Za-z0-9._/-])[A-Za-z0-9._/-]+\.test\.m?js' <<<"$p" | grep -oE '[A-Za-z0-9._/-]+$' | sed 's/^/nodetest /'
    done
  } | awk '!s[$0]++' | while read -r k p; do
    [ "$k" = pdb ] && { printf 'pdb .\n'; continue; }
    _mrf_path_ok "$p" && [ -f "$wt/$p" ] && printf '%s %s\n' "$k" "$p"
  done | head -n "$(_mrf_knob verify_cmds_max 5)"   # fallback 5; row staff.mr-red.verify_cmds_max
}

# The `env` arguments that keep the lane's credentials out of a child: the
# agent session gets MRF_NO_GH, a check (code of the PR) gets both. Without
# GIT_CONFIG_COUNT a child's own git has its hooks (a suite can test one).
MRF_NO_GH=(-u GIT_CONFIG_COUNT -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN -u GH_ADMIN_TOKEN)
MRF_NO_SECRET=(-u HARNESS_SECRET -u MERGIFY_TOKEN -u WEB_VAULT_RUN_TOKEN)

# _mrf_prep <wt> <cmds-file> <timeout-s> — make a fresh tree runnable (the
# _mrm_node_prep steps of bin/lib/mr-red-map.sh). It runs before every round,
# because a fix can change a catalog source. rc 1 when a step fails.
_mrf_prep() {
  local wt="$1" cmds="$2" vt="$3" k p d
  local -a run=(env "${MRF_NO_GH[@]}" "${MRF_NO_SECRET[@]}" timeout -k 5 "$vt")
  if [ -f "$wt/bin/compose-test-catalogs.sh" ]; then
    ( cd "$wt" && "${run[@]}" bash bin/compose-test-catalogs.sh ) </dev/null || return 1
  fi
  while read -r k p; do
    [ "$k" = nodetest ] || continue
    d=$(dirname "$p")
    while [ "$d" != . ] && [ ! -f "$wt/$d/package.json" ]; do d=$(dirname "$d"); done
    [ -f "$wt/$d/package-lock.json" ] && [ ! -e "$wt/$d/node_modules" ] || continue
    [ "$(jq -r '(.packages[""].dependencies // .dependencies // {}) | length' "$wt/$d/package-lock.json" 2>/dev/null)" != 0 ] || continue
    ( cd "$wt/$d" && "${run[@]}" npm ci --ignore-scripts --no-audit --no-fund ) </dev/null || return 1
  done < "$cmds"
  return 0
}

mrf_run_checks() {
  local wt="${1:-}" cmds="${2:-}" vt root k p rc res=green
  local -a cmd
  root=$(_mrf_root) || { echo norun; return 0; }
  vt=$(_mrf_knob verify_timeout_s 900)   # fallback 900; row staff.mr-red.verify_timeout_s
  MRF_CHECK_OUT="${MRF_CHECK_OUT:-$(mktemp "${TMPDIR:-/tmp}/mrf-check.XXXXXX")}"
  : > "$MRF_CHECK_OUT.all"
  _mrf_prep "$wt" "$cmds" "$vt" >> "$MRF_CHECK_OUT.all" 2>&1 || res=norun
  while [ "$res" != norun ] && read -r k p; do
    [ -n "$k" ] || continue
    case "$k" in
      pdb) cmd=(bash "$root/bin/lib/plan-diff-bind.sh" --base "origin/${MRF_BASE:-}" .) ;;
      suite) cmd=(env HARNESS_TEST_SANDBOX=1 bash "$p") ;;
      nosandbox) cmd=(env -u HARNESS_TEST_SANDBOX bash "$p") ;;
      check) cmd=(env HARNESS_TEST_SANDBOX=1 bash "$p" --check) ;;
      nodetest) cmd=(node --test "$p") ;;
      *) echo "mr-red: unknown check kind $k" >> "$MRF_CHECK_OUT.all"; res=norun; continue ;;
    esac
    ( cd "$wt" && env "${MRF_NO_GH[@]}" "${MRF_NO_SECRET[@]}" timeout -k 5 "$vt" "${cmd[@]}" ) >> "$MRF_CHECK_OUT.all" 2>&1 </dev/null; rc=$?
    case "$rc" in
      0) ;;
      124|125|126|127|137) echo "mr-red: $k $p could not run (rc $rc)" >> "$MRF_CHECK_OUT.all"; res=norun ;;
      *) res=red ;;
    esac
  done < "$cmds"
  # The reason of a check that could not run is in its last lines.
  local cut=head; [ "$res" != norun ] || cut=tail
  "$cut" -n "$(_mrf_knob check_out_lines 40)" "$MRF_CHECK_OUT.all" > "$MRF_CHECK_OUT"; rm -f "$MRF_CHECK_OUT.all"   # fallback 40; row staff.mr-red.check_out_lines
  echo "$res"
}

# mrf_norun_row <key> <evidence-json> [<red_at>] — the row of a check that could
# not run: failed check-could-not-run, with the end of what it printed.
mrf_norun_row() {
  mrf_patch "$1" failed "$(jq -nc --argjson e "$2" --rawfile o "$MRF_CHECK_OUT" --argjson oc "$(_mrf_knob evidence_output_chars 2000)" \
    '{why: "check-could-not-run", output: ($o | .[-$oc:])} + $e')" "${3:-}"
}

mrf_tree_clean() { git -C "$1" reset -q --hard HEAD >/dev/null 2>&1 && git -C "$1" clean -ffdq >/dev/null 2>&1; }

mrf_dirt() {
  local wt="$1" e p h
  git -C "$wt" status --porcelain -z --no-renames --untracked-files=all 2>/dev/null | while IFS= read -r -d '' e; do
    p=${e:3}
    case "$e" in
      '??'*) h=new ;;
      *) h=$(git -C "$wt" hash-object -- "$p" 2>/dev/null) || h=gone ;;
    esac
    printf '%s\t%s\n' "$h" "$p"
  done
}

# update-index, not `git add`: it takes a path that `git rm` already removed.
mrf_stage() {
  tr '\n' '\0' | git -C "$1" update-index --add --remove --replace -z --stdin >/dev/null 2>&1 \
    && git -C "$1" checkout -q -- . >/dev/null 2>&1 && git -C "$1" clean -ffdq >/dev/null 2>&1
}

mrf_commit() {
  local wt="${1:-}" msg="${2:-}" key="${3:-}" sha pid
  gi_git -C "$wt" commit -q -m "$msg" -m "Mr-Red-Action: $key" >/dev/null 2>&1 || return 1
  sha=$(git -C "$wt" rev-parse HEAD) || return 1
  pid=$(git -C "$wt" diff --no-ext-diff --no-textconv HEAD^1 HEAD | git patch-id --stable | cut -d' ' -f1)
  printf '%s %s\n' "$sha" "${pid:-none}"
}

# _mrf_ref_protected <ref> — rc 0 for a branch Mr Red never pushes to: main,
# master, the PR's base, and the long-lived branches of the row
# staff.mr-red.protected_heads (the head of a develop -> main PR is one).
_mrf_ref_protected() {
  local more
  case "${1:-}" in ""|main|master|HEAD|refs/*) return 0 ;; esac
  [ -n "${MRF_BASE:-}" ] && [ "$1" = "$MRF_BASE" ] && return 0
  # fallback develop,staging,production,release; row staff.mr-red.protected_heads
  more=$(mrr_setting protected_heads develop,staging,production,release 2>/dev/null) || more=develop,staging,production,release
  case ",${more//[[:space:]]/}," in *",$1,"*) return 0 ;; esac
  return 1
}

# _mrf_hold_lib — bin/lib/hold-push.sh (hold_push, hold_push_verdict). rc 1 = not there.
_mrf_hold_lib() {
  # shellcheck source=bin/lib/hold-push.sh
  command -v hold_push >/dev/null 2>&1 || . "$(dirname "${BASH_SOURCE[0]}")/hold-push.sh" 2>/dev/null
}

mrf_push() {
  local wt="${1:-}" ref="${2:-}" lease="${3:-}" err
  err="${MRF_PUSH_ERR:-${MRF_WTD:-${TMPDIR:-/tmp}}/push.err}"; MRF_PUSH_ERR=$err; : > "$err" 2>/dev/null
  _mrf_path_ok "$ref" || { echo "mr-red: bad ref" > "$err"; return 4; }
  _mrf_ref_protected "$ref" && { echo "mr-red: refused: protected ref $ref" > "$err"; return 4; }
  _mrf_hold_lib || { echo "mr-red: bin/lib/hold-push.sh not found" > "$err"; return 4; }
  if [ -z "$lease" ]; then
    case "$ref" in mr-red/*) lease=new ;; *) echo "mr-red: no lease for $ref" > "$err"; return 4 ;; esac
  fi
  mrf_git_auth "${MRF_SLUG:-}" hold_push "${MRF_PROJECT:--}" - "$wt" origin HEAD "$ref" "$lease" >/dev/null 2>"$err" || return 4
  return 0
}

mrf_row_open() {
  local pay="$1" key out st
  key=$(jq -r .action_key <<<"$pay")
  out=$(mrr_actions_get "$(jq -r '"fingerprint=\(.fingerprint)&target=\(.target | @uri)&limit=100"' <<<"$pay")") \
    && st=$(jq -r --arg k "$key" 'if (.actions | type) != "array" then error("no actions") else . end | [.actions[] | select(.action_key == $k) | .state][0] // "gone"' <<<"$out" 2>/dev/null) \
    || { mrf_patch "$key" failed '{"why":"unread"}' "${2:-}" "${3:-}"; return 1; }
  case "$st" in started|dispatched) return 0 ;; esac
  if declare -F log >/dev/null; then log "action=${key:0:12} row closed before the push (state $st); no push"; fi
  return 1
}

mrf_push_refused() {
  [ -n "${MRF_PUSH_ERR:-}" ] && [ -r "$MRF_PUSH_ERR" ] || return 1
  grep -qiE 'remote rejected|\[rejected\]|non-fast-forward|fetch first|stale info|hook declined|protected branch|permission|denied|HTTP 403|mr-red: refused' "$MRF_PUSH_ERR"
}

mrf_pr_body_line() {
  local repo="${1:-}" n="${2:-}" line="${3:-}" marker="${4:-}" t
  t=$(mktemp "${TMPDIR:-/tmp}/mrf-body.XXXXXX") || return 1
  GH_REASON=write-readback gh_rest GET "repos/$repo/pulls/$n" > "$t" || { rm -f "$t"; return 1; }
  if jq -e --arg m "$marker" '(.body // "") | contains($m)' "$t" >/dev/null 2>&1; then rm -f "$t"; return 0; fi
  jq -c --arg l "$line $marker" '{body: (((.body // "") | sub("\\s+$"; "")) + "\n\n" + $l)}' "$t" > "$t.json" || { rm -f "$t" "$t.json"; return 1; }
  gh_rest PATCH "repos/$repo/pulls/$n" --input "$t.json" >/dev/null; local rc=$?
  rm -f "$t" "$t.json"
  return "$rc"
}

# mrf_mig_gated <item> — rc 0 when a check is in staff.mr-red.migration_gate_checks.
mrf_mig_gated() {
  local gate
  gate=$(mrr_setting migration_gate_checks migration-gate 2>/dev/null) || gate=migration-gate   # fallback; row staff.mr-red.migration_gate_checks
  jq -e --arg g "$gate" '($g | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))) as $G
    | any(.checks[]?; . as $c | $G | index($c) != null)' <<<"$1" >/dev/null 2>&1
}

# mrf_fixable <item> — the gate both pushing levers share. Sets MRR_LOGS_UNREAD.
mrf_fixable() {
  local it="$1"
  MRR_LOGS_UNREAD=0
  jq -e '.class == "pr-red" and (.resolver_claim // false) == false' <<<"$it" >/dev/null 2>&1 || return 1
  jq -e 'any(.source.labels[]?; . == "queued" or . == "checking") | not' <<<"$it" >/dev/null 2>&1 || return 1
  mrf_mig_gated "$it" && return 1
  command -v mrf_item_logs >/dev/null 2>&1 || return 1
  mrf_item_logs "$it"
  [ "${MRF_LOGS_OK:-0}" = 1 ] || { MRR_LOGS_UNREAD=1; return 1; }
  return 0
}

mrf_gate_open() {
  local pay="$1" key why rc
  key=$(jq -r .action_key <<<"$pay")
  why=$(mrf_still_needed "$pay"); rc=$?
  [ "$rc" != 0 ] || return 0
  if [ "$rc" = 2 ]; then mrf_patch "$key" done "$(jq -nc --arg s "${why#recovered }" '{recovered: true, pushed_sha: $s}')" "${2:-}"; return 1; fi
  # A row that is no longer open (done, failed, declined) is never re-stamped.
  [ "$why" = row-state ] || mrf_patch "$key" declined "$(jq -nc --arg w "$why" '{why: $w}')" "${2:-}"
  return 1
}

mrf_hold_verdict() {
  _mrf_hold_lib || { echo "bin/lib/hold-push.sh not found"; return 2; }
  hold_push_verdict "$(jq -r '.project // ""' <<<"$1")" - "$(jq -r '.head_ref // ""' <<<"$1")" 2>/dev/null
  case $? in 0) return 0 ;; 1) return 1 ;; *) return 2 ;; esac
}

mrf_gate_hold() {
  local pay="$1" hold rc why=unread
  hold=$(mrf_hold_verdict "$pay"); rc=$?
  [ "$rc" != 0 ] || return 0
  [ "$rc" = 1 ] && why=held
  mrf_patch "$(jq -r .action_key <<<"$pay")" declined "$(jq -nc --arg w "$why" --arg h "$hold" '{why: $w, hold: $h}')" "${2:-}"
  return 1
}

# mrf_work_start <payload> — still needed and a worktree. rc 0 go on; rc 1
# the row is recorded (declined, done recovered, or failed) and work stops.
mrf_work_start() {
  local pay="$1" key rc
  key=$(jq -r .action_key <<<"$pay")
  mrf_gate_open "$pay" || return 1
  if [ "$(jq -r '.target_kind // "pr"' <<<"$pay")" = main ]; then MRF_BASE=main; else MRF_BASE=$(jq -r '.base // ""' <<<"$pay"); fi
  if ! _mrf_path_ok "$MRF_BASE"; then
    mrf_patch "$key" declined "$(jq -nc --arg b "$MRF_BASE" '{why: "base-unknown", base: $b}')"; return 1
  fi
  if [ "$(jq -r '.target_kind // "pr"' <<<"$pay")" = pr ]; then
    local hrepo repo href
    hrepo=$(jq -r '.head_repo // ""' <<<"$pay"); repo=$(jq -r '.repo // ""' <<<"$pay"); href=$(jq -r '.head_ref // ""' <<<"$pay")
    # A fork head (or an unknown one) is never pushed: its branch is not on origin.
    if [ -z "$hrepo" ] || [ "${hrepo,,}" != "${repo,,}" ]; then
      mrf_patch "$key" declined "$(jq -nc --arg h "$hrepo" '{why: "fork-head", head_repo: $h}')"; return 1
    fi
    if _mrf_ref_protected "$href"; then
      mrf_patch "$key" declined "$(jq -nc --arg r "$href" '{why: "head-ref-protected", head_ref: $r}')"; return 1
    fi
  fi
  # The hold before any work: a push to a held ticket's branch is refused anyway.
  mrf_gate_hold "$pay" || return 1
  mrf_patch "$key" "" "$(jq -nc --arg t "$(mrf_now)" '{work_started_at: $t}')" || true
  MRF_PR_NUMBER=$(jq -r '.target | ltrimstr("#")' <<<"$pay")
  mrf_worktree "$(jq -r .project <<<"$pay")" "$(jq -r .repo <<<"$pay")" "$(jq -r '.head_ref // ""' <<<"$pay")" "$(jq -r .head <<<"$pay")" "$MRF_BASE"; rc=$?
  if [ "$rc" = 3 ]; then mrf_patch "$key" failed "$(jq -nc --arg w "${LW_WARM_WHY:-}" '{why: "no-clone", clone_why: $w}')"; return 1; fi
  if [ "$rc" != 0 ]; then mrf_patch "$key" failed '{"why":"no-worktree"}'; return 1; fi
  return 0
}

# THE QUEUE IN THE ROW. lane_runs keeps one live mr-red run per project
# (lane_runs_live), so a second dispatch while one runs answers rc 3 (already
# live) and no run holds its payload. The payload then rides in its own row:
#   mrf_dispatch <lever> <payload>  mrr_dispatch; on rc 3 the row gets
#                                 evidence {queued: true, payload}. rc as
#                                 mrr_dispatch (0, 3, 1).
#   mrf_drain <payload>           after a work run: up to staff.mr-red.drain_max
#                                 (fallback 5) queued rows of the same repo,
#                                 oldest first, each un-queued, then worked in
#                                 its own subshell. A drained run drains nothing.
#   mrf_reoffer <item>            on the hub, once per item per tick: the
#                                 item's own queued row is enqueued again; on
#                                 rc 0 it is un-queued.
#
# THE PAYLOAD. A PR can have hundreds of failed runs. mrf_dispatch keeps of
# failed_runs only the runs that have a log to read, as {id, conclusion}, and at
# most staff.mr-red.payload_runs_max (fallback 60) of them and of the checks (the
# row's evidence has every check; checks_total says how many). POST
# /api/lane-runs still answers 400 to one argument over its byte limit. The
# payload then rides in the row (evidence.payload) and the argument is
# {lever, action_key, project, repo, target, fingerprint, payload_in_row: true},
# which mrf_payload reads back on the pool by fingerprint and the row's target. The
# row of a target_kind main payload has target main; its payload can name an issue.
_mrf_send() { # _mrf_send <lever> <payload> [stored] — rc as mrr_dispatch; stored = the row has it already
  local rc
  JOBS_HTTP=""; mrr_dispatch "$1" "$2"; rc=$?
  [ "$rc" = 1 ] && [ "${JOBS_HTTP:-}" = 400 ] || return "$rc"
  [ "${3:-}" = stored ] || mrf_patch "$(jq -r .action_key <<<"$2")" "" "$(jq -c '{payload: .}' <<<"$2")" || return 1
  mrr_dispatch "$1" "$(jq -c '{lever, action_key, project, repo, target: (if .target_kind == "main" then "main" else .target end), fingerprint, payload_in_row: true}' <<<"$2")"
}

mrf_payload() {
  local arg="${1:-}" key out r
  jq -e '.payload_in_row == true' <<<"$arg" >/dev/null 2>&1 || { printf '%s\n' "$arg"; return 0; }
  key=$(jq -r .action_key <<<"$arg")
  if out=$(mrr_actions_get "$(jq -r '"fingerprint=\(.fingerprint)&target=\(.target | @uri)&limit=100"' <<<"$arg")") \
     && r=$(jq -ce --arg k "$key" '[.actions[] | select(.action_key == $k)][0]' <<<"$out" 2>/dev/null); then
    # A closed row has no work, as in mrf_still_needed (row-state).
    jq -e '.state | IN("started", "dispatched")' <<<"$r" >/dev/null || return 1
    jq -ce '.evidence.payload | select(type == "object")' <<<"$r" && return 0
  fi
  mrf_patch "$key" failed '{"why":"unread"}'
  return 1
}

mrf_dispatch() {
  local lever="${1:-}" pay="${2:-}" rc
  pay=$(jq -c --argjson n "$(_mrf_knob payload_runs_max 60)" '   # fallback 60; row staff.mr-red.payload_runs_max
    .failed_runs = ([.failed_runs[]? | '"$MRF_LOG_RUNS_JQ"' | {id, conclusion}] | .[:$n])
    | if (.checks | length) > $n then .checks_total = (.checks | length) | .checks |= .[:$n] else . end' <<<"$pay") || return 1
  _mrf_send "$lever" "$pay"; rc=$?
  if [ "$rc" = 3 ]; then
    mrf_patch "$(jq -r .action_key <<<"$pay")" "" "$(jq -c '{queued: true, payload: .}' <<<"$pay")" || return 1
  fi
  return "$rc"
}

mrf_drain() {
  [ "${MRF_DRAINING:-0}" = 1 ] && return 0
  local repo max t key lever pay n=0
  repo=$(jq -r '.repo // ""' <<<"${1:-}" 2>/dev/null); [ -n "$repo" ] || return 0
  max=$(_mrf_knob drain_max 5)   # fallback 5; row staff.mr-red.drain_max
  t=$(mktemp "${TMPDIR:-/tmp}/mrf-drain.XXXXXX") || return 0
  if ! mrr_actions_get "repo=$(jq -rn --arg r "$repo" '$r|@uri')&state=dispatched&limit=100" > "$t"; then rm -f "$t"; return 0; fi
  while IFS=$'\t' read -r key lever; do
    [ "$n" -ge "$max" ] && break
    declare -F "mrr_${lever}_work" >/dev/null || continue
    pay=$(jq -c --arg k "$key" '[.actions[] | select(.action_key == $k)][0].evidence.payload' "$t")
    mrf_patch "$key" "" '{"queued":false,"drained":true}' || continue
    ( MRF_DRAINING=1; "mrr_${lever}_work" "$pay" ) </dev/null   # never the row list: a child that reads stdin would end the drain
    n=$((n + 1))
  done < <(jq -r '[.actions[]? | select(.evidence.queued == true and (.evidence.payload | type) == "object")] | reverse | .[]
                  | "\(.action_key)\t\(.evidence.payload.lever)"' "$t" 2>/dev/null)
  rm -f "$t"
  return 0
}

mrf_reoffer() {
  local it="${1:-}" fp t key lever pay
  fp=$(jq -r '.fingerprint // ""' <<<"$it" 2>/dev/null)
  [ -n "$fp" ] && [ "${MRF_REOFFER_FP:-}" != "$fp" ] || return 0
  MRF_REOFFER_FP=$fp
  t=$(mktemp "${TMPDIR:-/tmp}/mrf-reoffer.XXXXXX") || return 0
  if mrr_actions_get "fingerprint=$fp&target=$(jq -r '.target | @uri' <<<"$it")&state=dispatched&limit=100" > "$t" 9>&-; then
    while IFS=$'\t' read -r key lever; do
      pay=$(jq -c --arg k "$key" '[.actions[] | select(.action_key == $k)][0].evidence.payload' "$t")
      _mrf_send "$lever" "$pay" stored 9>&- && mrf_patch "$key" "" "$(jq -nc --arg t "$(mrf_now)" '{queued: false, reoffered_at: $t}')"
    done < <(jq -r '.actions[]? | select(.evidence.queued == true and (.evidence.payload | type) == "object") | "\(.action_key)\t\(.evidence.payload.lever)"' "$t" 2>/dev/null)
  fi
  rm -f "$t"
  return 0
}
