#!/bin/bash
# tests/hold-author.bh-11957-test.sh — who may say a hold word (BH-11957, F116
# and F119). bin/lib/hold.sh read RESUME, ABANDON and a human-step done from any
# person who could comment, so a stranger could lift a maintainer's HOLD.
#
#   T   ticket thread (hold_classify): lift, done, abandon and human-fix need a
#       trusted author; HOLD and NEEDS-HUMAN stay open to every person
#   P   PR thread (hold_classify_thread): HOLD, RESUME and ABANDON need one
#   R   the permission read: once per ambiguous login, never for NONE; a failed
#       read trusts nobody here (and still blocks in bg_reviewer_can_write)
#   S   the suffix names an ignored lift on a held answer, never on a clear one
#   E   the production entry points hold_check and hold_check_thread, and the
#       three in-app adapters (tracker rows keep the old rule)
#   C   bin/lib/comment-trust.sh on its own: CT_JQ_DEF, ct_app_comment, the
#       ct_can_write answer table, the memo
#   F   hold.sh with no comment-trust.sh beside it: OWNER lifts, a stranger not
#   W   the stored record: a thread written by issue_record_put and read back by
#       issue_record_peek keeps each author's association and the slug, so both
#       readers answer as they do on GitHub's own rows
# No network: gh is a PATH stub that logs every call and exits 1 on a path with
# no fixture; curl fails the suite. Fixture times only.
# Run from anywhere: bash tests/hold-author.bh-11957-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
export HARNESS_TEST_SANDBOX=1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
export HARNESS_SELF_APPS="cromford cromford-builders"
unset BG_PERM_MEMO_DIR

# gh: $T/perm/<login> holds the permission word; no file = a failed read.
mkdir -p "$T/fakebin" "$T/perm"
export FXT="$T"
cat > "$T/fakebin/gh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$FXT/gh.log"
case "$*" in
  *"repos/o/r/collaborators/"*"/permission"*)
    l=$(printf '%s' "$*" | sed -E 's#.*/collaborators/([^/]+)/permission.*#\1#')
    [ -f "$FXT/perm/$l" ] || exit 1
    cat "$FXT/perm/$l" ;;
  *"repos/o/r/issues/7/comments"*) cat "$FXT/comments.json" ;;
  *"repos/o/r/issues/7"*) cat "$FXT/issue.json" ;;
  *) echo "unseeded: $*" >&2; exit 1 ;;
esac
SH
printf '#!/bin/bash\necho "$*" >> "%s/curl.log"\nexit 1\n' "$T" > "$T/fakebin/curl"
chmod +x "$T/fakebin/gh" "$T/fakebin/curl"
export PATH="$T/fakebin:$PATH"
printf 'write\n' > "$T/perm/fixture-private"
printf 'read\n'  > "$T/perm/fixture-reader"
: > "$T/perm/fixture-empty"
nperm() { if [ -f "$T/gh.log" ]; then grep -c '/permission' "$T/gh.log"; else echo 0; fi; }

# shellcheck source=bin/lib/hold.sh
. "$DIR/bin/lib/hold.sh" || { echo "FAIL: cannot source bin/lib/hold.sh"; exit 1; }

T1=2026-12-01T00:00:00Z; T2=2026-12-02T00:00:00Z; T3=2026-12-03T00:00:00Z
ISSUE='{"number":7,"state":"open","title":"BH-7: x","body":"## Scope","labels":[{"name":"ai-build"}]}'
# C <association|-> <login|-> <type> <at> <body> [extra json] — one REST comment.
C() {
  local x="${6:-}"
  jq -nc --arg a "$1" --arg l "$2" --arg t "$3" --arg at "$4" --arg b "$5" --argjson x "${x:-null}" '
    {id: 1, body: $b, created_at: $at, issue_url: "https://api.github.com/repos/o/r/issues/7",  # soak-ok: a URL as data; no call is made
     html_url: "https://github.com/o/r/issues/7#issuecomment-1",
     user: (if $l == "-" then null else {login: $l, type: $t} end)}
    + (if $a == "-" then {} else {author_association: $a} end) + ($x // {})'
}
L() { local IFS=,; printf '[%s]' "$*"; }
OWN_HOLD=$(C OWNER fixture-owner User $T1 "HOLD: wait")
TAB=$'\t'
# want <label> <rc> <exact output> <fn> <args...>
want() {
  local lab="$1" wrc="$2" w="$3" out rc; shift 3
  out=$("$@"); rc=$?
  [ "$rc" = "$wrc" ] && [ "$out" = "${w//|/$TAB}" ] && ok || bad "$lab: want rc $wrc [$w] got rc $rc [${out//$TAB/|}]"
}
tick() { hold_classify "$ISSUE" "$1"; }
pr()   { hold_classify_thread "$1"; }

# ── who may lift, on both readers ──────────────────────────────────────────
OURS='{"performed_via_github_app":{"slug":"cromford"}}'
for fn in tick pr; do
  lifts() { want "$fn $1 lifts" 0 "clear|lifted-by-comment $T2" "$fn" "$(L "$OWN_HOLD" "$2")"; }
  stays() { want "$fn $1 does not lift" 1 "held|hold:comment $T1 HOLD: wait (ignored RESUME by $2)" "$fn" "$(L "$OWN_HOLD" "$3")"; }
  lifts "OWNER RESUME"        "$(C OWNER fixture-owner User $T2 RESUME)"
  lifts "MEMBER RESUME"       "$(C MEMBER fixture-member User $T2 RESUME)"
  lifts "COLLABORATOR RESUME" "$(C COLLABORATOR fixture-collab User $T2 RESUME)"
  lifts "CONTRIBUTOR with write" "$(C CONTRIBUTOR fixture-private User $T2 RESUME)"
  lifts "absent association with write" "$(C - fixture-private User $T2 RESUME)"
  lifts "a person through our App" "$(C NONE fixture-owner User $T2 RESUME "$OURS")"
  lifts "a tracker row"       "$(jq -nc --arg at $T2 '{body:"RESUME", created_at:$at, user:{type:"User"}, trust:"tracker"}')"
  stays "NONE RESUME"         fixture-outsider "$(C NONE fixture-outsider User $T2 RESUME)"
  stays "FIRST_TIMER RESUME"  fixture-outsider "$(C FIRST_TIMER fixture-outsider User $T2 RESUME)"
  stays "FIRST_TIME_CONTRIBUTOR RESUME" fixture-outsider "$(C FIRST_TIME_CONTRIBUTOR fixture-outsider User $T2 RESUME)"
  stays "MANNEQUIN RESUME"    fixture-outsider "$(C MANNEQUIN fixture-outsider User $T2 RESUME)"
  stays "CONTRIBUTOR with read" fixture-reader "$(C CONTRIBUTOR fixture-reader User $T2 RESUME)"
  stays "absent association, failed read" fixture-gone "$(C - fixture-gone User $T2 RESUME)"
  stays "absent association, empty read" fixture-empty "$(C - fixture-empty User $T2 RESUME)"
  stays "a user named like our App" cromford "$(C NONE cromford User $T2 RESUME)"
  stays "a deleted author"    unknown "$(C - - User $T2 RESUME)"
  stays "a person through another App" fixture-outsider "$(C NONE fixture-outsider User $T2 RESUME '{"performed_via_github_app":{"slug":"some-app"}}')"
  stays "a GitHub row that carries trust" fixture-outsider "$(C NONE fixture-outsider User $T2 RESUME '{"trust":"tracker"}')"
  want "$fn a third-party bot does not lift" 1 "held|hold:comment $T1 HOLD: wait" "$fn" "$(L "$OWN_HOLD" "$(C MEMBER 'intercom[bot]' Bot $T2 RESUME)")"
  want "$fn an owner quoting RESUME does not lift" 1 "held|hold:comment $T1 HOLD: wait" "$fn" "$(L "$OWN_HOLD" "$(C OWNER fixture-owner User $T2 $'> RESUME\n\nNo, please wait.')")"
done

# ── T: the ticket thread's other words ─────────────────────────────────────
NH=$(C OWNER fixture-owner User $T1 "NEEDS-HUMAN: rotate the key")
want "T an outsider's done does not release" 1 "held|hold:waiting-on-human $T1 rotate the key (ignored HUMAN-STEP-DONE by fixture-outsider)" \
  tick "$(L "$NH" "$(C NONE fixture-outsider User $T2 'HUMAN-STEP-DONE: did it')")"
want "T an owner's done releases" 0 "clear|lifted-by-human-step $T2" tick "$(L "$NH" "$(C OWNER fixture-owner User $T2 'HUMAN-STEP-DONE: did it')")"
# Our App's own comment carries association NONE (live: comment 8158555568).
want "T our App's hg-done with association NONE releases" 0 "clear|lifted-by-human-step $T2" tick \
  "$(L "$NH" "$(C NONE 'cromford[bot]' Bot $T2 $'HUMAN-STEP-DONE: did it\n\n<!-- hg-done:g-12 -->')")"
want "T an outsider's ABANDON is not heard" 0 "clear|no-hold" tick "$(L "$(C NONE fixture-outsider User $T1 ABANDON)")"
want "T an owner's ABANDON is heard" 1 "held|abandon:comment $T1 ABANDON" tick "$(L "$(C OWNER fixture-owner User $T1 ABANDON)")"
want "T an owner quoting ABANDON does not abandon" 0 "clear|no-hold" tick "$(L "$(C OWNER fixture-owner User $T1 $'> ABANDON\nwhy?')")"
want "T sibling: an outsider's human-fix is not heard" 0 "clear|no-hold" tick "$(L "$(C NONE fixture-outsider User $T1 'Taken by: me')")"
want "T an owner's human-fix is heard" 1 "held|hold:human-fix $T1 Taken by: me" tick "$(L "$(C OWNER fixture-owner User $T1 'Taken by: me')")"
want "T an outsider's HOLD still holds a ticket" 1 "held|hold:comment $T1 HOLD: stop" tick "$(L "$(C NONE fixture-outsider User $T1 'HOLD: stop')")"
want "T an outsider's NEEDS-HUMAN still holds a ticket" 1 "held|hold:waiting-on-human $T1 look" tick "$(L "$(C NONE fixture-outsider User $T1 'NEEDS-HUMAN: look')")"
want "T an outsider's RESUME over an owner's ABANDON" 1 "held|abandon:comment $T1 ABANDON (ignored RESUME by fixture-outsider)" \
  tick "$(L "$(C OWNER fixture-owner User $T1 ABANDON)" "$(C NONE fixture-outsider User $T2 RESUME)")"
TITLED=$(jq -c '.title = "BH-7 (HOLD): x"' <<<"$ISSUE")
want "T a title hold names the ignored lift" 1 "held|hold:title BH-7 (HOLD): x (ignored RESUME by fixture-outsider)" \
  hold_classify "$TITLED" "$(L "$(C NONE fixture-outsider User $T1 RESUME)")"

# ── P: the PR thread's other words ─────────────────────────────────────────
want "P an outsider's HOLD does not hold a PR" 0 "clear|no-hold" pr "$(L "$(C NONE fixture-outsider User $T1 'HOLD: stop')")"
want "P an outsider's ABANDON does not abandon a PR" 0 "clear|no-hold" pr "$(L "$(C NONE fixture-outsider User $T1 ABANDON)")"
want "P CONTRIBUTOR with write: HOLD holds" 1 "held|hold:comment $T1 HOLD: stop" pr "$(L "$(C CONTRIBUTOR fixture-private User $T1 'HOLD: stop')")"
want "P CONTRIBUTOR with read: HOLD does not hold" 0 "clear|no-hold" pr "$(L "$(C CONTRIBUTOR fixture-reader User $T1 'HOLD: stop')")"
# A read that failed is not "a stranger": the PR is never clear (lead review 2026-12-30).
UNK='unreadable|cannot read if fixture-gone may stop this work'
for a in CONTRIBUTOR -; do
  want "P $a, failed read: HOLD" 2 "$UNK (hold:comment $T1 HOLD: stop)" pr "$(L "$(C $a fixture-gone User $T1 'HOLD: stop')")"
  want "P $a, failed read: ABANDON" 2 "$UNK (abandon:comment $T1 ABANDON)" pr "$(L "$(C $a fixture-gone User $T1 ABANDON)")"
done
want "P an empty read is a failed read" 2 "unreadable|cannot read if fixture-empty may stop this work (hold:comment $T1 HOLD: stop)" pr "$(L "$(C CONTRIBUTOR fixture-empty User $T1 'HOLD: stop')")"
want "P failed read, but an owner's newer RESUME decides" 0 "clear|lifted-by-comment $T2" pr "$(L "$(C CONTRIBUTOR fixture-gone User $T1 'HOLD: stop')" "$(C OWNER fixture-owner User $T2 RESUME)")"
want "P failed read of a HOLD newer than an owner's RESUME" 2 "$UNK (hold:comment $T3 HOLD: stop)" pr "$(L "$(C OWNER fixture-owner User $T2 RESUME)" "$(C CONTRIBUTOR fixture-gone User $T3 'HOLD: stop')")"
want "P failed read over an owner's HOLD stays held" 1 "held|hold:comment $T1 HOLD: wait" pr "$(L "$OWN_HOLD" "$(C CONTRIBUTOR fixture-gone User $T2 ABANDON)")"
want "P no slug: the read cannot be made" 2 "unreadable|cannot read if fixture-private may stop this work (hold:comment $T1 HOLD: stop)" \
  pr "$(jq -c 'map(del(.issue_url, .html_url))' <<<"$(L "$(C CONTRIBUTOR fixture-private User $T1 'HOLD: stop')")")"
want "T failed read: ABANDON on a ticket" 2 "$UNK (abandon:comment $T1 ABANDON)" tick "$(L "$(C CONTRIBUTOR fixture-gone User $T1 ABANDON)")"
want "T failed read: a human-fix on a ticket" 2 "$UNK (hold:human-fix $T1 Taken by: me)" tick "$(L "$(C CONTRIBUTOR fixture-gone User $T1 'Taken by: me')")"
want "P an owner's ABANDON does" 1 "held|abandon:comment $T1 ABANDON" pr "$(L "$(C OWNER fixture-owner User $T1 ABANDON)")"

# ── S: the suffix ──────────────────────────────────────────────────────────
for fn in tick pr; do
  want "S $fn a clear answer carries no suffix" 0 "clear|lifted-by-comment $T2" $fn \
    "$(L "$OWN_HOLD" "$(C OWNER fixture-owner User $T2 RESUME)" "$(C NONE fixture-outsider User $T3 RESUME)")"
  want "S $fn a lift older than the hold is not named" 1 "held|hold:comment $T2 HOLD: again" $fn \
    "$(L "$(C NONE fixture-outsider User $T1 RESUME)" "$(C OWNER fixture-owner User $T2 'HOLD: again')")"
done
want "S the word in the suffix is the word that was written" 1 "held|hold:comment $T1 HOLD: wait (ignored RELEASED by fixture-outsider)" \
  tick "$(L "$OWN_HOLD" "$(C NONE fixture-outsider User $T2 'Released. go')")"
want "S closed and label answers carry no suffix" 1 "held|closed" hold_classify "$(jq -c '.state="closed"' <<<"$ISSUE")" "$(L "$(C NONE fixture-outsider User $T1 RESUME)")"

# ── R: the permission read ─────────────────────────────────────────────────
many=$(jq -nc --argjson h "$OWN_HOLD" --argjson c "$(C CONTRIBUTOR fixture-private User $T2 RESUME)" '[$h] + [range(200) | $c]')
rm -f "$T/gh.log"; tick "$many" >/dev/null; eq "R one read for 200 comments by one login" "$(nperm)" 1
rm -f "$T/gh.log"; pr "$many" >/dev/null;   eq "R one read on a PR thread too" "$(nperm)" 1
rm -f "$T/gh.log"
tick "$(L "$OWN_HOLD" "$(C NONE fixture-outsider User $T2 RESUME)" "$(C OWNER fixture-owner User $T2 RESUME)" "$(C CONTRIBUTOR fixture-reader User $T3 'just a note')")" >/dev/null
eq "R 0 reads: NONE, OWNER, and an ambiguous author with no hold word" "$(nperm)" 0
rm -f "$T/gh.log"; tick "$(L "$(C CONTRIBUTOR fixture-reader User $T1 'HOLD: x')")" >/dev/null
eq "R 0 reads for a ticket HOLD, which needs no trust" "$(nperm)" 0
bare=$(jq -c 'map(del(.issue_url, .html_url))' <<<"$(L "$OWN_HOLD" "$(C - fixture-private User $T2 RESUME)")")
rm -f "$T/gh.log"
want "R no slug anywhere: not trusted" 1 "held|hold:comment $T1 HOLD: wait (ignored RESUME by fixture-private)" tick "$bare"
eq "R no slug: 0 reads" "$(nperm)" 0
want "R the slug from the third argument" 0 "clear|lifted-by-comment $T2" hold_classify "$ISSUE" "$bare" o/r
want "R the slug from the third argument, PR" 0 "clear|lifted-by-comment $T2" hold_classify_thread "$bare" o/r
want "R the slug from the issue's repository_url" 0 "clear|lifted-by-comment $T2" \
  hold_classify "$(jq -c '.repository_url="https://api.github.com/repos/o/r"' <<<"$ISSUE")" "$bare"  # soak-ok: a URL as data; no call is made
( . "$DIR/bin/lib/block-gate.sh" >/dev/null 2>&1; bg_reviewer_can_write o/r fixture-gone ) && ok \
  || bad "R bg_reviewer_can_write must keep its default: a failed read may block"
( . "$DIR/bin/lib/comment-trust.sh" 2>/dev/null && ct_can_write o/r fixture-gone ); [ $? = 2 ] && ok || bad "R ct_can_write: a failed read is rc 2"
( . "$DIR/bin/lib/comment-trust.sh" 2>/dev/null && ct_can_write o/r fixture-empty ); [ $? = 2 ] && ok || bad "R ct_can_write: an empty read is rc 2"

# ── E: the production entry points ─────────────────────────────────────────
printf '%s\n' "$ISSUE" > "$T/issue.json"
L "$OWN_HOLD" "$(C NONE fixture-outsider User $T2 RESUME)" > "$T/comments.json"
want "E hold_check: a stranger's RESUME leaves the HOLD" 1 "held|hold:comment $T1 HOLD: wait (ignored RESUME by fixture-outsider)" hold_check o/r 7
gh_rest() { cat "$T/comments.json"; }
want "E hold_check_thread: the same on a PR" 1 "held|hold:comment $T1 HOLD: wait (ignored RESUME by fixture-outsider)" hold_check_thread o/r 7
L "$(C CONTRIBUTOR fixture-gone User $T1 'HOLD: stop')" > "$T/comments.json"
want "E hold_check_thread: a HOLD whose author cannot be read" 2 "$UNK (hold:comment $T1 HOLD: stop)" hold_check_thread o/r 7
unset -f gh_rest
L "$OWN_HOLD" "$(C CONTRIBUTOR fixture-private User $T2 RESUME)" > "$T/comments.json"
want "E hold_check: a private member lifts" 0 "clear|lifted-by-comment $T2" hold_check o/r 7

# The adapters, each through its own function.
printf '%s' '{"title":"t","description":"d","comments":[{"id":"a","body":"HOLD: wait","createdAt":"'$T1'","author":{"name":"Ann"}},{"id":"b","body":"RESUME","createdAt":"'$T2'","author":{"name":"Ann"}}]}' > "$T/tk.json"
out=$( . "$DIR/bin/lib/inapp-deps/release.sh" >/dev/null 2>&1; inapp_deps_hold_check "$T/tk.json" "bot-self" )
eq "E inapp-deps/release.sh: a board RESUME lifts" "$out" clear
out=$( . "$DIR/bin/lib/ready-reoffer.sh" >/dev/null 2>&1; _rro_hold "$(jq -c '{self_actors:"bot-self", self_identities:"", doc:.}' "$T/tk.json")" )
eq "E ready-reoffer.sh: a board RESUME lifts" "$out" "clear${TAB}lifted-by-comment $T2"
out=$( . "$DIR/bin/lib/execute-empty.sh" >/dev/null 2>&1
  _ee_root() { printf '%s' "$DIR"; }; tracker_kind() { echo board; }; _ee_board_ctx() { return 0; }
  tracker_read() { jq -c '.body = .description' "$T/tk.json"; }
  _ee_lift_epoch fixture-project T-1 0 )
eq "E execute-empty.sh: a board RESUME is a lift" "$out" "$(date -u -d "$T2" +%s)"

# ── C: comment-trust.sh on its own ─────────────────────────────────────────
cat > "$T/c.sh" <<'SH'
. "$1/bin/lib/comment-trust.sh" || exit 9
j() { jq -nc --argjson c "$2" --argjson apps '["cromford"]' "$CT_JQ_DEF"' $c | '"$1"'($apps)'; }
echo "app=$(j ct_ours '{"author_association":"NONE","user":{"login":"cromford[bot]","type":"Bot"}}')"
echo "owner=$(j ct_trusted '{"author_association":"OWNER","user":{"login":"a","type":"User"}}')"
echo "none=$(j ct_trusted '{"author_association":"NONE","user":{"login":"a","type":"User"}}')"
echo "botmember=$(j ct_trusted '{"author_association":"MEMBER","user":{"login":"x[bot]","type":"Bot"}}')"
ct_app_comment '{"user":{"login":"cromford[bot]","type":"Bot"}}'; echo "shell-app=$?"
ct_app_comment '{"user":{"login":"cromford","type":"User"}}'; echo "shell-user=$?"
ct_app_comment 'not json'; echo "shell-junk=$?"
SH
eq "C the jq and shell forms" "$(bash "$T/c.sh" "$DIR" | tr '\n' ' ')" "app=true owner=true none=false botmember=false shell-app=0 shell-user=1 shell-junk=1 "
cw() { ( . "$DIR/bin/lib/comment-trust.sh" 2>/dev/null || exit 9; ct_can_write "$1" "$2" ); echo $?; }
for w in admin:0 maintain:0 write:0 triage:1 read:1 none:1 writer:1; do
  printf '%s\n' "${w%:*}" > "$T/perm/fixture-w"; eq "C permission ${w%:*}" "$(cw o/r fixture-w)" "${w#*:}"
done
rm -f "$T/gh.log"
for l in '' 'a/b' '../x' 'a b' 'x[bot]' "$(printf 'a%.0s' $(seq 40))"; do eq "C login '$l' is refused" "$(cw o/r "$l")" 1; done
eq "C a slug with a query is refused" "$(cw 'o/r?x=1' fixture-private)" 1
eq "C refused arguments make 0 calls" "$(nperm)" 0
export BG_PERM_MEMO_DIR="$T/memo"
rm -f "$T/gh.log"; cw o/r fixture-private >/dev/null; cw o/r fixture-private >/dev/null; cw o/r fixture-gone >/dev/null; cw o/r fixture-gone >/dev/null
eq "C the memo keeps an answer and never a failure" "$(nperm)" 3
unset BG_PERM_MEMO_DIR

# ── F: hold.sh alone ───────────────────────────────────────────────────────
mkdir -p "$T/alone"; cat "$DIR/bin/lib/hold.sh" > "$T/alone/hold.sh"
alone() { bash -c '. "$1"; hold_classify "$2" "$3"' _ "$T/alone/hold.sh" "$ISSUE" "$1"; }
want "F an OWNER still lifts" 0 "clear|lifted-by-comment $T2" alone "$(L "$OWN_HOLD" "$(C OWNER fixture-owner User $T2 RESUME)")"
want "F a stranger does not" 1 "held|hold:comment $T1 HOLD: wait (ignored RESUME by fixture-outsider)" alone "$(L "$OWN_HOLD" "$(C NONE fixture-outsider User $T2 RESUME)")"
want "F a tracker row still lifts" 0 "clear|lifted-by-comment $T2" alone "$(L "$OWN_HOLD" "$(jq -nc --arg at $T2 '{body:"RESUME", created_at:$at, user:{type:"User"}, trust:"tracker"}')")"
want "F a GitHub row that carries trust does not" 1 "held|hold:comment $T1 HOLD: wait (ignored RESUME by fixture-outsider)" alone "$(L "$OWN_HOLD" "$(C NONE fixture-outsider User $T2 RESUME '{"trust":"tracker"}')")"
want "F an ambiguous author does not" 1 "held|hold:comment $T1 HOLD: wait (ignored RESUME by fixture-private)" alone "$(L "$OWN_HOLD" "$(C CONTRIBUTOR fixture-private User $T2 RESUME)")"

# ── W: the stored record carries who wrote it ──────────────────────────────
# The jobs stub keeps the PUT body and answers the GET with the rows the worker
# makes of it (worker/jobs/test/issue-comment-association.bh-11957.test.js).
# shellcheck source=bin/lib/issue-record.sh
. "$DIR/bin/lib/issue-record.sh" || { echo "FAIL: cannot source bin/lib/issue-record.sh"; exit 1; }
export HARNESS="$T/irr"   # its log goes here
_jobs_req() {
  case "$1 $2" in
    "PUT /api/issue-records") printf '%s' "$3" > "$T/put.json"; echo '{"applied":true,"rev":1}' ;;
    "GET /api/issue-records?"*) jq -c '{why: null, row: {rev: 1, state: .issue.state, title: .issue.title, body: .issue.body, labels: ["ai-build"], gh_updated_at: "2026-12-03T00:00:00Z"},
        comments: [.comments[] | {comment_id: .id, author: .user.login, author_type: .user.type, gh_created_at: .created_at, gh_updated_at: .updated_at, body}
                   + (if .author_association then {author_association} else {} end)]}' "$T/put.json" ;;
    *) return 1 ;;
  esac
}
thread() { jq -nc --argjson i "$ISSUE" --argjson c "$1" '{issue: ($i + {updated_at: "2026-12-03T00:00:00Z"}), comments: [$c[] | . + {updated_at: .created_at}]}'; }
# stored <comments> — the comments after one write and one read of the record.
stored() {
  rm -f "$T/put.json"; thread "$1" > "$T/thread.json"
  issue_record_put o/r 7 0 "$T/thread.json" >/dev/null && issue_record_peek o/r 7 "$T/peek.json" >/dev/null \
    && jq -c .comments "$T/peek.json"
}
W=$(stored "$(L "$OWN_HOLD" "$(C NONE fixture-outsider User $T2 RESUME)" "$(C - fixture-old User $T3 note)")")
eq "W the associations after a write and a read; an unknown one is an absent key" \
  "$(jq -c '[.[] | if has("author_association") then .author_association else "absent" end]' <<<"$W" 2>/dev/null)" '["OWNER","NONE","absent"]'
want "W a stored stranger's RESUME does not lift" 1 "held|hold:comment $T1 HOLD: wait (ignored RESUME by fixture-outsider)" tick "$W"
want "W a stored OWNER HOLD holds a PR" 1 "held|hold:comment $T1 HOLD: wait (ignored RESUME by fixture-outsider)" pr "$W"
rm -f "$T/gh.log"; W=$(stored "$(L "$OWN_HOLD" "$(C OWNER fixture-owner User $T2 RESUME)")")
want "W a stored OWNER RESUME lifts" 0 "clear|lifted-by-comment $T2" tick "$W"
eq "W a stored association needs no permission read" "$(nperm)" 0
W=$(stored "$(L "$OWN_HOLD" "$(C - fixture-private User $T2 RESUME)")")
want "W a row from before the column: the permission read decides, with the record's own slug" 0 "clear|lifted-by-comment $T2" tick "$W"
eq "W that is one read" "$(nperm)" 1
# A record that does not know the author differs from GitHub's answer, so the
# shadow step writes the association back.
thread "$(L "$OWN_HOLD")" > "$T/known.json"; jq -c 'del(.comments[].author_association)' "$T/known.json" > "$T/unknown.json"
for f in irr_thread_norm irr_comments_norm; do
  [ -n "$("$f" "$T/known.json")" ] && [ "$("$f" "$T/known.json")" != "$("$f" "$T/unknown.json")" ] && ok || bad "W $f does not see a missing association"
done
unset -f _jobs_req

[ -f "$T/curl.log" ] && bad "a network call was made: $(cat "$T/curl.log")"
echo "hold-author.bh-11957: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
