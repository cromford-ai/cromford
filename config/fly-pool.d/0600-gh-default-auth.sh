# >>> gh default auth
# shellcheck source=bin/lib/gh-app-auth.sh
[ -r "$HARNESS/bin/lib/gh-app-auth.sh" ] && . "$HARNESS/bin/lib/gh-app-auth.sh"
# BH-11972: a builder runs repository code, so it gets a one-project machine
# token and never the fleet bearer. With no lib bt_mint is not found, and
# spawn_one refuses.
# shellcheck source=bin/lib/builder-token.sh
. "$HARNESS/bin/lib/builder-token.sh" 2>/dev/null \
  || { BT_WHY="bin/lib/builder-token.sh is missing"; say "$BT_WHY — no machine can be spawned"; }
# #469's rate-limit identity line, on the same fail-open terms as the lib above.
# shellcheck source=bin/lib/gh-limit-logger.sh
[ -r "$HARNESS/bin/lib/gh-limit-logger.sh" ] && . "$HARNESS/bin/lib/gh-limit-logger.sh"
# HOLD gate for the spawn loop (BH-1075)
# shellcheck source=bin/lib/hold.sh
[ -r "$HARNESS/bin/lib/hold.sh" ] && . "$HARNESS/bin/lib/hold.sh"
# shellcheck source=bin/lib/assign-gate.sh
[ -r "$HARNESS/bin/lib/assign-gate.sh" ] && . "$HARNESS/bin/lib/assign-gate.sh"
# >>> issue record (BH-11117) (tests/issue-record-pool-mc.bh-11117-test.sh runs this block)
# The pool's two comment-list reads go through the issue record
# (bin/lib/issue-record.sh irr_read): the hold read of a ticket the ai-build
# listing carries (pool_hold_check_issue) and the re-arm read
# (pool_newest_rearm_at). POOL_IRR_STEP is the knob GH_SOURCE_ISSUES (row
# lane.fly-pool.gh_source_issues): off = GitHub only, today's reads; shadow
# = GitHub decides, a record that differs logs one PRR_SHADOW line and
# GitHub's answer is written back; record (empty: the code fallback, the operator
# 2026-11-30, ship optimizations on) = the record, 0 GitHub calls on a hit,
# and a miss reads GitHub and writes the answer back. No lib on the box, or the lane's GH_SOURCE step off, is off. It is
# resolved once here, in the main shell: both reads run in $( ) subshells.
# Both GitHub reads are --paginate (no cap), so an answer is a whole thread.
# shellcheck source=bin/lib/prr-shadow.sh
[ -r "$HARNESS/bin/lib/prr-shadow.sh" ] && . "$HARNESS/bin/lib/prr-shadow.sh" 2>/dev/null
# shellcheck source=bin/lib/issue-record.sh
[ -r "$HARNESS/bin/lib/issue-record.sh" ] && . "$HARNESS/bin/lib/issue-record.sh" 2>/dev/null
# BH-11527: the tracker seam's gh CLI thread calls (trk_gh_cli_comments, the
# two comment reads below; trk_gh_cli_comment, the hold, terminal and PR-open
# notes). The same gh argv as before. $HARNESS first, then beside this script.
# shellcheck source=bin/lib/tracker/gh-thread.sh
{ [ -r "$HARNESS/bin/lib/tracker/gh-thread.sh" ] && . "$HARNESS/bin/lib/tracker/gh-thread.sh" 2>/dev/null; } \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/tracker/gh-thread.sh" 2>/dev/null || true
POOL_IRR_STEP="${GH_SOURCE_ISSUES:-record}"
command -v irr_read >/dev/null 2>&1 && command -v prr_step >/dev/null 2>&1 || POOL_IRR_STEP=off
if [ "$POOL_IRR_STEP" != off ] && [ "$(prr_step fly-pool)" = off ]; then POOL_IRR_STEP=off; fi
# pool_irr_comments <github-fn> <owner/repo> <n> <out> — <out> gets
# {"comments": [...]}; the rc of the source that answered.
pool_irr_comments() {
  if [ "$POOL_IRR_STEP" = off ]; then "$1" "$4" "$2" "$3"; return $?; fi
  IRR_LANE=fly-pool IRR_STEP="$POOL_IRR_STEP" irr_read comments "$1" "$2" "$3" "$4"
}
# pool_hold_comments_gh <out> <owner/repo> <n> — hold__from_issue's comments
# read (bin/lib/hold.sh), the same gh call under the pool's read cut, as the
# github-fn. It arms the App token first, so a record hit arms nothing.
# rc 0, else 2 with hold_check_issue's verdict line in <out>.err.
pool_hold_comments_gh() {
  local out="${1:-}" raw errf err rc cj
  [ -n "$out" ] || return 2
  : > "$out"; rm -f "$out.err"
  if ! declare -F trk_gh_cli_comments >/dev/null 2>&1; then
    printf 'unreadable\tthe tracker seam bin/lib/tracker/gh-thread.sh is not loaded\n' > "$out.err"; return 2
  fi
  hold__arm "${2:-}"
  errf=$(mktemp 2>/dev/null) || errf=/dev/null
  raw=$(TRK_SLUG="${2:-}" TRK_GH_CLI=hold__gh trk_gh_cli_comments "${3:-}" 2>"$errf"); rc=$?
  if [ "$rc" != 0 ]; then
    err=$(head -n 1 "$errf" 2>/dev/null | tr -d '\r')
    [ -n "$err" ] || err="the comments read of $2#$3 answered rc=$rc"
    [ "$errf" = /dev/null ] || rm -f "$errf"
    printf 'unreadable\t%s\n' "$err" > "$out.err"; return 2
  fi
  [ "$errf" = /dev/null ] || rm -f "$errf"
  if [ -z "$raw" ]; then cj='[]'; else
    cj=$(printf '%s' "$raw" | jq -sc '[ .[] | if type == "array" then .[] else . end ]' 2>/dev/null) || cj=""
  fi
  if [ -z "$cj" ] || ! jq -c '{comments: .}' <<<"$cj" > "$out" 2>/dev/null; then
    : > "$out"; printf 'unreadable\tthe comments for %s#%s did not parse\n' "$2" "$3" > "$out.err"; return 2
  fi
  return 0
}
# pool_hold_check_issue <owner/repo> <n> <issue-json> — hold_check_issue's
# stdout and rc (rc 0 clear, 1 held, 2 unreadable), the comments through
# pool_irr_comments. Step off, a bad argument or no hold_classify: hold_check_issue.
pool_hold_check_issue() {
  local slug="${1:-}" n="${2:-}" ij="${3:-}" t cj v vrc rc=0
  if [ "$POOL_IRR_STEP" = off ] || [ -z "$ij" ] || ! command -v hold_classify >/dev/null 2>&1 \
     || ! command -v jq >/dev/null 2>&1 || ! _irr_args_ok "$slug" "$n"; then
    hold_check_issue "$@"; return $?
  fi
  t=$(mktemp "${TMPDIR:-/tmp}/pool-hold.XXXXXX" 2>/dev/null) || { hold_check_issue "$@"; return $?; }
  pool_irr_comments pool_hold_comments_gh "$slug" "$n" "$t" || rc=$?
  if [ "$rc" != 0 ]; then
    if [ -s "$t.err" ]; then cat "$t.err"; else printf 'unreadable\tthe comments for %s#%s could not be read\n' "$slug" "$n"; fi
    rm -f "$t" "$t.err"; return 2
  fi
  cj=$(jq -c '.comments // empty' "$t" 2>/dev/null) || cj=""
  rm -f "$t" "$t.err"
  [ -n "$cj" ] || { printf 'unreadable\tthe comments for %s#%s did not parse\n' "$slug" "$n"; return 2; }
  v=$(hold_classify "$ij" "$cj"); vrc=$?
  printf '%s\n' "$v"
  # The ambiguous note, as hold__from_issue sends it (BH-3435).
  case "$v" in "held	hold:comment"*|"held	hold:title"*|"held	hold:body"*)
    hold_ambiguous_note "$slug" "$n" "$ij" "$cj" >/dev/null 2>&1 </dev/null ;;
  esac
  return "$vrc"
}
# pool_rearm_gh <out> <owner/repo> <n> — the re-arm read, unchanged (the
# ladder's token; --paginate), as the github-fn. rc 0, else 1.
pool_rearm_gh() {
  local raw
  [ -n "${1:-}" ] || return 1
  : > "$1"
  if [ -n "${POOL_SLUG_TOK:-}" ]; then
    raw=$(GH_TOKEN="$POOL_SLUG_TOK" TRK_SLUG="$2" trk_gh_cli_comments "$3" 2>/dev/null) || return 1
  else
    raw=$(TRK_SLUG="$2" trk_gh_cli_comments "$3" 2>/dev/null) || return 1
  fi
  printf '%s' "$raw" | jq -sc '{comments: [ .[] | if type == "array" then .[] else . end ]}' > "$1" 2>/dev/null || { : > "$1"; return 1; }
}
# <<< issue record (BH-11117)
# The HOLD verdict kept across ticks, keyed on the issue listing (BH-6549)
# shellcheck source=bin/lib/pool-hold-cache.sh
[ -r "$HARNESS/bin/lib/pool-hold-cache.sh" ] && . "$HARNESS/bin/lib/pool-hold-cache.sh"
# A box off the tailnet is named once, not only per ticket (BH-6693)
# shellcheck source=bin/lib/pool-tailnet.sh
[ -r "$HARNESS/bin/lib/pool-tailnet.sh" ] && . "$HARNESS/bin/lib/pool-tailnet.sh"
# N harness syncs in a row fail: one probe per tick and ONE alert, not a destroy loop (BH-8780)
# shellcheck source=bin/lib/pool-sync-streak.sh
[ -r "$HARNESS/bin/lib/pool-sync-streak.sh" ] && . "$HARNESS/bin/lib/pool-sync-streak.sh"
# Per-tick REST caches for the spawn-decision reads (BH-1075)
declare -A _POOL_HEAD_CACHE=() _POOL_PR_CACHE=() _POOL_HOLD_CACHE=() _POOL_COMMENT_CACHE=()
# The listing key per issue number, and the per-tick hold-cache counters (BH-6549)
declare -A _POOL_HOLD_LKEY=()
_POOL_HOLD_LIST=""; _POOL_HOLD_LIB=""; _PHC_V=""; _PHC_TTL=""; _PHC_PAGES=""
_PHC_HITS=0; _PHC_MISSES=0; _PHC_BAD=0; _PHC_READ_S=0; _PHC_GATED=0
# The listed issue object per issue number, and the hold-read counters (BH-7942)
declare -A _POOL_HOLD_IJ=()
_PHR_V=""; _PHR_BATCHED=0; _PHR_RETRIES=0; _PHR_RETRY_OK=0; _PHR_RETRY_OFF=0; _PHC_LIST_RETRIED=0
# The PR the open-PR gate found, so the one comment it posts can NAME it. Kept
# out of _POOL_PR_CACHE because that one answers y/n/u and a caller reads it
# with a case: a third value would have to be parsed everywhere it is read.
declare -A _POOL_PR_NUM=() _POOL_PR_URL=()
# BH-9598: 1 when the key's open PR is the stack-foreign stop draft (a draft
# whose body has `<!-- stack-foreign-stop: <KEY> `, bin/lib/rb/pr.sh). Read from
# the same body the PR gate already fetched; the self open-PR gate lets it by.
declare -A _POOL_PR_STOP=()
# The repo's open-PR list, read once per tick for the parent-done check
# (BH-6671) and the wide self gate (BH-10730): [{ref,title,number,url,owner}],
# its read state (ok | u), and y/n/u per key. _POOL_PR_REF is the head ref of
# the last pool_pr_other_for_key hit.
_POOL_OPEN_LIST=""; _POOL_OPEN_LIST_ST=""; _POOL_PR_REF=""; _POOL_OPEN_LIST_NOREAD=""
declare -A _POOL_PR_ANY_CACHE=()
# <<< gh default auth
# WHICH CREDENTIAL CAN SEE A REPO (BH-765). The reap gate below used to read
# env/github-admin.env by hand, which meant it spent the one org-admin PAT on
# every repo the default one cannot see and never asked the App installation
# token at all. One seam answers that question for the whole fleet; it is
# sourced HERE, at top level, because it captures the tick's own GH_TOKEN as
# "the caller's" and a source from inside the reap loop would capture whatever
# a previous iteration had exported.
# shellcheck source=bin/lib/gh-repo-token.sh
[ -r "$HARNESS/bin/lib/gh-repo-token.sh" ] && . "$HARNESS/bin/lib/gh-repo-token.sh"
# BH-10218: the ladder's visibility probe answers from the repo-meta memo until a
# push or repository wake for the repo (or REPO_META_BACKSTOP_S). Fail-open.
{ [ -r "$HARNESS/bin/lib/repo-meta.sh" ] && . "$HARNESS/bin/lib/repo-meta.sh" && repo_meta_arm; } 2>/dev/null || :
# >>> gh default auth
# THE TICK'S OWN IDENTITY (BH-470, #424), for the `gh` calls this dispatcher
# makes itself — the reap-time PR verify reads. BELOW the two libs above on
# purpose: gh-repo-token.sh captures the caller's token as "the default" when it
# is sourced, and that default must stay the box PAT so its ladder still has a
# rung to fall back to. Per-machine minting in spawn_one, the POOL_GH_TOKEN_*
# rotation and the env bundle swap read FILES, not this variable, and are
# untouched.
command -v gh_default_auth_for_project >/dev/null 2>&1 && { gh_default_auth_for_project "$P" || true; }
# <<< gh default auth
# A builder's CLAUDE credential (2026-09-14, the operator: "use them for the builder
# lanes, the fly boxes"). Same seam as the GitHub token one line up: sourced for
# pool_account_lease/release only, the token itself picked per machine in
# spawn_one. Unarmed — no env/tokens.d, POOL_ACCOUNT_ROUTING=0,
# flags/pool-account-routing-off — this defines functions and changes nothing.
# shellcheck source=bin/lib/pool-account.sh
[ -r "$HARNESS/bin/lib/pool-account.sh" ] && . "$HARNESS/bin/lib/pool-account.sh"
# BH-11924: does this project have a Claude account that can serve? Absent: open.
# shellcheck source=bin/lib/pool-intake.sh
[ -r "$HARNESS/bin/lib/pool-intake.sh" ] && . "$HARNESS/bin/lib/pool-intake.sh"
# Which url on a reaped record is that record's OWN pr (BH-848). Guarded the same
# way: absent, the reap block keeps its first-url grep.
# shellcheck source=bin/lib/result-pr-url.sh
[ -r "$HARNESS/bin/lib/result-pr-url.sh" ] && . "$HARNESS/bin/lib/result-pr-url.sh"
# Is this build's result ALREADY a row the owning box can pull, and — the half
# this reap could not express on its own — could the question even be asked
# (BH-1041)? bd_result_in_ledger answers all three. Guarded like every lib
# above: on a half-synced box the function is absent, the reap reads that as
# "no client" and pushes over ssh exactly as it always has.
# shellcheck source=bin/lib/builder-direct.sh
[ -r "$HARNESS/bin/lib/builder-direct.sh" ] && . "$HARNESS/bin/lib/builder-direct.sh"
# Account leases outlive nothing: a machine that died between two ticks (or a
# whole pool destroyed by hand) would otherwise hold its account's lease for
# ever, and an account that looks busy is an account this picker stops using. The
# TTL sweep runs once per tick, before anything reads a lease count — and it has
# to sit BELOW the source above, or `command -v` is false and it never runs.
command -v pool_account_prune >/dev/null 2>&1 && pool_account_prune
# --- THE TOKEN HAS TO OUTLIVE THE BUILD (2026-09-14, project-5 TK-680/681/682) -
# An installation token lives exactly one hour. A pool build takes 40-75 minutes.
# The two numbers were never compared, so TK-680/681/682 were spawned 13:29Z on a
# token minted 12:42Z and their pre-PR push at 13:53Z answered `remote: Invalid
# username or token`; three finished builds were thrown away and requeued, and the
# orchestrator fell the whole fleet back to the PAT at 14:15Z.
#
# Three numbers fix it and all three are knobs, because the right answer is "longer
# than a build" and a build's length is a property of the project, not of this file:
#   MIN_LIFE     no bundle ships a token with less life than this (spawn side)
#   ROTATE_BEFORE  a live machine inside this much of expiry is handed a new one
#   ROTATE_EVERY   and never more often than this, per machine
# 55 + 20 minutes means a machine is re-tokened at roughly minute 40 of its hour
# and every build shorter than ~75 minutes never sees an expiry at all.
POOL_GH_TOKEN_MIN_LIFE="${POOL_GH_TOKEN_MIN_LIFE:-3300}"
POOL_GH_TOKEN_ROTATE_BEFORE="${POOL_GH_TOKEN_ROTATE_BEFORE:-1200}"
POOL_GH_TOKEN_ROTATE_EVERY="${POOL_GH_TOKEN_ROTATE_EVERY:-1800}"
# One slug lookup for the whole tick: it is the same answer for every machine and
# the rotation below needs it without a project env bundle to read REPO_SLUG from.
POOL_SLUG=$("$HARNESS/bin/fleet-conf.sh" "$P" repo 2>/dev/null || true)
case "$POOL_SLUG" in */*) ;; *) POOL_SLUG="" ;; esac
# BH-7421: the tick clock and its two knobs, both lane knobs (catalog/lanes.d/
# fly-pool.knobs.d): POOL_GH_READ_TIMEOUT_S (20) cuts one GitHub read;
# POOL_TICK_BUDGET_S (600) ends the row walk for this project (0 = off).
POOL_TICK_T0=$(date +%s)
case "${POOL_GH_READ_TIMEOUT_S:-}" in ''|*[!0-9]*) POOL_GH_READ_TIMEOUT_S=20 ;; esac
case "${POOL_TICK_BUDGET_S:-}" in ''|*[!0-9]*) POOL_TICK_BUDGET_S=600 ;; esac
[ "$POOL_GH_READ_TIMEOUT_S" -le 300 ] || POOL_GH_READ_TIMEOUT_S=300
[ "$POOL_TICK_BUDGET_S" -le 86400 ] || POOL_TICK_BUDGET_S=86400
# BH-8742 (#7436 item 3): `timeout N gh` sent only TERM, and a gh that ignores
# TERM held the pool lock past the cut. pool_gh_kill_args sets the global
# POOL_GH_READ_KILL_ARGS=(-k <n>) that pool_rest_read and hold__gh put in
# front of the limit. Knob POOL_GH_READ_KILL_AFTER_S
# (catalog/lanes.d/fly-pool.knobs.d/POOL_GH_READ_KILL_AFTER_S.json), fallback
# 5, 0 = off, over 60 = 5. Set only when `timeout -k 1 5 true` exits 0, so a
# `timeout` that does not take -k keeps today's argv.
pool_gh_kill_args() {
  local k="${POOL_GH_READ_KILL_AFTER_S:-5}"
  POOL_GH_READ_KILL_ARGS=()
  case "$k" in
    ''|*[!0-9]*) say "POOL_GH_READ_KILL_AFTER_S='$k' is not a number of seconds — using 5"; k=5 ;;
  esac
  if [ "$k" -gt 60 ]; then say "POOL_GH_READ_KILL_AFTER_S=$k is over 60 — using 5"; k=5; fi
  [ "$k" -gt 0 ] || return 0
  command -v timeout >/dev/null 2>&1 && timeout -k 1 5 true >/dev/null 2>&1 || return 0
  POOL_GH_READ_KILL_ARGS=(-k "$k")
  return 0
}
pool_gh_kill_args
# BH-7942: POOL_HOLD_READ_TIMEOUT_S (45, a lane knob) cuts every HOLD read: the
# ai-build listing pages, an issue GET and a comments read. 0 = no cut.
case "${POOL_HOLD_READ_TIMEOUT_S:-}" in
  '') POOL_HOLD_READ_TIMEOUT_S=45 ;;
  *[!0-9]*) say "POOL_HOLD_READ_TIMEOUT_S=$POOL_HOLD_READ_TIMEOUT_S is not a number of seconds (0-300) — using 45"; POOL_HOLD_READ_TIMEOUT_S=45 ;;
esac
[ "$POOL_HOLD_READ_TIMEOUT_S" -le 300 ] || POOL_HOLD_READ_TIMEOUT_S=300
# KILL FLAGS, and they are deliberately two. GH_APP_TOKENS=0 / flags/gh-app-tokens-off
# (or the `switch.gh-app-tokens-off` settings row) is the existing one and it
# turns the WHOLE App-token path off — no swap, no rotation, no
# /run/harness-env/gh-token, and fly/builder-runner.sh then keeps the credential
# helper it has today. GH_APP_ROTATE=0 / flags/gh-app-rotate-off (or the
# `switch.gh-app-rotate-off` settings row) turns off ONLY the rotation,
# for the case where the spawn-time swap is fine and the per-tick re-mint is what
# someone wants to stop.
command -v lane_switch >/dev/null 2>&1 || . "$(dirname "${BASH_SOURCE[0]}")/lib/lane-switch.sh" 2>/dev/null || lane_switch() { [ -e "${HARNESS:-${H:-/root/harness}}/flags/$1" ]; }
gh_rotate_armed() {
  command -v gh_auth_armed >/dev/null 2>&1 || return 1
  gh_auth_armed || return 1
  [ -x "$HARNESS/bin/gh-token.sh" ] || return 1
  lane_switch gh-app-rotate-off && return 1
  [ "${GH_APP_ROTATE:-1}" = 0 ] && return 1
  return 0
}
