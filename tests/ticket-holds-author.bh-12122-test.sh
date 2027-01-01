#!/bin/bash
# tests/ticket-holds-author.bh-12122-test.sh — BH-12122: a HOLD or RESUME
# comment is a ticket_holds row only when its author may write to the repo.
# Before, any person's word was a row. The ticket-holds wake class
# (bin/lib/wake-class-ticket-holds.sh) is driven over real curl against the REAL
# jobs worker (tests/lib/ticket-edges.bh-6977.mjs).
#
#   R1 OWNER, MEMBER, COLLABORATOR (and lower-case `owner`): HOLD and RESUME rows
#   R2 NONE, FIRST_TIMER, FIRST_TIME_CONTRIBUTOR, MANNEQUIN, a user named like our
#      App, a MEMBER bot and an OWNER's "Do NOT RESUME this yet": no row, no
#      permission read, no log line
#   R3 CONTRIBUTOR or an absent association: write is a row, read is none; two
#      words from one login are one permission read
#   R4 a failed or empty permission read: no row for that author, one
#      ticket-edges.log line, nothing on stdout, a trusted row beside it is
#      written; readable on the next wake: the row is written
#   R5 an owner's HOLD, then an outsider's RESUME: both readers of the table
#      still answer hold
#   R6 the function alone: the repo comes from the rows' URLs with no argument;
#      with no repo at all nobody is asked and no row is made; a thread above
#      the argv limit is read
# No network: gh is a PATH stub that fails on an unseeded permission path.
# Fixture times only. Run from anywhere (exit 0 = pass).
# hub-load: bin/jobs-client.sh is the client the wake class posts its rows with
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SRV="$DIR/tests/lib/ticket-edges.bh-6977.mjs"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  || { echo "SKIP: node, jq or curl missing"; exit 0; }

H="$T/h"
mkdir -p "$H/bin" "$H/logs" "$H/state" "$H/env" "$H/flags"
for L in bin/jobs-client.sh bin/lib/ticket-edges.sh bin/lib/wake-class-ticket-holds.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $L"
done
export HARNESS="$H" HARNESS_SECRET=fixture-harness-secret HARNESS_SELF_APPS="cromford"
export JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0
unset BG_PERM_MEMO_DIR GH_TOKEN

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
  *) echo "unseeded: $*" >&2; exit 1 ;;
esac
SH
chmod +x "$T/fakebin/gh"
export PATH="$T/fakebin:$PATH"
printf 'write\n' > "$T/perm/fixture-private"
printf 'write\n' > "$T/perm/fixture-old"
printf 'read\n'  > "$T/perm/fixture-reader"
: > "$T/perm/fixture-empty"
: > "$T/gh.log"

: > "$T/srv.log"; : > "$T/srv.port"
node "$SRV" "$T/srv.log" > "$T/srv.port" 2> "$T/srv.err" &
SPID=$!
for _ in $(seq 1 200); do [ -s "$T/srv.port" ] && break; kill -0 "$SPID" 2>/dev/null || break; sleep 0.05; done # soak-ok: a bounded poll for the port file
PORT=$(head -1 "$T/srv.port")
if [ -z "$PORT" ]; then
  wait "$SPID"; [ "$?" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
  echo "setup: worker did not start: $(cat "$T/srv.err")"; exit 1
fi
export JOBS_URL="http://127.0.0.1:$PORT"
trap 'kill "$SPID" 2>/dev/null' EXIT

T1=2026-12-01T00:00:00Z; T2=2026-12-02T00:00:00Z
# C <id> <association|-> <login> <type> <at> <body> — one REST comment.
C() {
  jq -nc --argjson id "$1" --arg a "$2" --arg l "$3" --arg t "$4" --arg at "$5" --arg b "$6" '
    {id: $id, body: $b, created_at: $at, user: {login: $l, type: $t}}
    + (if $a == "-" then {} else {author_association: $a} end)'
}
L() { local IFS=,; printf '[%s]' "$*"; }
LOGF="$H/logs/ticket-edges.log"
# wake <issue> <comments-json> — one drain over that thread; stdout to $T/wake.out.
wake() {
  printf '%s' "$2" > "$T/thread-$1.json"; : > "$LOGF"; : > "$T/gh.log"
  ( . "$H/bin/jobs-client.sh"; . "$H/bin/lib/wake-class-ticket-holds.sh"
    say() { printf '%s\n' "$*" >> "$T/say.log"; }
    gh_rest_issue_comments() { cat "$T/thread-$2.json"; }
    wc_ticket_holds_row proj issue "$1" issue_comment.created o/r 1
    wc_ticket_holds_dispatch ) > "$T/wake.out" 2>&1
}
# rows <issue> — "<state>:<login>:<comment id>" per row, by comment id.
rows() { curl -sS "$JOBS_URL/__rows?table=ticket_holds" | jq -r --arg t "$1" '[.[] | select(.ticket == $t)] | sort_by(.comment_id) | map("\(.state):\(.by):\(.comment_id)") | join(" ")'; }
api() { curl -sS "$JOBS_URL$1" -H "authorization: Bearer $HARNESS_SECRET"; }
nperm() { grep -c '/permission' "$T/gh.log"; }

# ══ R1 ════════════════════════════════════════════════════════════════════════
n=10
for a in OWNER MEMBER COLLABORATOR owner; do
  n=$((n + 1))
  wake $n "$(L "$(C ${n}1 "$a" fixture-maintainer User $T1 'HOLD: wait')" "$(C ${n}2 "$a" fixture-maintainer User $T2 RESUME)")"
  eq "R1 $a" "$(rows $n)" "hold:fixture-maintainer:${n}1 resume:fixture-maintainer:${n}2"
  eq "R1 $a: no permission read" "$(nperm)" 0
done

# ══ R2 ════════════════════════════════════════════════════════════════════════
for a in NONE FIRST_TIMER FIRST_TIME_CONTRIBUTOR MANNEQUIN; do
  n=$((n + 1))
  wake $n "$(L "$(C ${n}1 "$a" fixture-outsider User $T1 'HOLD: wait')" "$(C ${n}2 "$a" fixture-outsider User $T2 RESUME)")"
  eq "R2 $a" "$(rows $n)" ""
  eq "R2 $a: no permission read" "$(nperm)" 0
  eq "R2 $a: no log line" "$(wc -l < "$LOGF" | tr -d ' ')" 0
done
wake 20 "$(L "$(C 201 NONE cromford User $T1 RESUME)" "$(C 202 MEMBER 'relay[bot]' Bot $T1 'HOLD: x')" "$(C 203 OWNER fixture-maintainer User $T2 'Do NOT RESUME this yet')")"
eq "R2 our App's name, a bot, a negated word" "$(rows 20)" ""
eq "R2 our App's name: no permission read" "$(nperm)" 0

# ══ R3 ════════════════════════════════════════════════════════════════════════
wake 21 "$(L "$(C 211 CONTRIBUTOR fixture-private User $T1 'HOLD: wait')" "$(C 212 CONTRIBUTOR fixture-private User $T2 RESUME)" \
  "$(C 213 - fixture-old User $T2 RESUME)" "$(C 214 CONTRIBUTOR fixture-reader User $T2 RESUME)")"
eq "R3 write is a row, read is none" "$(rows 21)" "hold:fixture-private:211 resume:fixture-private:212 resume:fixture-old:213"
eq "R3 one read per login" "$(nperm)" 3
eq "R3 no log line" "$(wc -l < "$LOGF" | tr -d ' ')" 0

# ══ R4 ════════════════════════════════════════════════════════════════════════
TH22=$(L "$(C 221 OWNER fixture-maintainer User $T1 'HOLD: wait')" "$(C 222 CONTRIBUTOR fixture-gone User $T2 RESUME)" "$(C 223 - fixture-empty User $T2 RESUME)")
wake 22 "$TH22"
eq "R4 only the trusted row" "$(rows 22)" "hold:fixture-maintainer:221"
eq "R4 one log line" "$(wc -l < "$LOGF" | tr -d ' ')" 1
eq "R4 it names the ticket and both logins" "$(grep -F 'o/r#22' "$LOGF" | grep -F fixture-gone | grep -cF fixture-empty)" 1
eq "R4 nothing on stdout" "$(wc -c < "$T/wake.out" | tr -d ' ')" 0
OUT=$( . "$H/bin/lib/ticket-edges.sh"; te_holds_from_comments o/r 22 <<<"$TH22" 2>&1 )
eq "R4 the function prints rows only" "$OUT" $'hold\tfixture-maintainer\t'"$T1"$'\t221'
printf 'write\n' > "$T/perm/fixture-gone"
wake 22 "$TH22"
eq "R4 readable on the next wake" "$(rows 22)" "hold:fixture-maintainer:221 resume:fixture-gone:222"
rm -f "$T/perm/fixture-gone"

# ══ R5 ════════════════════════════════════════════════════════════════════════
wake 23 "$(L "$(C 231 OWNER fixture-maintainer User $T1 'HOLD: wait')" "$(C 232 NONE fixture-outsider User $T2 RESUME)")"
eq "R5 GET /api/ticket-holds: the newest row" "$(api '/api/ticket-holds?project=proj&ticket=23' | jq -r '.holds[0].state')" hold
eq "R5 GET /api/scheduler/holds" "$(api '/api/scheduler/holds?project=proj' | jq -r '.holds[] | select(.ticket == "23") | .state')" hold

# ══ R6 ════════════════════════════════════════════════════════════════════════
te() { ( . "$H/bin/lib/ticket-edges.sh"; te_holds_from_comments "${@:2}" <<<"$1" ); }
ONE=$(L "$(C 241 CONTRIBUTOR fixture-private User $T1 RESUME)")
URLD=$(jq -c '.[0].issue_url = "https://api.github.com/repos/o/r/issues/24"' <<<"$ONE") # soak-ok: a URL as data; no call is made
eq "R6 the repo from a row's URL" "$(te "$URLD" | cut -f1,4)" $'resume\t241'
: > "$LOGF"
eq "R6 no repo at all: no row" "$(te "$ONE")" ""
eq "R6 no repo at all: one line" "$(grep -c fixture-private "$LOGF")" 1
PAD=$(printf '%0200000d' 0)
BIG=$(C 242 OWNER fixture-maintainer User $T1 'HOLD: wait')
BIG="[${BIG%\}},\"pad\":\"$PAD\"}]"
eq "R6 a thread above the argv limit" "$(te "$BIG" o/r 24 | cut -f1,4)" $'hold\t242'

echo "ticket-holds-author: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
