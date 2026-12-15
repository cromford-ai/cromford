#!/bin/bash
# hub-load: installs bin/fleet-conf.sh and bin/jobs-client.sh into the scratch tree because the libs under test read fleet.conf column 4 and the tracker_adapter settings row through them; the logic under test is bin/lib/tracker-cmd.sh and the 3 command libs.
# tests/console-commands-tracker-test.sh — BH-11452 (slice C3 of #7923): the
# console's hold, unhold, comment and steer commands reach a Linear project
# through the tracker contract (bin/lib/tracker-cmd.sh), and a GitHub project
# keeps its exact gh calls.
#
#   C1  hold on CRO-7: label added, one comment, ledger row, no gh call
#   C2  hold again: already held, no write; `Hold` (case) is held; `on-hold` is not
#   C3  unhold: label removed, comment; unhold again: no write
#   C4  a rate limit on the issue read: rc 1, retry, 0 writes
#   C5  key rules (i:7, wrong prefix, wrong case, 07, 0) and a closed ticket
#   C6  comment command: one comment with the mc-command marker
#   C7  the same command again: no second comment
#   C8  steer ticket note: one comment with the steer-note marker, then none
#   C9  steer hold note on a held ticket: one note comment, then none
#   C10 the kind switch (tcmd_contract_kind) table
#   C11 bin/cmd-dispatch-issue.sh refuses a Linear or Jira project with
#       today's text, and still passes a GitHub project to its next check
#   C12 a GitHub project: thc_run hold sends main's gh argv and stdin bytes,
#       and no Linear request
#
# THE WORLD. A scratch harness $T/h built with scratch_install_closure from the
# 3 command libs, bin/fleet-conf.sh and bin/jobs-client.sh, a scratch
# fleet.conf, $T/h/env as the env dir, the stateful Linear stub
# (tests/lib/linear-stub.bh-7923.sh) plus its TrkRemoveLabel wrapper, and the
# stub's jobs worker for the settings rows. No network.
#   HARNESS_TEST_SANDBOX=1 bash tests/console-commands-tracker-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub.bh-7923.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub-unlabel.bh-11452.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "console-commands-tracker: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got [$2] want [$3]"; fi; }
has() { case "$2" in *"$3"*) ok ;; *) bad "$1: [$2] does not hold [$3]" ;; esac; }

LKEY=lin-api-fixture-sentinel-11452
FIX="$DIR/tests/fixtures/linear-stub.bh-11452"
mkdir -p "$T/h/env" "$T/h/logs" "$T/ghs"
for s in bin/lib/ticket-hold-cmd.sh bin/lib/issue-comment-cmd.sh bin/lib/steer-deliver.sh bin/cmd-dispatch-issue.sh bin/fleet-conf.sh bin/jobs-client.sh; do
  scratch_install_closure "$s" "$T/h" >/dev/null || { echo "could not install $s"; exit 1; }
done
export HARNESS="$T/h" HARNESS_ENV_DIR="$T/h/env" TRK_LINEAR_API=https://linear.example/graphql LS_KEY_EXPECT="$LKEY"
unset TRK_DRY REGISTRY_SOURCE 2>/dev/null || true
# columns: project repo prod board_prefix offset box
cat > "$T/fleet.conf" <<'EOF'
linproj   acme/lin-repo   - -          0 box-a
jiraproj  acme/jira-repo  - -          0 box-a
ghproj    acme/gh-repo    - -          0 box-a
norow     acme/norow-repo - -          0 box-a
ghrow     acme/ghrow-repo - -          0 box-a
boardlin  acme/board-repo - /api/board 0 box-a
boardrow  acme/brow-repo  - -          0 box-a
EOF
export FLEET_CONF="$T/fleet.conf"
printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LKEY" > "$T/h/env/linproj.env"
l7923_setup "$T" "$FIX" || { echo "stub setup failed"; exit 1; }
l11452_unlabel_setup "$T" || { echo "unlabel wrapper setup failed"; exit 1; }
l7923_set tracker_adapter.linproj linear
l7923_set tracker_adapter.jiraproj jira
l7923_set tracker_adapter.ghrow github-issues
l7923_set tracker_adapter.boardlin linear
l7923_set tracker_adapter.boardrow board

# The libs, from the scratch tree (their closure carries the tracker seam).
cmp -s "$DIR/bin/lib/tracker-cmd.sh" "$T/h/bin/lib/tracker-cmd.sh" && ok || bad "C0 the closure did not carry bin/lib/tracker-cmd.sh"
. "$T/h/bin/lib/ticket-hold-cmd.sh" || { echo "ticket-hold-cmd.sh did not load"; exit 1; }
. "$T/h/bin/lib/issue-comment-cmd.sh" || { echo "issue-comment-cmd.sh did not load"; exit 1; }
. "$T/h/bin/lib/steer-deliver.sh" || { echo "steer-deliver.sh did not load"; exit 1; }
for fn in tcmd_contract_kind tcmd_key tcmd_hold tcmd_comment_cmd tcmd_steer_one; do
  declare -F "$fn" >/dev/null 2>&1 && ok || bad "C0 $fn is not defined (bin/lib/tracker-cmd.sh not loaded through the libs' closure)"
done
# Stubs for what the hub's shell gives the libs.
job_ledger_put() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$T/ledger"; }
gh_auth_for() { return 0; }
gh_auth_reset() { :; }
hold_check() { printf 'held\thold label on #%s\n' "$2"; }

fresh() { # fresh — the fixture store, no requests, no arms, no ledger rows
  cp "$FIX/issues.json" "$LS_STATE/issues.json"
  rm -f "$LS_STATE/reqs" "$LS_STATE/authbad" "$LS_STATE"/arm-* "$LS_STATE/gh.log" "$T/ledger"
}
labels_of() { l7923_issue "$1" | jq -c '.labels'; }
comments_of() { l7923_issue "$1" | jq -r '[.comments[].body] | length'; }
set_labels() { # set_labels <identifier> <json list>
  jq -c --arg k "$1" --argjson l "$2" 'map(if .identifier == $k then .labels = $l else . end)' \
    "$LS_STATE/issues.json" > "$LS_STATE/i.tmp" && mv "$LS_STATE/i.tmp" "$LS_STATE/issues.json"
}
OUT=""; RC=0
hold() { OUT=$(thc_run "$1" linproj "$2" 2>/dev/null); RC=$?; }

# ---- C1 hold ----------------------------------------------------------------------
fresh
hold hold '{"ticket":"CRO-7","reason":"waiting on the client","actor":"operator"}'
eq "C1 rc" "$RC" 0
eq "C1 line" "$OUT" "held CRO-7 (label added)"
eq "C1 TrkAddLabel" "$(l7923_count TrkAddLabel)" 1
eq "C1 TrkComment" "$(l7923_count TrkComment)" 1
has "C1 stored labels" "$(labels_of CRO-7)" '"hold"'
has "C1 comment text" "$(l7923_issue CRO-7 | jq -r '.comments[0].body')" "Held from Mission Control by operator: waiting on the client. The \`hold\` label"
eq "C1 ledger" "$(cat "$T/ledger" 2>/dev/null)" "$(printf 'ticket_hold\tlinproj#CRO-7\theld')"
eq "C1 gh calls" "$(l7923_gh_calls)" 0
eq "C1 auth" "$(cat "$LS_STATE/authbad" 2>/dev/null)" ""

# ---- C2 hold again; case and partial-match near misses ---------------------------------
rm -f "$LS_STATE/reqs" "$T/ledger"
hold hold '{"ticket":"CRO-7","reason":"again","actor":"operator"}'
eq "C2 rc" "$RC" 0
eq "C2 line" "$OUT" "already held CRO-7 (label was on)"
eq "C2 no TrkAddLabel" "$(l7923_count TrkAddLabel)" 0
eq "C2 no TrkComment" "$(l7923_count TrkComment)" 0
eq "C2 ledger" "$(cut -f3 "$T/ledger" 2>/dev/null)" held
fresh; set_labels CRO-7 '["Hold"]'
hold hold '{"ticket":"CRO-7","reason":"case","actor":"operator"}'
eq "C2 Hold (case) is held" "$OUT" "already held CRO-7 (label was on)"
eq "C2 Hold no TrkAddLabel" "$(l7923_count TrkAddLabel)" 0
for near in on-hold holder; do
  fresh; set_labels CRO-7 "[\"$near\"]"
  hold hold '{"ticket":"CRO-7","reason":"near","actor":"operator"}'
  eq "C2 $near is not held" "$OUT" "held CRO-7 (label added)"
  eq "C2 $near TrkAddLabel" "$(l7923_count TrkAddLabel)" 1
done

# ---- C3 unhold ----------------------------------------------------------------------
fresh; set_labels CRO-7 '["ai-build","hold"]'
hold unhold '{"ticket":"CRO-7","reason":"client answered","actor":"operator"}'
eq "C3 rc" "$RC" 0
eq "C3 line" "$OUT" "hold lifted on CRO-7"
eq "C3 TrkRemoveLabel" "$(l7923_count TrkRemoveLabel)" 1
eq "C3 label gone" "$(labels_of CRO-7)" '["ai-build"]'
eq "C3 comment" "$(l7923_issue CRO-7 | jq -r '.comments[0].body')" "Hold lifted from Mission Control by operator: client answered."
eq "C3 ledger" "$(cat "$T/ledger" 2>/dev/null)" "$(printf 'ticket_hold\tlinproj#CRO-7\tclear')"
rm -f "$LS_STATE/reqs"
hold unhold '{"ticket":"CRO-7","reason":"again","actor":"operator"}'
eq "C3 again rc" "$RC" 0
eq "C3 again line" "$OUT" "hold label was not on CRO-7; not held"
eq "C3 again no TrkRemoveLabel" "$(l7923_count TrkRemoveLabel)" 0
eq "C3 again no TrkComment" "$(l7923_count TrkComment)" 0
eq "C3 gh calls" "$(l7923_gh_calls)" 0

# ---- C4 rate limit ---------------------------------------------------------------------
fresh; l7923_arm ratelimit TrkIssue
hold hold '{"ticket":"CRO-7","reason":"x","actor":"operator"}'
eq "C4 rc" "$RC" 1
has "C4 line says retry" "$OUT" "retry"
eq "C4 no TrkAddLabel" "$(l7923_count TrkAddLabel)" 0
eq "C4 no TrkComment" "$(l7923_count TrkComment)" 0
eq "C4 no ledger row" "$(cat "$T/ledger" 2>/dev/null)" ""
eq "C4 label not on" "$(labels_of CRO-7)" '["ai-build"]'
l7923_disarm

# ---- C5 key rules and a closed ticket ----------------------------------------------------
fresh
hold hold '{"issue":7,"reason":"by number","actor":"operator"}'
eq "C5 i:7 line" "$OUT" "held CRO-7 (label added)"
for t in ABC-7 cro-7 CRO-07 CRO-0 CRO-7x; do
  fresh
  hold hold "{\"ticket\":\"$t\",\"reason\":\"x\",\"actor\":\"operator\"}"
  eq "C5 t:$t rc" "$RC" 3
  has "C5 t:$t refused" "$OUT" "refused:"
  eq "C5 t:$t no Linear request" "$(l7923_count)" 0
done
for t in t:CRO-7 i:7 7; do
  tcmd_key linproj "$t"; eq "C5 tcmd_key $t rc" "$?" 0; eq "C5 tcmd_key $t" "$TCMD_KEY" CRO-7
done
for t in t:ABC-7 t:cro-7 t:CRO-07 t:CRO-0 t:CRO-7x i:0 i:x x; do
  tcmd_key linproj "$t"; eq "C5 tcmd_key $t refused" "$?" 3
done
fresh
hold hold '{"ticket":"CRO-8","reason":"x","actor":"operator"}'
eq "C5 closed rc" "$RC" 3
eq "C5 closed line" "$OUT" "refused: CRO-8 is closed"
eq "C5 closed no write" "$(( $(l7923_count TrkAddLabel) + $(l7923_count TrkComment) ))" 0

# ---- C6 / C7 comment command -----------------------------------------------------------
fresh
OUT=$(icc_run linproj '{"issue":7,"body":"Please check the totals.","actor":"operator"}' 41 2>/dev/null); RC=$?
eq "C6 rc" "$RC" 0
eq "C6 line" "$OUT" "commented on CRO-7 (command 41)"
eq "C6 stored comment" "$(l7923_issue CRO-7 | jq -r '.comments[0].body')" "Please check the totals.

<!-- mc-command:41 -->"
eq "C6 TrkComment" "$(l7923_count TrkComment)" 1
OUT=$(icc_run linproj '{"issue":7,"body":"Please check the totals.","actor":"operator"}' 41 2>/dev/null); RC=$?
eq "C7 rc" "$RC" 0
eq "C7 line" "$OUT" "comment already posted on CRO-7 (command 41)"
eq "C7 TrkComment unchanged" "$(l7923_count TrkComment)" 1
eq "C7 one comment" "$(comments_of CRO-7)" 1
l7923_arm ratelimit TrkIssue
OUT=$(icc_run linproj '{"issue":7,"body":"Other.","actor":"operator"}' 42 2>/dev/null); RC=$?
eq "C7 failed read rc" "$RC" 1
eq "C7 failed read line" "$OUT" "comment not posted: comments read failed on CRO-7; retry"
eq "C7 failed read posts nothing" "$(comments_of CRO-7)" 1
l7923_disarm
eq "C6/C7 gh calls" "$(l7923_gh_calls)" 0

# ---- C8 steer ticket note ----------------------------------------------------------------
fresh
note8='{"id":51,"project":"linproj","ticket":"CRO-7","mode":"ticket","text":"Use the March numbers.","actor":"operator"}'
OUT=$(_sd_one "$note8" 2>/dev/null); RC=$?
eq "C8 rc" "$RC" 0
eq "C8 line" "$OUT" "comment posted on CRO-7"
eq "C8 stored" "$(l7923_issue CRO-7 | jq -r '.comments[0].body')" "Note from operator, sent from Mission Control:

Use the March numbers.

<!-- steer-note:51 -->"
OUT=$(_sd_one "$note8" 2>/dev/null); RC=$?
eq "C8 again rc" "$RC" 0
eq "C8 again line" "$OUT" "comment already on CRO-7"
eq "C8 again one comment" "$(comments_of CRO-7)" 1
OUT=$(_sd_one '{"id":52,"project":"linproj","ticket":"ABC-7","mode":"ticket","text":"x","actor":"operator"}' 2>/dev/null); RC=$?
eq "C8 wrong prefix rc" "$RC" 1
has "C8 wrong prefix refused" "$OUT" "refused:"
eq "C8 gh calls" "$(l7923_gh_calls)" 0

# ---- C9 steer hold note on a held ticket ------------------------------------------------------
fresh; set_labels CRO-7 '["hold"]'
note9='{"id":61,"project":"linproj","ticket":"CRO-7","mode":"hold","text":"Stop after the plan.","actor":"operator"}'
OUT=$(_sd_one "$note9" 2>/dev/null); RC=$?
eq "C9 rc" "$RC" 0
eq "C9 line" "$OUT" "already held CRO-7 (label was on)"
eq "C9 no TrkAddLabel" "$(l7923_count TrkAddLabel)" 0
eq "C9 one note" "$(comments_of CRO-7)" 1
has "C9 note text" "$(l7923_issue CRO-7 | jq -r '.comments[0].body')" "Note from operator while this ticket is held, sent from Mission Control:

Stop after the plan.

<!-- steer-note:61 -->"
OUT=$(_sd_one "$note9" 2>/dev/null); RC=$?
eq "C9 again rc" "$RC" 0
has "C9 again line" "$OUT" "the note was already on CRO-7"
eq "C9 again one note" "$(comments_of CRO-7)" 1
fresh
OUT=$(_sd_one '{"id":62,"project":"linproj","ticket":"CRO-7","mode":"hold","text":"Hold it.","actor":"operator"}' 2>/dev/null); RC=$?
eq "C9 fresh hold rc" "$RC" 0
eq "C9 fresh hold line" "$OUT" "held CRO-7 (label added)"
eq "C9 fresh hold one comment" "$(comments_of CRO-7)" 1
eq "C9 gh calls" "$(l7923_gh_calls)" 0

# ---- C10 the kind switch --------------------------------------------------------------------
kind_case() { # kind_case <label> <project> <want rc> <want kind> [env…]
  local label="$1" p="$2" wrc="$3" wk="$4" r k; shift 4
  # shellcheck disable=SC2030,SC2031 # each case runs in its own subshell on purpose
  r=$( "$@" bash -c '. "$1/bin/lib/tracker-cmd.sh"; tcmd_contract_kind "$2"; echo "$? ${TCMD_KIND:-none}"' _ "$T/h" "$p" 2>/dev/null )
  k="${r#* }"; r="${r%% *}"
  eq "C10 $label rc" "$r" "$wrc"; eq "C10 $label kind" "$k" "$wk"
}
fresh
kind_case "linear row" linproj 0 linear env
kind_case "jira row" jiraproj 0 jira env
kind_case "no row" norow 1 none env
kind_case "github-issues row" ghrow 1 none env
kind_case "board prefix + linear row" boardlin 1 none env
kind_case "board row" boardrow 1 none env
kind_case "worker down, linear row" linproj 1 none env JOBS_URL=https://down.example
kind_case "not in fleet.conf" nosuch 1 none env
eq "C10 no Linear request" "$(l7923_count)" 0
OUT=$(thc_run hold boardlin '{"ticket":"CRO-7","reason":"x","actor":"operator"}' 2>/dev/null); RC=$?
eq "C10 board project refused rc" "$RC" 3
eq "C10 board project refused line" "$OUT" "refused: boardlin is not a GitHub-issues board"
eq "C10 board project no Linear request" "$(l7923_count)" 0

# ---- C11 bin/cmd-dispatch-issue.sh stays GitHub-only ------------------------------------------
cmp -s "$DIR/bin/lib/tracker.sh" "$T/h/bin/lib/tracker.sh" && ok || bad "C11 the closure of bin/cmd-dispatch-issue.sh did not carry bin/lib/tracker.sh"
for p in linproj jiraproj; do
  fresh
  OUT=$("$T/h/bin/cmd-dispatch-issue.sh" "$p" '{"issue":7}' c11 2>/dev/null); RC=$?
  eq "C11 $p rc" "$RC" 3
  eq "C11 $p result" "$(jq -r '.result' <<<"$OUT" 2>/dev/null)" refused
  eq "C11 $p reason" "$(jq -r '.reason' <<<"$OUT" 2>/dev/null)" "$p is not a GitHub-issues board"
  eq "C11 $p no Linear request" "$(l7923_count)" 0
  eq "C11 $p no gh call" "$(l7923_gh_calls)" 0
done
# The near miss: a github-issues row passes the board check to the pool flag.
OUT=$("$T/h/bin/cmd-dispatch-issue.sh" ghrow '{"issue":7}' c11 2>/dev/null); RC=$?
eq "C11 ghrow rc" "$RC" 3
eq "C11 ghrow reason" "$(jq -r '.reason' <<<"$OUT" 2>/dev/null)" "pool not enabled for ghrow (no flags/fly-pool-ghrow)"
OUT=$("$T/h/bin/cmd-dispatch-issue.sh" boardlin '{"issue":7}' c11 2>/dev/null); RC=$?
eq "C11 board prefix refused rc" "$RC" 3
eq "C11 board prefix refused reason" "$(jq -r '.reason' <<<"$OUT" 2>/dev/null)" "boardlin is not a GitHub-issues board"

# ---- C12 a GitHub project keeps main's exact gh calls ---------------------------------------------
fresh
cat > "$T/ghs/gh" <<'SH'
#!/bin/bash
{ printf 'ARGV'; printf ' %s' "$@"; printf '\n'; } >> "$GHS_LOG"
case " $* " in *" --input - "*) printf 'STDIN %s\n' "$(cat)" >> "$GHS_LOG" ;; esac
case "$*" in
  "api repos/acme/gh-repo/issues/12") echo '{"number":12,"state":"open","labels":[]}' ;;
  *) echo '{}' ;;
esac
SH
chmod +x "$T/ghs/gh"
export GHS_LOG="$T/ghs/log"; : > "$GHS_LOG"
OUT=$(PATH="$T/ghs:$PATH" GH_TOKEN=ghs_fixture thc_run hold ghproj '{"issue":12,"reason":"waiting","actor":"operator"}' 2>/dev/null); RC=$?
eq "C12 rc" "$RC" 0
eq "C12 line" "$OUT" "held #12 (label added)"
want12=$(cat <<'EOF'
ARGV api repos/acme/gh-repo/issues/12
ARGV api -X POST repos/acme/gh-repo/issues/12/labels --input -
STDIN {"labels":["hold"]}
ARGV api -X POST repos/acme/gh-repo/issues/12/comments --input -
EOF
)
eq "C12 gh argv and label stdin" "$(head -n 4 "$GHS_LOG")" "$want12"
eq "C12 comment stdin" "$(sed -n 5p "$GHS_LOG")" "STDIN $(jq -nc --arg b 'Held from Mission Control by operator: waiting. The `hold` label stops every build, rebuild and requeue of this ticket. Remove the label, or UNHOLD it from the console, to lift it.' '{body:$b}')"
eq "C12 gh lines" "$(grep -c . "$GHS_LOG")" 5
eq "C12 no Linear request" "$(l7923_count)" 0
eq "C12 ledger" "$(cat "$T/ledger" 2>/dev/null)" "$(printf 'ticket_hold\tghproj#12\theld')"

# ---- no key in any output or file the run wrote -------------------------------------------
if grep -rqF -- "$LKEY" "$T/h/logs" "$T/ledger" "$GHS_LOG" "$LS_STATE/reqs" 2>/dev/null; then bad "X1 the Linear key reached a log"; else ok; fi

echo "console-commands-tracker: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
