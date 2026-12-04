# >>> pool terminal / spawn cap / hold gate (BH-1075)
# THE THREE READS BELOW STILL HAVE THEIR OWN READER, AND ON PURPOSE (BH-781
# review round 2). BH-781 converted the PR_CREATED reap gate above to
# bin/lib/gh-rest.sh and deleted this file's `pool_rest_read`/`pr_state_rest`
# pair with it — correct, because that gate was the pair's only caller when
# BH-781 was planned. BH-1075 (#1097) then landed three NEW callers on main
# while BH-781 was in review: branch_head_rest, the open-PR probe, and the
# spawn-gate repo probe in pool_gates_applicable. Deleting the definition out
# from under them costs `pool_rest_read: command not found` on every */2 tick,
# which switches all four spawn gates (HOLD, open PR, push-rejected terminal,
# per-key cap) OFF and records head_sha as `unknown` — the runaway-launch class
# (#768/#781) reintroduced by the fix for it. So the reader stays until those
# three reads are ported to the gh-rest contract; #770 tracks that slice, and
# porting them is a change to BH-1075's gates, not to BH-781's.
#
# WHY IT IS NOT SIMPLY gh_rest GET. These three pass an EXPLICIT token
# (`$POOL_SLUG_TOK`, armed and reset per tick by pool_slug_token_arm) while the
# library reads the AMBIENT gh auth. Converting them means moving BH-1075's
# arming to the library's shape, which is its own build with its own suite.
# `gh api` is REST, so this reader is not what `# gh-rest: no-graphql` forbids.
#
# AND IT IS CALLED pool_rest_read (BH-1485). Under its old name it was the only
# thing in the `gh_rest*` namespace that is not a bin/lib/gh-rest.sh helper, and
# its three `_out=$(pool_rest_read …)` captures are CORRECT precisely because it
# answers in band — the HTTP code is line 1 of its stdout, so a subshell costs
# it nothing, which is the opposite of the library's contract. Under the old
# name the three reads read as violations of a rule they are exempt from, to
# `tests/gh-rest-no-subshell-lint.sh` and to a human alike. The port to the
# library is still #770's, unchanged and still not done here.
pool_rest_read() { # pool_rest_read <api-path> [token] -> line 1 = HTTP code (empty if none, TIMEOUT if the read was cut), rest = body
  local _path="$1" _tok="${2:-}" _raw=""
  # -i puts the status line on STDOUT even on a 4xx, which is the whole point:
  # a 404 and a 403 are both "gh exited 1" without it.
  # BH-7421: a read cut at POOL_GH_READ_TIMEOUT_S (rc 124, or 137) prints the
  # word TIMEOUT as line 1, never a hung tick, so a caller can tell "the read
  # was cut" from "no status line" (an empty line 1).
  local _to=() _lim="${POOL_GH_READ_TIMEOUT_S:-20}" _rc=0
  case "$_lim" in ''|*[!0-9]*) _lim=20 ;; esac
  if [ "$_lim" -gt 0 ] && command -v timeout >/dev/null 2>&1; then _to=(timeout ${POOL_GH_READ_KILL_ARGS[@]+"${POOL_GH_READ_KILL_ARGS[@]}"} "$_lim"); fi
  if [ -n "$_tok" ]; then _raw=$(GH_TOKEN="$_tok" "${_to[@]}" gh api -i "$_path" 2>/dev/null); _rc=$?
  else _raw=$("${_to[@]}" gh api -i "$_path" 2>/dev/null); _rc=$?; fi
  if [ "$_rc" = 124 ] || [ "$_rc" = 137 ]; then printf 'TIMEOUT\n'; return 0; fi
  awk 'NR==1 && $0 ~ /^HTTP\// {print $2; next}
       NR==1 {print ""}
       f {print}
       /^\r?$/ {f=1}' <<<"$_raw"
}
# Branch name the pool uses for a ticket key: ticket/<key-lower>.
pool_key_branch() { printf 'ticket/%s' "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"; }

pool_terminal_path() { printf '%s/%s.terminal' "$PDIR" "$1"; }

pool_terminal_write() { # pool_terminal_write <key> <branch> <head_sha> <reason> [ticket_id]
  local key="${1:-}" br="${2:-}" sha="${3:-unknown}" reason="${4:-}" tid="${5:-}" ts
  ts=$(STAMP)
  mkdir -p "$PDIR"
  jq -nc --arg br "$br" --arg sha "$sha" --arg reason "$reason" --arg ts "$ts" --arg tid "$tid" \
    '{branch:$br,head_sha:$sha,reason:$reason,created_at:$ts} + (if $tid == "" or $tid == "null" then {} else {ticket_id:$tid} end)' > "$(pool_terminal_path "$key")"
  # BH-5001: and the row, so a respawn decided on ANY hub reads the verdict.
  command -v psr_terminal_put >/dev/null 2>&1 && { psr_terminal_put "$P" "$key" "$br" "$sha" "$reason" "$ts" || true; }
  return 0
}

# WHICH CREDENTIAL THE GATE READS WITH (review round 2, BLOCK-1; BH-765).
# Every read below — the applicability probe, the PR list, the branch head, the
# re-arm comments, and the one comment this file POSTS — used to run on whatever
# GH_TOKEN the tick happened to carry, i.e. the box default PAT. The reap gate
# 1000 lines down does not: it asks bin/lib/gh-repo-token.sh which of app ->
# default -> admin can SEE this repo and passes that token into its read, and
# that lib's header records why — "the hub default PAT 404s on
# example-org/project-5 ... six Fable-approved PRs sat unmerged for days". Read on
# the default PAT, a 404 from an invisible repo is indistinguishable from a real
# answer: pr_exists_for_key_rest returns 2, every row of that project is skipped
# as "PR check unreadable — will retry" on every tick with nothing paging, and
# the project's pool silently stops spawning. That is the fleet-wide freeze this
# ticket's own fix rounds fought, arriving through the IDENTITY rather than the
# client. So the ladder answers once and its token rides into every read.
#
# ARMED IN THE CALLER'S SHELL, NEVER IN A SUBSTITUTION: gh-repo-token.sh caches
# its verdict in the shell that asks, and `$(gh_repo_use_token ...)` would throw
# that cache away with the subshell and re-probe the repo per read (the reap
# gate says the same thing about its use_token/token_for ordering). The TOKEN is
# what the reads carry, so nothing this file does depends on which identity is
# installed in the environment at the time — including whatever hold_check armed
# and reset a moment earlier. Re-armed after POOL_SLUG_TOK_TTL because an `app`
# verdict is perishable (that lib ages its own app rung out at 1800s) and this
# script's reap loop can outlive one.
POOL_SLUG_TOK=""; POOL_SLUG_TOK_WHICH=""; _POOL_SLUG_TOK_AT=0
pool_slug_token_arm() {
  local _now
  [ -n "$POOL_SLUG" ] || return 0
  command -v gh_repo_use_token >/dev/null 2>&1 || return 0   # stripped box: ambient auth, as before
  _now=$(date +%s)
  [ -n "$POOL_SLUG_TOK_WHICH" ] \
    && [ "$(( _now - _POOL_SLUG_TOK_AT ))" -lt "${POOL_SLUG_TOK_TTL:-900}" ] && return 0
  if gh_repo_use_token "$POOL_SLUG"; then POOL_SLUG_TOK="${GH_TOKEN:-}"; else POOL_SLUG_TOK=""; fi
  POOL_SLUG_TOK_WHICH=$(gh_repo_token_for "$POOL_SLUG")
  gh_repo_token_reset
  _POOL_SLUG_TOK_AT=$_now
  return 0
}

# branch_head_rest <branch> -> the remote head sha, or empty on a failed/unreadable read.
branch_head_rest() {
  local br="${1:-}" _path _out _code _body _sha=""
  [ -n "$br" ] && [ -n "$POOL_SLUG" ] || return 1
  _sha="${_POOL_HEAD_CACHE[$br]:-}"
  [ -n "$_sha" ] && { printf '%s\n' "$_sha"; return 0; }
  _path="repos/$POOL_SLUG/git/ref/heads/$br"
  _out=$(pool_rest_read "$_path" "${POOL_SLUG_TOK:-}")
  _code=$(head -n 1 <<<"$_out"); _body=$(tail -n +2 <<<"$_out")
  if [ "$_code" = 200 ]; then
    _sha=$(jq -r '.object.sha // empty' 2>/dev/null <<<"$_body")
  fi
  [ -n "$_sha" ] && _POOL_HEAD_CACHE[$br]="$_sha"
  printf '%s\n' "$_sha"
  [ -n "$_sha" ]
}

# pr_exists_for_key_rest <key> -> rc 0 if an open PR exists, 1 if none, 2 if unreadable.
pr_exists_for_key_rest() {
  local key="${1:-}" br _path _out _code _body _n=""
  [ -n "$key" ] && [ -n "$POOL_SLUG" ] || return 2
  _n="${_POOL_PR_CACHE[$key]:-}"
  if [ -n "$_n" ]; then
    case "$_n" in
      y) return 0 ;;
      n) return 1 ;;
      *) return 2 ;;
    esac
  fi
  # BH-7421: one unreadable PR read stops PR reads for this project for the rest
  # of the tick. Each later read would wait out its own timeout.
  [ "${_POOL_PR_UNREADABLE:-0}" = 1 ] && return 2
  br=$(pool_key_branch "$key")
  local owner="${POOL_SLUG%%/*}"
  _path="repos/$POOL_SLUG/pulls?state=open&head=${owner}:$br&per_page=1"
  _out=$(pool_rest_read "$_path" "${POOL_SLUG_TOK:-}")
  _code=$(head -n 1 <<<"$_out"); _body=$(tail -n +2 <<<"$_out")
  if [ "$_code" = 200 ]; then
    _n=$(jq -r 'length // 0' 2>/dev/null <<<"$_body")
    case "$_n" in ''|*[!0-9]*) _POOL_PR_CACHE[$key]=u; pool_pr_unreadable_note "$key" "200-bad-body"; return 2 ;; esac
    if [ "$_n" -gt 0 ]; then
      # The number and url ride along from the body already fetched: naming the
      # PR in the board comment costs no second read.
      _POOL_PR_NUM[$key]=$(jq -r '.[0].number // empty' 2>/dev/null <<<"$_body")
      _POOL_PR_URL[$key]=$(jq -r '.[0].html_url // empty' 2>/dev/null <<<"$_body")
      [ "$(jq -r --arg m "<!-- stack-foreign-stop: $key " \
        '.[0] | if .draft == true and ((.body // "") | contains($m)) then 1 else 0 end' 2>/dev/null <<<"$_body")" = 1 ] \
        && _POOL_PR_STOP[$key]=1
      _POOL_PR_CACHE[$key]=y; return 0
    else _POOL_PR_CACHE[$key]=n; return 1; fi
  fi
  _POOL_PR_CACHE[$key]=u
  pool_pr_unreadable_note "$key" "${_code:-none}"
  return 2
}

# pool_pr_unreadable_note <key> <http-code|none> (BH-7421)
# The first PR read that did not answer 200 in a tick: stop PR reads for the
# project this tick and raise ONE alert per project per hour. The hour is the
# mtime of flags/alerted-pool-pr-unreadable-<P> (ALERTS first, then the flag).
pool_pr_unreadable_note() {
  local key="${1:-}" code="${2:-none}" flag
  # "none" covers a timeout, no credential and a network failure alike; a 200
  # with a broken body (a read cut after the status line) is also no answer.
  case "$code" in TIMEOUT|200-bad-body) code=none ;; esac
  _POOL_PR_UNREADABLE=1; _POOL_PR_UNREADABLE_CODE="$code"
  say "PR read for $key answered '$code' (limit ${POOL_GH_READ_TIMEOUT_S:-20}s): no more PR reads for $P this tick"
  # One alert per project per UTC hour: the hour is in the flag name, and
  # bin/alerts-groom.sh prunes old alerted-* flags (bin/lib/flags.sh).
  command -v flag_set >/dev/null 2>&1 || . "$HARNESS/bin/lib/flags.sh" 2>/dev/null || return 0
  flag="alerted-pool-pr-unreadable-$P-$(date -u +%Y%m%d%H)"
  flag_has --cached "$flag" 2>/dev/null && return 0
  flag_set "$flag" on "fly-pool: PR-unreadable alert sent" >/dev/null 2>&1
  HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" --id "pool-pr-unreadable-$P" "[pool/$P] PR reads are not answering (key $key, answer '$code', limit ${POOL_GH_READ_TIMEOUT_S:-20}s). PR reads for $P stop for the rest of this tick. A new build still spawns; a row with a prior branch or PR waits. Check the hub load and the GitHub token chain." >/dev/null 2>&1 || true
  return 0
}

# pool_row_is_new_build <job-file> <key> (BH-7421): rc 0 when local evidence says
# no build ever ran for the key: attempt 0 (the queue requeues at attempt+1),
# no deferral or death, no spawn file, no spawn row in the pool-state rows (an
# unreadable row count is NOT new), no terminal file. A build branch exists only
# after a build ran.
pool_row_is_new_build() {
  local jf="${1:-}" key="${2:-}" a d x f n
  a=$(jq -r '.attempt // 0' "$jf" 2>/dev/null); d=$(jq -r '.deferrals // 0' "$jf" 2>/dev/null); x=$(jq -r '.deaths // 0' "$jf" 2>/dev/null)
  [ "${a:-0}" = 0 ] && [ "${d:-0}" = 0 ] && [ "${x:-0}" = 0 ] || return 1
  f="$(pool_terminal_path "$key")"
  { [ ! -s "${f%.terminal}.spawns" ] && [ ! -e "$f" ]; } || return 1
  # With pool_state_rows on, the rows must answer 0 (rc 2 = unknown = not new).
  # The snapshot covers the spawn-cap window; the .spawns file covers older keys.
  if command -v psr_on >/dev/null 2>&1 && psr_on; then
    n=$(psr_spawn_count "$key" 0 2>/dev/null) || return 1
    [ "${n:-x}" = 0 ] || return 1
  fi
  return 0
}

# pool_tick_budget_spent (BH-7421): rc 0 when this tick has run longer than
# POOL_TICK_BUDGET_S (default 600, 0 = no budget).
pool_tick_budget_spent() {
  local b="${POOL_TICK_BUDGET_S:-600}"
  case "$b" in ''|*[!0-9]*) b=600 ;; esac
  [ "$b" -gt 0 ] && [ $(( $(date +%s) - ${POOL_TICK_T0:-$(date +%s)} )) -ge "$b" ]
}

# pool_open_list_load -> rc 0 when _POOL_OPEN_LIST holds this repo's whole
# open-PR list, rc 1 when it could not be read. Read once per tick (paged, ten
# pages at most), unless pool_pr_bulk_read already handed it over. Rows are
# {ref, title, number, url, owner}, forks included. Ten full pages with no short one
# is a capped read, not a complete list: rc 1.
pool_open_list_load() {
  local _p _out _code _body _n
  [ -n "$POOL_SLUG" ] || return 1
  if [ -z "$_POOL_OPEN_LIST_ST" ]; then
    _POOL_OPEN_LIST="[]"; _POOL_OPEN_LIST_ST=u
    for _p in 1 2 3 4 5 6 7 8 9 10; do
      _out=$(pool_rest_read "repos/$POOL_SLUG/pulls?state=open&per_page=100&page=$_p" "${POOL_SLUG_TOK:-}")
      _code=$(head -n 1 <<<"$_out"); _body=$(tail -n +2 <<<"$_out")
      [ "$_code" = 200 ] || break
      _n=$(jq -r 'if type == "array" then length else empty end' 2>/dev/null <<<"$_body")
      case "$_n" in ''|*[!0-9]*) break ;; esac
      _POOL_OPEN_LIST=$(jq -c --argjson acc "$_POOL_OPEN_LIST" \
        '$acc + [.[] | {ref: (.head.ref // ""), title: (.title // ""), number: (.number // null), url: (.html_url // ""), owner: (.head.repo.owner.login // "")}]' 2>/dev/null <<<"$_body") || break
      [ "$_n" -lt 100 ] && { _POOL_OPEN_LIST_ST=ok; break; }
    done
  fi
  [ "$_POOL_OPEN_LIST_ST" = ok ]
}

# pool_pr_other_for_key <key> <job-file> -> rc 0 when an open PR on a branch of
# <key> exists that the exact head= read did not see (BH-10730), rc 1 when none
# or the check does not apply, rc 2 when the open-PR list is unreadable, rc 3
# when this tick's bulk listing was off or failed (_POOL_OPEN_LIST_NOREAD; its
# one `PR bulk read: off` line already says why, so no list is read). On rc 0
# _POOL_PR_NUM[<key>], _POOL_PR_URL[<key>] and _POOL_PR_REF name the first hit.
# project-3 TK-934: the Mac's PR #2402 on `ticket/TK-934-r4` was open, the exact
# read of `ticket/TK-934` answered none, and the pool spent a machine on it.
# A ref belongs to <key> under the merge conductor's grammar (to_pr_identity in
# bin/lib/ticket-ownership.sh): `ticket/<key>`, `-r<n>`, `-mac`, `-local` and any
# other `-<letter...>` suffix; a split child (`-<digit>`, `.<digit>`) and
# `ticket/<key><digit>` are other tickets. Head ref only: a title that names
# the key is no hit. Only this repo's own branches, as in the exact read's
# head=<owner>:<branch>: a fork PR is no hit. Two PRs are never a hit:
#   - the PR a rebuild row supersedes (`supersedes_pr` in the job file, written
#     by br_enqueue_fresh): the CI and stale re-plans enqueue beside their
#     parked PR on purpose. A rebuild row with no `supersedes_pr` (queued before
#     this check) keeps the exact read only: rc 1.
#   - the stack-foreign stop draft the exact read set aside (BH-9598,
#     _POOL_PR_STOP), when that array exists.
pool_pr_other_for_key() {
  local key="${1:-}" jf="${2:-}" K rb sp stop="" hit
  _POOL_PR_REF=""
  [[ "$key" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] || return 1
  rb=$(jq -r '.rebuild // false' "$jf" 2>/dev/null)
  sp=$(jq -r '.supersedes_pr // "" | tostring' "$jf" 2>/dev/null)
  case "$sp" in *[!0-9]*) sp="" ;; esac
  [ "$rb" = true ] && [ -z "$sp" ] && return 1
  if declare -p _POOL_PR_STOP >/dev/null 2>&1 && [ "${_POOL_PR_STOP[$key]:-}" = 1 ]; then
    stop="${_POOL_PR_NUM[$key]:-}"
  fi
  if [ "$_POOL_OPEN_LIST_ST" != ok ] && [ -n "${_POOL_OPEN_LIST_NOREAD:-}" ]; then return 3; fi
  pool_open_list_load || return 2
  K=$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')
  hit=$(jq -c --arg K "$K" --arg sp "$sp" --arg st "$stop" --arg o "${POOL_SLUG%%/*}" '
    def tid: (.ref // "" | ascii_upcase) as $r
      | if ($r | startswith("TICKET/")) then
          ([$r[7:] | capture("^(?<k>[A-Z][A-Z0-9]*-[0-9]+)(?<c>(?:[.-][0-9]+)*)(?:-|$)")] | first) as $m
          | if $m == null then "" else $m.k + ($m.c | gsub("\\."; "-")) end
        else "" end;
    first(.[] | select((.owner // "" | ascii_downcase) == ($o | ascii_downcase)) | select(tid == $K)
              | select(((.number // "") | tostring) as $n | $n != "" and $n != $sp and $n != $st)) // empty' \
    2>/dev/null <<<"$_POOL_OPEN_LIST") || return 2
  [ -n "$hit" ] || return 1
  _POOL_PR_NUM[$key]=$(jq -r '.number' <<<"$hit")
  _POOL_PR_URL[$key]=$(jq -r '.url // ""' <<<"$hit")
  _POOL_PR_REF=$(jq -r '.ref' <<<"$hit")
  return 0
}

# pr_open_for_key_any_rest <key> -> rc 0 if an open PR belongs to <key>, 1 if
# none, 2 if unreadable (BH-6671). pr_exists_for_key_rest reads head= exactly,
# so a re-run PR on `ticket/bh-6518-r2` (#6647) was "no open PR" and the pool
# released BH-6501 while its parent was open. This reads the open-PR list (paged,
# once per tick) and matches a head ref `ticket/<key>` or `ticket/<key>-r<N>`
# (the grammar of bin/lib/ticket-branch.sh; `-<N>` split children and `-local`
# are other branches) or a title that starts `<KEY>:`. Only the parent-done
# check asks it. The self open-PR gate asks pool_pr_other_for_key (BH-10730).
pr_open_for_key_any_rest() {
  local key="${1:-}" k K _hit
  [ -n "$key" ] && [ -n "$POOL_SLUG" ] || return 2
  [[ "$key" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] || return 2
  case "${_POOL_PR_ANY_CACHE[$key]:-}" in y) return 0 ;; n) return 1 ;; u) return 2 ;; esac
  pool_open_list_load || { _POOL_PR_ANY_CACHE[$key]=u; return 2; }
  k=$(printf '%s' "$key" | tr '[:upper:]' '[:lower:]')
  K=$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')
  _hit=$(jq -r --arg k "$k" --arg K "$K" \
    'any(.[]; (.ref | ascii_downcase | test("^ticket/" + $k + "(-r[0-9]+)?$"))
              or (.title | ascii_upcase | startswith($K + ":")))' 2>/dev/null <<<"$_POOL_OPEN_LIST")
  case "$_hit" in
    true)  _POOL_PR_ANY_CACHE[$key]=y; return 0 ;;
    false) _POOL_PR_ANY_CACHE[$key]=n; return 1 ;;
  esac
  _POOL_PR_ANY_CACHE[$key]=u
  return 2
}

