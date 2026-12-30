#!/bin/bash
# bin/lib/mr-red-unblock.sh — BH-9542 (BH-9532.3, #9542): the decision rules
# and the row helpers of Mr Red's unblock levers (bin/staff/mr-red.d/40-freeze.sh,
# 50-unstick.sh, 60-migration.sh). It defines functions only and runs nothing
# on source. The pure rules (mru_real_merges, mru_log_failing_tests,
# mru_head_green, mru_sql_statements, mru_sql_destructive) need jq and awk
# only. The others need bin/jobs-client.sh, bin/lib/staff-contract.sh and
# bin/lib/mr-red.sh loaded first (the tick loads them); mru_requeue also needs
# gh_rest (bin/lib/gh-rest.sh).
#
#   mru_repo_ok <repo>          rc 0 when <repo> is in the row
#                               staff.mr-red.unblock_repos (comma or space
#                               list; `-` = none; fallback HARNESS_REPO from
#                               bin/lib/deployment.sh).
#   mru_repos                   prints the repos of that row, one a line,
#                               sorted unique; nothing for `-` or no repo.
#   mru_real_merges <compare>   <compare> is the GitHub compare answer (JSON
#                               text or a file; pages may follow one another).
#                               Prints the PR number of each real merge, sorted,
#                               one a line. A real merge is (i) 2+ parents and
#                               the subject `Merge pull request #N from `, or
#                               (ii) 1 parent, the subject ends `(#N)` and the
#                               committer login is web-flow (a squash merge).
#                               rc 2 = undecided: not parsable, no commits list,
#                               or total_commits > the commits read.
#   mru_log_failing_tests <log>...
#                               the `tests/...` names of the Harness CI shard
#                               lines `--- <test> rc=<n> ...` with n != 0, at
#                               the start of a line (after the timestamp),
#                               sorted unique. A path with a `..` segment is
#                               no test. rc 1 when a log cannot be read.
#   mru_head_green <check-runs> <check-runs> is the check-runs answer (JSON
#                               text or a file; pages may follow one another,
#                               or a bare array). rc 0 = 1+ runs, all
#                               completed, each conclusion success, neutral or
#                               skipped; rc 1 = a completed run with any other
#                               conclusion; rc 2 = a run not completed, 0 runs
#                               or not parsable. rc 1 wins over rc 2.
#   mru_sql_statements <file>   the statements of a SQL file, one a line:
#                               `--` and `/* */` comments outside quotes are
#                               dropped, `;` outside quotes splits, white space
#                               runs fold to one space. rc 1 = unreadable.
#   mru_sql_destructive <stmt>  rc 1 (safe) only when the statement is one this
#                               rule knows: BEGIN / COMMIT; SELECT with no call;
#                               CREATE TABLE / INDEX / TYPE; ALTER TABLE with
#                               only ADD actions; INSERT ... VALUES; DELETE FROM
#                               / UPDATE ... SET whose WHERE is an AND of
#                               <column> = <literal>, IN (<literals>) or IS
#                               NULL. rc 0 (destructive) for EVERYTHING else,
#                               an unknown statement and $$ text included.
#   mru_outcome <item> <lever> <approach> <state> <dry 0|1> <evidence-json>
#                               an OUTCOME row (plan A3): POST it (state
#                               not-configured, else started) with the item's
#                               fingerprint, target, repo and project, then
#                               PATCH it to <state> with <evidence-json>.
#                               Prints the action key. rc 1 = a write failed.
#   mru_try <fp> <lever> <base> prints <base>, or <base>:t<n> where n = 1 +
#                               the failed rows of that base (approach <base>
#                               or <base>:t<k>) of this fingerprint and lever;
#                               prints `spent` when n > staff.mr-red.unblock_tries
#                               (fallback 3). rc 1 = the read failed.
#   mru_fix_round_held <project> <slug> <n>
#                               rc 0 = a queued or claimed fix-round row names
#                               this PR (cap_key or the rkey argument is
#                               br_rkey "<slug>#<n>", or the url argument is the
#                               PR's); rc 1 = none; rc 2 = unreadable (the
#                               caller treats it as held: no push).
#   mru_verdict <slug> <n> <head>
#                               the head-bound verdict: a standing row
#                               (vd_standing), then the box row (vd_box_word);
#                               loads bin/lib/verdicts.sh when needed. Prints
#                               merge, verdict-block, no-verdict or
#                               verdict-unreadable. rc 0 = merge; rc 1 = no
#                               MERGE / MERGE-WITH-NOTES on that head; rc 2 =
#                               unreadable or not configured.
#   mru_dw_owned <slug> <n> <head>
#                               rc 0 = a dequeue-watch requeue row (claimed,
#                               done or waiting) names this head; rc 1 = none;
#                               rc 2 = unreadable.
#   mru_frozen <slug>           rc 0 = GET /api/main-red lists a live freeze of
#                               the repo; rc 1 = none; rc 2 = unreadable.
#   mru_conductor_hold <project> <slug> <n> <url> <head>
#                               the conductor's own holds (see the function).
#   mru_requeue <slug> <n> <head> [project]
#                               the head-bound requeue: the live head must be
#                               <head>, a standing MERGE / MERGE-WITH-NOTES on
#                               it (vd_standing, then vd_box_word), no
#                               dequeue-watch requeue on it, no conductor
#                               requeue mark and no mru_conductor_hold; then
#                               mc_requeue_mergify in a subshell that loads the
#                               conductor lib, then the conductor's requeue
#                               mark (when its lib has one). Prints the outcome word. rc 1 =
#                               a read or write failed; rc 0 = requeued or a
#                               skip with its reason.

# _mru_json <text-or-file> — prints the JSON text: the file's bytes when the
# argument names a readable file, else the argument itself.
_mru_json() {
  local a="${1:-}"
  if [ -n "$a" ] && [ "${#a}" -lt 4096 ] && [ -f "$a" ] && [ -r "$a" ]; then cat -- "$a"; else printf '%s' "$a"; fi
}

mru_repos() {
  local def repos
  # BH-4080: the fallback is HARNESS_REPO, whose default lives in the
  # deployment defaults home (bin/lib/deployment.sh), never a literal here.
  def="${HARNESS_REPO:-}"
  if ! [[ $def =~ ^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$ ]]; then
    # shellcheck source=bin/lib/deployment.sh
    def=$(unset HARNESS_REPO; . "${HARNESS_DEPLOYMENT_FILE-${LIBD:-${HARNESS:-${H:-}}/bin}/lib/deployment.sh}" >/dev/null 2>&1; printf '%s' "${HARNESS_REPO:-}")
  fi
  repos=$(mrr_setting unblock_repos "${def:--}" 2>/dev/null)   # row staff.mr-red.unblock_repos
  [ -n "$repos" ] && [ "$repos" != - ] || return 0
  tr ', ' '\n\n' <<<"$repos" | grep -E '^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$' | LC_ALL=C sort -u
}

mru_repo_ok() {
  local repo="${1:-}"
  [[ $repo =~ ^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$ ]] || return 1
  grep -qxF -- "$repo" <<<"$(mru_repos)"
}

mru_real_merges() {
  local out
  out=$(_mru_json "${1:-}" | jq -rs '
    if length == 0 or (map(type == "object" and (.commits | type) == "array") | all | not) then error("shape") else . end
    | (map(.total_commits // 0) | max) as $t
    | [.[].commits[]] as $c
    | if $t > ($c | length) then error("truncated") else . end
    | $c[]
    | ((.commit.message // "") | split("\n")[0]) as $s
    | ((.parents // []) | length) as $np
    | (.committer.login // "") as $l
    | if $np >= 2 and ($s | test("^Merge pull request #[0-9]+ from ")) then ($s | capture("^Merge pull request #(?<n>[0-9]+) ").n)
      elif $np == 1 and $l == "web-flow" and ($s | test("\\(#[0-9]+\\)$")) then ($s | capture("\\(#(?<n>[0-9]+)\\)$").n)
      else empty end' 2>/dev/null) || return 2
  [ -n "$out" ] || return 0
  printf '%s\n' "$out" | sort -n -u
}

mru_log_failing_tests() {
  local f rc=0
  [ "$#" -gt 0 ] || return 1
  for f in "$@"; do [ -f "$f" ] && [ -r "$f" ] || rc=1; done
  [ "$rc" = 0 ] || return 1
  # The ESC byte of a colour code is dropped first, then the `[..m` left over.
  cat -- "$@" | tr -d '\033' | sed -E 's/\[[0-9;]*m//g' \
    | sed -nE 's/^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z )?--- (tests\/[A-Za-z0-9._\/-]+) rc=([0-9]+)( .*)?$/\2 \3/p' \
    | awk '$2 != "0" && $1 !~ /(^|\/)\.\.(\/|$)/ { print $1 }' | LC_ALL=C sort -u
}

mru_head_green() {
  local rc
  rc=$(_mru_json "${1:-}" | jq -rs '
    [.[] | if type == "array" then .[] elif type == "object" and (.check_runs | type) == "array" then .check_runs[] else error("shape") end] as $r
    | if ($r | length) == 0 then 2
      elif ($r | any(.status == "completed" and ((.conclusion // "") | IN("success", "neutral", "skipped") | not))) then 1
      elif ($r | any(.status != "completed")) then 2
      else 0 end' 2>/dev/null) || return 2
  case "$rc" in 0|1|2) return "$rc" ;; *) return 2 ;; esac
}

mru_sql_statements() {
  local f="${1:-}"
  [ -n "$f" ] && [ -f "$f" ] && [ -r "$f" ] || return 1
  awk '
    { buf = (NR == 1 ? $0 : buf "\n" $0) }
    function emit(x) { gsub(/[ \t\r\n]+/, " ", x); sub(/^ /, "", x); sub(/ $/, "", x); if (x != "") print x }
    END {
      s = buf; n = length(s); st = ""; q = ""; i = 1
      while (i <= n) {
        c = substr(s, i, 1); d = substr(s, i + 1, 1)
        if (q != "") {
          st = st c
          if (c == q) { if (d == q) { st = st d; i += 2; continue } q = "" }
          i++; continue
        }
        if (c == "-" && d == "-") { while (i <= n && substr(s, i, 1) != "\n") i++; continue }
        if (c == "/" && d == "*") {
          i += 2
          while (i <= n && !(substr(s, i, 1) == "*" && substr(s, i + 1, 1) == "/")) i++
          i += 2; st = st " "; continue
        }
        if (c == "\047" || c == "\"" || c == "`") { q = c; st = st c; i++; continue }
        if (c == ";") { emit(st); st = ""; i++; continue }
        st = st c; i++
      }
      emit(st)
    }' "$f"
}

# The parts of the allow list. Quoted text is blanked before the match, so a
# string is '' and a quoted name is "" or ``.
_MRU_NM='(""|``|[A-Z_][A-Z0-9_]*)'
_MRU_NAME="$_MRU_NM(\\.$_MRU_NM)*"
_MRU_LIT="(''|-?[0-9]+(\\.[0-9]+)?)"
# A bare column only: SQLite reads "x" = 'x' as two equal strings.
_MRU_COL='(``|[A-Z_][A-Z0-9_]*)'
_MRU_TERM="$_MRU_COL ?(= ?$_MRU_LIT|IN ?\\( ?$_MRU_LIT( ?, ?$_MRU_LIT)* ?\\)|IS NULL)"
_MRU_COND="$_MRU_TERM( AND $_MRU_TERM)*"
# Calls that only make a value; any other call in a value may do anything.
_MRU_CALLS='(NOW|GEN_RANDOM_UUID|DATETIME|DATE|STRFTIME|UNIXEPOCH) ?\([^()]*\)'

mru_sql_destructive() {
  local s="${1:-}" a prev b='(^|[^A-Z0-9_])' e='([^A-Z0-9_]|$)'
  # A backslash or dollar quote moves the end of a string, so this reader and
  # the splitter may not agree with the database on where a statement ends.
  [[ $s == *\\* ]] && return 0
  s=$(printf '%s' "$s" | sed -E "s/'([^']|'')*'/''/g; s/\"[^\"]*\"/\"\"/g; s/\`[^\`]*\`/\`\`/g")
  s="${s^^}"; s="${s//[$'\n\t\r']/ }"
  s=$(sed -E 's/ +/ /g; s/^ //; s/[ ;]+$//' <<<"$s")
  a="${s//\'\'/}"; a="${a//\"\"/}"; a="${a//\`\`/}"
  [[ $a == *[\'\"\`\$\[]* ]] && return 0
  case "$s" in BEGIN|COMMIT|"BEGIN TRANSACTION"|"COMMIT TRANSACTION") return 1 ;; esac
  if [[ $s =~ ^DELETE\ FROM\ $_MRU_NAME\ WHERE\ (.*)$ ]]; then
    _mru_bounded "${s#* WHERE }"; return $?
  elif [[ $s =~ ^UPDATE\ $_MRU_NAME\ SET\ (.*)$ ]]; then
    s=$(sed -E "s/$_MRU_CALLS/''/g" <<<"$s")
    a="${s%% WHERE *}"
    [ "$a" != "$s" ] && [[ $a != *\(* ]] && ! [[ $a =~ ${b}(FROM|SELECT)$e ]] || return 0
    _mru_bounded "${s#* WHERE }"; return $?
  fi
  # A foreign key's action is a definition, not a DELETE or an UPDATE.
  case "$s" in "CREATE TABLE "*|"ALTER TABLE "*) s=$(sed -E 's/ ON (DELETE|UPDATE) (CASCADE|RESTRICT|NO ACTION|SET NULL|SET DEFAULT)//g' <<<"$s") ;; esac
  [[ $s == INSERT\ * ]] && s=$(sed -E 's/ ON CONFLICT ?(\([^()]*\) ?)?DO NOTHING$//' <<<"$s")
  s=$(sed -E "s/$_MRU_CALLS/''/g" <<<"$s")
  [[ $s =~ ${b}(DROP|TRUNCATE|DELETE|UPDATE|REPLACE|MERGE|EXECUTE|CALL|DO)$e ]] && return 0
  [[ $s =~ ${b}DEFAULT[\ \(]+[A-Z_\"\`][A-Z0-9_.\"\`]*\ ?\( ]] && return 0
  if [[ $s =~ ^SELECT\ [^\(]*$ ]]; then return 1
  elif [[ $s =~ ^CREATE\ (TABLE|INDEX|UNIQUE\ INDEX|TYPE)\  ]]; then
    [[ $s =~ ${b}SELECT$e ]] && return 0
    return 1
  elif [[ $s =~ ^INSERT\ (OR\ IGNORE\ )?INTO\ $_MRU_NAME\ ?(\([^\(\)]*\)\ ?)?VALUES\ ?\( ]]; then
    [[ ${s#*VALUES} =~ [A-Z0-9_\"\`]\ ?\( ]] && return 0
    return 1
  elif [[ $s =~ ^ALTER\ TABLE\ (IF\ EXISTS\ )?(ONLY\ )?$_MRU_NAME\ (ADD\ .*)$ ]]; then
    # Every top-level action is an ADD: drop each (...) group, split on commas.
    a="ADD ${s#* ADD }"; prev=""
    while [ "$a" != "$prev" ]; do prev=$a; a=$(sed -E 's/\([^()]*\)/ /g' <<<"$a"); done
    grep -qvE '^ ?ADD ' <<<"${a//,/$'\n'}" && return 0
    return 1
  fi
  return 0
}

# _mru_bounded <where> — the rc mru_sql_destructive returns for a DELETE or an
# UPDATE: 1 when the WHERE is bounded, else 0.
_mru_bounded() {
  [[ $1 =~ ^$_MRU_COND$ ]] || return 0
  [[ $1 =~ (^|\ )(TRUE|FALSE|NULL|NOT)\ ?(=|IN|IS) ]] && return 0
  return 1
}

mru_outcome() {
  local it="${1:-}" lever="${2:-}" appr="${3:-}" state="${4:-}" dry="${5:-0}" ev="${6:-}" st0 body out key
  [ -n "$ev" ] || ev='{}'
  case "$dry" in 0|1) ;; *) return 1 ;; esac
  jq -e 'type == "object"' <<<"$ev" >/dev/null 2>&1 || return 1
  st0=started; [ "$state" = not-configured ] && st0=not-configured
  body=$(jq -c --arg l "$lever" --arg a "$appr" --arg s "$st0" --argjson d "$dry" --argjson e "$ev" '
    {lever: $l, target, fingerprint, repo, project, target_kind: (.target_kind // "pr"), approach: $a, state: $s,
     dry_run: $d, red_check: (.checks[0] // null), evidence_json: $e}' <<<"$it" 2>/dev/null) || return 1
  out=$(mrr_action_post "$body") || return 1
  key=$(jq -r '.action.action_key // ""' <<<"$out" 2>/dev/null)
  [[ $key =~ ^[0-9a-f]{64}$ ]] || return 1
  mrr_action_patch "$key" "$(jq -nc --arg s "$state" --argjson e "$ev" '{state: $s, evidence_json: $e}')" >/dev/null || return 1
  printf '%s\n' "$key"
}

mru_try() {
  local fp="${1:-}" lever="${2:-}" base="${3:-}" rows max n
  [[ $fp =~ ^[0-9a-f]{64}$ ]] && [ -n "$lever" ] && [ -n "$base" ] || return 1
  rows=$(mrr_actions_get "fingerprint=$fp&lever=$lever&limit=20") || return 1
  n=$(jq -r --arg b "$base" '
    if (.actions | type) != "array" then error("shape") else . end
    | [.actions[] | select(.state == "failed" and ((.approach == $b) or ((.approach | startswith($b + ":t")) and (.approach[($b | length) + 2:] | test("^[0-9]+$")))))]
    | length' <<<"$rows" 2>/dev/null) || return 1
  max=$(staff_knob mr-red unblock_tries 3)   # fallback 3; row staff.mr-red.unblock_tries
  n=$((n + 1))
  if [ "$n" -gt "$max" ]; then echo spent
  elif [ "$n" = 1 ]; then printf '%s\n' "$base"
  else printf '%s:t%s\n' "$base" "$n"; fi
}

mru_fix_round_held() {
  local p="${1:-}" slug="${2:-}" n="${3:-}" q resp rk
  [ -n "$p" ] && [[ $n =~ ^[0-9]+$ ]] && [ -n "$slug" ] || return 2
  # The resolver's rkey for a conductor PR key (bin/lib/br/record.sh br_rkey).
  rk="${slug}#${n}"; rk="${rk//[^A-Za-z0-9._-]/-}"
  for q in queued claimed; do
    resp=$(_jobs_req GET "/api/fix-rounds?project=$p&status=$q&limit=500") || return 2
    jq -e '(.fix_round_jobs | type) == "array"' <<<"$resp" >/dev/null 2>&1 || return 2
    jq -e --arg rk "$rk" --arg u "https://github.com/$slug/pull/$n" '
      .fix_round_jobs | any(.cap_key == $rk
        or ((.args | type) == "array" and ((.args[1] // "") == $rk or (.args[3] // "") == $u)))' <<<"$resp" >/dev/null 2>&1 && return 0
  done
  return 1
}

mru_verdict() {
  local slug="${1:-}" n="${2:-}" hd="${3:-}" root
  [[ $n =~ ^[0-9]+$ ]] && [ -n "$slug" ] && [[ $hd =~ ^[0-9a-f]{40}$ ]] || { echo verdict-unreadable; return 2; }
  root="${HARNESS:-${H:-}}"
  (
    # shellcheck source=bin/lib/verdicts.sh
    declare -F vd_standing >/dev/null || { [ -n "$root" ] && . "$root/bin/lib/verdicts.sh" >/dev/null 2>&1; }
    for f in vd_standing vd_box_word; do declare -F "$f" >/dev/null || { echo verdict-unreadable; exit 2; }; done
    w=$(vd_standing "$slug" "$n" "$hd" 2>/dev/null); r=$?
    case "$r" in
      0) case "$(cut -f1 <<<"$w")" in BLOCK) echo verdict-block; exit 1 ;; MERGE|MERGE-WITH-NOTES) echo merge; exit 0 ;; *) echo no-verdict; exit 1 ;; esac ;;
      1) w=$(vd_box_word "$slug" "$n" "$hd" 2>/dev/null); r=$?
         case "$r:$w" in 0:MERGE|0:MERGE-WITH-NOTES) echo merge; exit 0 ;; 2:*) echo verdict-unreadable; exit 2 ;; *) echo no-verdict; exit 1 ;; esac ;;
      *) echo verdict-unreadable; exit 2 ;;
    esac
  )
}

mru_frozen() {
  local out
  out=$(_jobs_req GET /api/main-red < /dev/null) || return 2
  jq -e '.main_red | type == "array"' <<<"$out" >/dev/null 2>&1 || return 2
  jq -e --arg s "${1:-}" '.main_red | any(.slug == $s)' <<<"$out" >/dev/null 2>&1
}

mru_dw_owned() {
  local slug="${1:-}" n="${2:-}" hd="${3:-}" q
  [[ $n =~ ^[0-9]+$ ]] && [ -n "$slug" ] && [[ $hd =~ ^[0-9a-f]{40}$ ]] || return 2
  q=$(_jobs_req GET "/api/dequeue-watch/actions?repo=$(tr '[:upper:]' '[:lower:]' <<<"$slug")&pr=$n&head=$hd") || return 2
  jq -e '(.rows | type) == "array"' <<<"$q" >/dev/null 2>&1 || return 2
  jq -e '.rows | any(.action == "requeue" and (.status == "claimed" or .status == "done" or .status == "waiting"))' <<<"$q" >/dev/null 2>&1 && return 0
  return 1
}

# _MRU_PASS_KINDS — the ready-why note kinds (mc_ready_why, bin/lib/mc/classify.sh)
# that only say what one conductor tick did, not a hold: the queue did not
# answer, a read or a lock failed. Every other kind on this head is a hold.
_MRU_PASS_KINDS=" queue-held enqueue-failed merge-failed direct-failed worker-locked gh-unread state-moved merge-lock machine-deferred "

# _mru_note_stale <slug>#<n> <head> — rc 0 when the conductor queued this head
# after it wrote its ready-why note: the row is QUEUED on <head> and its since is
# not before the note. The conductor enqueues only a head with no hold left, it
# never deletes the note, and a PR the breaker pauses keeps its QUEUED row, so
# such a note is history. No row, another state or another head: rc 1, the note
# counts.
_mru_note_stale() {
  local st since rh ts
  IFS=$'\t' read -r _ st since rh _ <<<"$(mc_row_get "$1")"
  [ "$st" = QUEUED ] && [ "$rh" = "$2" ] || return 1
  IFS=$'\t' read -r ts _ < "$MC_STATE_DIR/ready-why/$(mc_handoff_id "$1")" || return 1
  [[ $ts =~ ^[0-9]+$ ]] && [[ $since =~ ^[0-9]+$ ]] && [ "$ts" -le "$since" ]
}

# mru_conductor_hold <project> <slug> <n> <url> <head> — the holds the
# conductor applies in its READY arm before its own enqueue
# (bin/merge-conductor.sh), asked again here because mc_enqueue and the merge
# PUT and the requeue do not ask them. Prints `<kind>\t<why>`.
#   rc 0  held: the main-red freeze is up for the repo (main_red_flag); the
#         PR-dependency gate holds (pdg_hold rc 0: an open Blocked-by /
#         DEPENDS PR); in enforce, a specialist lens is owed on the head
#         (rs_ready rc 1, BH-11928); or the conductor's ready-why note on THIS head has a
#         kind outside _MRU_PASS_KINDS (main-red, dep-hold, prod-red, e2e-red,
#         e2e-running, prequeue-pending, ticket-hold, lead-held, block-gate,
#         budget, merges-off, ...) and is not stale (_mru_note_stale).
#   rc 1  no hold.
#   rc 2  a check could not run or read (no lib, pdg_hold or rs_ready rc 2): FAIL CLOSED,
#         the act fails and the next tick asks again.
mru_conductor_hold() {
  (
    project="$1" slug="$2" n="$3" url="$4" hd="$5"
    hl="${HARNESS:-${H:-}}/bin/lib"
    # shellcheck source=bin/lib/merge-conductor-lib.sh
    . "$hl/merge-conductor-lib.sh" >/dev/null 2>&1
    # shellcheck source=bin/lib/main-red-gate.sh
    declare -F main_red_flag >/dev/null || . "$hl/main-red-gate.sh" >/dev/null 2>&1
    # shellcheck source=bin/lib/pr-dep-gate.sh
    declare -F pdg_hold >/dev/null || . "$hl/pr-dep-gate.sh" >/dev/null 2>&1
    # shellcheck source=bin/lib/review-ready.sh
    declare -F rs_ready >/dev/null || . "$hl/review-ready.sh" >/dev/null 2>&1
    for fn in main_red_flag pdg_hold rs_ready mc_ready_why_kind mc_row_get mc_handoff_id; do
      declare -F "$fn" >/dev/null || { printf 'not-configured\t%s' "$fn"; exit 2; }
    done
    if f=$(main_red_flag "$project" "$slug" 2>/dev/null) && [ -n "$f" ]; then
      printf 'main-red\t%s main is red (flags/%s)' "$slug" "$f"; exit 0
    fi
    rc=0; out=$(pdg_hold "$slug" "$n" "$url" "" 2>/dev/null) || rc=$?
    case "$rc" in
      0) printf 'dep-hold\tit declares %s that is still open' "${out:-a dependency}"; exit 0 ;;
      1) ;;
      *) printf 'dep-unread\tthe PR-dependency gate could not read (rc %s)' "$rc"; exit 2 ;;
    esac
    # In this shell: the answer is the rc and RS_WHY.
    rc=0; rs_ready "$slug" "$hd" "$n" "$project" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) ;;
      1) printf 'specialist\t%s' "${RS_WHY:-a specialist review is owed}"; exit 0 ;;
      3) [ -z "$RS_WHY" ] || echo "mr-red-unblock: $slug#$n: $RS_WHY" >&2 ;;
      *) printf 'specialist-unread\t%s' "${RS_WHY:-the plan could not be read}"; exit 2 ;;
    esac
    k=$(mc_ready_why_kind "$slug#$n" "$hd" 2>/dev/null)
    if [ -n "$k" ] && [[ $_MRU_PASS_KINDS != *" $k "* ]] && ! _mru_note_stale "$slug#$n" "$hd"; then
      t=""; declare -F mc_ready_why_last >/dev/null && t=$(mc_ready_why_last "$slug#$n" "$hd" 2>/dev/null)
      printf '%s\t%s' "$k" "${t:-the conductor holds this head ($k)}"; exit 0
    fi
    exit 1
  )
}

mru_requeue() {
  local slug="${1:-}" n="${2:-}" bh="${3:-}" project="${4:-}" pr st hd url q root t rc=0
  [[ $n =~ ^[0-9]+$ ]] && [ -n "$slug" ] || { echo bad-args; return 1; }
  [[ $bh =~ ^[0-9a-f]{40}$ ]] || { echo no-head; return 0; }
  declare -F gh_rest >/dev/null || { echo not-configured; return 1; }
  # a plain call into a file: inside $( ) its GH_REST_STATUS would be lost
  t=$(mktemp "${TMPDIR:-/tmp}/mru-requeue.XXXXXX") || { echo no-temp-file; return 1; }
  GH_REASON=record-miss:mr-red-requeue-head gh_rest GET "repos/$slug/pulls/$n" < /dev/null > "$t" || rc=$?
  pr=$(jq -c . "$t" 2>/dev/null); rm -f "$t"
  [ "$rc" = 0 ] || { echo "read-failed rc=$rc"; return 1; }
  st=$(jq -r 'if .merged_at != null then "merged" else (.state // "") end' <<<"$pr" 2>/dev/null)
  hd=$(jq -r '.head.sha // ""' <<<"$pr" 2>/dev/null); url=$(jq -r '.html_url // ""' <<<"$pr" 2>/dev/null)
  case "$st" in merged) echo merged-meanwhile; return 0 ;; closed) echo closed; return 0 ;; open) ;; *) echo "read-failed state=$st"; return 1 ;; esac
  [[ $hd =~ ^[0-9a-f]{40}$ ]] || { echo "read-failed head"; return 1; }
  [ "$hd" = "$bh" ] || { echo "head-moved ${bh:0:8}->${hd:0:8}"; return 0; }
  [ -n "$url" ] || url="https://github.com/$slug/pull/$n"
  rc=0; mru_dw_owned "$slug" "$n" "$hd" || rc=$?
  case "$rc" in 0) echo owned-by=dequeue-watch; return 0 ;; 1) ;; *) echo dequeue-watch-read-failed; return 1 ;; esac
  root="${HARNESS:-${H:-}}"
  [ -n "$root" ] || { echo not-configured; return 1; }
  (
    # shellcheck source=bin/lib/merge-conductor-lib.sh
    . "$root/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
    # shellcheck source=bin/lib/verdicts.sh
    declare -F vd_standing >/dev/null || . "$root/bin/lib/verdicts.sh" >/dev/null 2>&1
    for f in mc_requeue_mergify vd_standing vd_box_word; do declare -F "$f" >/dev/null || { echo "not-configured ($f)"; exit 1; }; done
    # the head-bound verdict: a standing row first, then the box row
    w=$(mru_verdict "$slug" "$n" "$hd"); r=$?
    case "$r" in 0) ;; 1) echo "$w"; exit 0 ;; *) echo "$w"; exit 1 ;; esac
    # The conductor's own requeue mark, when its lib has one: a head it
    # already requeued is its own, never a second requeue. The mark goes down
    # only after the requeue: a mark for a requeue that failed would make the
    # next try skip this head.
    if declare -F mc_requeued_mark >/dev/null && [ -n "$(mc_requeued_mark "$slug#$n" "$hd" 2>/dev/null)" ]; then echo owned-by=conductor; exit 0; fi
    w=$(mru_conductor_hold "$project" "$slug" "$n" "$url" "$hd"); r=$?
    case "$r" in 1) ;; 0) echo "conductor-hold ${w%%$'\t'*}"; exit 0 ;; *) echo "hold-unread ${w%%$'\t'*}"; exit 1 ;; esac
    o=$(mc_requeue_mergify "$slug" "$url" "$hd" 2>/dev/null); r=$?
    case "$r" in 0|3) declare -F mc_requeued_record >/dev/null && mc_requeued_record "$slug#$n" "$hd" >/dev/null 2>&1 ;; esac
    case "$r" in 0) echo requeued ;; 2) echo merged-meanwhile ;; 3) echo posted-no-ack ;; 4) echo needs-human-verdict ;; *) echo "failed rc=$r ${o:0:120}"; exit 1 ;; esac
  )
}
