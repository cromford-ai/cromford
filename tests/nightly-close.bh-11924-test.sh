#!/bin/bash
# tests/nightly-close.bh-11924-test.sh — BH-11924: a green night closes the
# nightly ticket of that suite; the next red night opens the same one again.
#
# Drives the real bin/nightly-close.sh and bin/nightly-ticket.sh against the
# shared fake gh (tests/lib/nightly-gh-patch.bh-11924.sh through NT_GH), the
# real bin/test-trace-safety.sh --gate for the skip line, and the real
# bin/ci-plan-settings.sh for the switch. 0 network calls.
#   N1  A green, B absent: only A closes, with the run URL
#   N2  red, absent and unfinished suites close nothing
#   N3  a skipped suite closes nothing (T3: the whole rule table, a log the
#       real gate wrote)
#   N4  a marker under another title is not closed
#   N5  a ticket on page 2 of the open list is found
#   N6  a red night after N1 reopens the same number as the App, 0 creates; a
#       ticket that a person closed gives 1 create
#   N7  a refused close: exit 1, no success line
#   N8  NIGHTLY_AUTO_CLOSE=0: no tracker call, no reopen; bin/ci-plan-settings.sh
#       projects 0 and 1 and refuses 2
#   N9  .github/workflows/harness-nightly.yml runs it after the verdict step
# hub-load: bin/lane-alert.sh is a recorder stub written here, for the bin/ci-plan-settings.sh cases; no real hub script runs
# Run: HARNESS_TEST_SANDBOX=1 bash tests/nightly-close.bh-11924-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
FAKE="$SRC/tests/lib/nightly-gh-patch.bh-11924.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want '$3', got '$2'"; }
command -v jq >/dev/null || { echo "FAIL: jq is required"; exit 1; }
[ -f "$SRC/bin/nightly-close.sh" ] || bad "bin/nightly-close.sh does not exist"
[ -f "$SRC/bin/lib/suite-skip.sh" ] || bad "bin/lib/suite-skip.sh does not exist"
mkdir -p "$T/stub" "$T/env-empty"; : > "$T/net-calls"
printf '#!/bin/bash\necho "$*" >> "%s/net-calls"\nexit 7\n' "$T" > "$T/stub/curl"
printf '#!/bin/bash\nexit 0\n' > "$T/stub/sleep"; chmod +x "$T/stub"/*
RUN=https://example.invalid/run/9
A=tests/a-test.sh; B=tests/b-test.sh

title() { printf 'Nightly: %s red on main' "$1"; }
mark()  { printf '<!-- harness-nightly-red:%s -->' "$1"; }
# issue <n> <suite> [title] [state] [closed_at] [labels-json] -> one tracker row
issue() {
  local l="${6:-}"; [ -n "$l" ] || l='[{"name":"ai-build"}]'
  jq -nc --argjson n "$1" --arg t "${3:-$(title "$2")}" --arg b "$(mark "$2")"$'\n'"red" --arg s "${4:-open}" --arg c "${5:-}" --argjson l "$l" \
    '{number: $n, title: $t, body: $b, state: $s, labels: $l, closed_at: (if $c == "" then null else $c end), user: {login: "cromford[bot]", type: "Bot"}}'; }
newcase() { C="$T/$1"; mkdir -p "$C/v" "$C/comments"; shift; printf '%s\n' "$@" | jq -sc . > "$C/open.json"; : > "$C/sink"; : > "$C/sink.events"; }
shard() { # shard <i> <finished 1|0> <suite=rc>...
  local i="$1" s; [ "$2" = 1 ] && printf 'tests=1\n' > "$C/v/shard-$i.txt"; shift 2
  : > "$C/v/shard-$i.log"; for s in "$@"; do printf -- '--- %s rc=%s 1s\n' "${s%=*}" "${s#*=}" >> "$C/v/shard-$i.log"; done; }
script() { # script <bin/x.sh> [VAR=value ...]
  local s="$1"; shift; : > "$C/sink"; : > "$C/sink.events"
  env -u HARNESS -u H -u GITHUB_ACTIONS -u HARNESS_SECRET -u NIGHTLY_AUTO_CLOSE PATH="$T/stub:$PATH" HARNESS_ENV_DIR="$T/env-empty" JOBS_URL= \
    NT_GH="$FAKE" FAKE_SINK="$C/sink" FAKE_OPEN="$C/open.json" FAKE_BODIES="$C/bodies" FAKE_COMMENTS="$C/comments" \
    GH_TOKEN=wf-fixture NT_APP_TOKEN=app-fixture NT_REPO=o/r NT_SHA=abc123def456 NT_LAST_GREEN=def456 NT_RUN_URL="$RUN" \
    NT_PLAN_RESULT=success NT_PLAN_N=1 NT_SEARCH_PACE_S=0 "$@" bash "$SRC/$s" "$C/v" > "$C/out" 2> "$C/err"; RC=$?; }
close() { script bin/nightly-close.sh "$@"; }
ticket() { script bin/nightly-ticket.sh "$@"; }
closed() { awk -F'\t' '$1 == "patch" && $3 == "closed" { print $2 }' "$C/sink.events" | paste -sd, -; }
evn() { grep -c "^$1"$'\t'"${2:-}" "$C/sink.events" || true; }

g_n1() {
# ── N1 ──────────────────────────────────────────────────────────────────────
newcase n1 "$(issue 11 "$A")" "$(issue 12 "$B")"; shard 0 1 "$A=0"; close
eq "N1 rc" "$RC" 0; eq "N1 only A closes" "$(closed)" 11
grep -qF "$RUN" "$C/comments/11.json" 2>/dev/null && grep -q 'abc123def456' "$C/comments/11.json" && ok || bad "N1 the comment must hold the run URL and the sha"
grep -qF "<!-- harness-nightly-green:$A -->" "$C/comments/11.json" 2>/dev/null && ok || bad "N1 the comment must hold the green marker"
[ -n "$(grep -E $'^app-fixture\tapi .*PATCH repos/o/r/issues/11 ' "$C/sink")" ] && ok || bad "N1 the close is not the App's"
CO=$(grep -nE 'POST repos/o/r/issues/11/comments' "$C/sink" | head -1 | cut -d: -f1); PA=$(grep -n 'PATCH' "$C/sink" | head -1 | cut -d: -f1)
[ -n "$CO" ] && [ -n "$PA" ] && [ "$CO" -lt "$PA" ] && ok || bad "N1 the comment must come before the close (${CO:-none}, ${PA:-none})"
eq "N1 #12 has no comment" "$(evn comment 12)" 0
grep -q 'closed #11' "$C/out" && ok || bad "N1 stdout must name the closed ticket: $(cat "$C/out")"

# ── N6: the next red night on the same tracker ──────────────────────────────
: > "$C/v/shard-0.log"; shard 0 1 "$A=1"; ticket
eq "N6 rc" "$RC" 0; eq "N6 no create" "$(evn create)" 0
eq "N6 the same number is open again" "$(jq -r '.[] | select(.number == 11).state' "$C/open.json")" open
[ -n "$(grep -E $'^app-fixture\tapi .*PATCH repos/o/r/issues/11 .*state=open' "$C/sink")" ] && ok || bad "N6 the reopen is not the App's"
eq "N6 one comment on it" "$(evn comment 11)" 1
grep -qi 'red again' <<<"$(jq -r '.[-1].body' "$C/comments/11.json" 2>/dev/null)" && ok || bad "N6 the comment must say red again"
eq "N6 ai-build is there, so no label call" "$(evn label)" 0
eq "N6 the row" "$(cut -f1,3,4 "$C/v/ticket-requests.tsv")" "$A"$'\t'reopened$'\t'"https://github.com/o/r/issues/11"
ticket; eq "N6 the night after: a comment, no create, no second reopen" "$(evn create)/$(evn patch)/$(evn comment 11)" 0/0/1

}
green_c() { jq -nc --arg s "$1" --arg t "$2" --arg u "${3:-Bot}" '[{user: {login: (if $u == "Bot" then "cromford[bot]" else "a-person" end), type: $u}, body: ("ok\n<!-- harness-nightly-green:" + $s + " -->"), created_at: $t, updated_at: $t}]'; }
CL=2026-12-20T04:00:00Z
red6() { newcase "$1" "$(issue 21 "$A" "" closed $CL "${2:-}")"; shard 0 1 "$A=1"; }
g_n6() {
red6 n6p; ticket
eq "N6 closed by a person: one create, not reopened" "$(evn create)/$(evn patch)" 1/0
red6 n6old; green_c "$A" 2026-12-10T04:00:00Z > "$C/comments/21.json"; ticket
eq "N6 an old green mark, then a person closed it: one create" "$(evn create)/$(evn patch)" 1/0
red6 n6q; green_c "$A" 2026-12-20T03:59:50Z User > "$C/comments/21.json"; ticket
eq "N6 a person quoted the mark: one create" "$(evn create)/$(evn patch)" 1/0
red6 n6l '[]'; green_c "$A" 2026-12-20T03:59:50Z > "$C/comments/21.json"; ticket
eq "N6 the missing ai-build is added" "$(evn patch)/$(evn label 21)" 1/1
grep -qE $'^app-fixture\tapi .*POST repos/o/r/issues/21/labels' "$C/sink" && ok || bad "N6 the label is not the App's"
red6 n6r; green_c "$A" 2026-12-20T03:59:50Z > "$C/comments/21.json"; ticket FAKE_PATCH_STATUS=422
eq "N6 a refused reopen: exit 1, no second ticket" "$RC/$(evn create)" 1/0
[ -z "$(grep reopened "$C/v/ticket-requests.tsv")" ] && ok || bad "N6 a refused reopen wrote a reopened row"
}
g_n6b() {
red6 n6u; ticket FAKE_COMMENTS_STATUS=500
eq "N6 an unreadable thread files nothing" "$(evn create "$(title "$A")")/$(evn patch)" 0/0
grep -q skipped-unreadable "$C/v/ticket-requests.tsv" && ok || bad "N6 an unreadable thread must be a skipped-unreadable row"
newcase n6n "$(issue 21 "$A" "" closed 2026-11-20T04:00:00Z)" "$(issue 30 "$A" "" closed $CL)"; shard 0 1 "$A=1"
green_c "$A" 2026-12-20T03:59:50Z > "$C/comments/30.json"; ticket
eq "N6 two closed ones: the newest decides" "$(awk -F'\t' '$1 == "patch" { print $2 }' "$C/sink.events")/$(evn create)" 30/0
red6 n6cap; green_c "$A" 2026-12-20T03:59:50Z > "$C/comments/21.json"; ticket NT_MAX_NEW=0
eq "N6 a reopen is not a new issue, so the cap does not stop it" "$(evn patch)" 1

}
g_n2() {
# ── N2, N4, N5, N7 ──────────────────────────────────────────────────────────
newcase n2 "$(issue 11 "$A")" "$(issue 12 "$B")" "$(issue 13 tests/c-test.sh)"
shard 0 1 "$A=1"; shard 1 0 "$B=0"; close
eq "N2 red, unfinished and absent close nothing" "$RC/$(closed)/$(evn comment)" 0//0
newcase n4 "$(issue 11 "$A" "A note about the nightly")" "$(issue 12 "$A" "$(title "$A") (part 2)")"; shard 0 1 "$A=0"; close
eq "N4 a marker under another title is not closed" "$RC/$(closed)/$(evn comment)" 0//0
newcase n4b "$(jq -c '. + {body: "no marker"}' <<<"$(issue 11 "$A")")" "$(jq -c '. + {pull_request: {}}' <<<"$(issue 12 "$A")")"; shard 0 1 "$A=0"; close
eq "N4 the title with no marker, and a pull request, are not closed" "$RC/$(closed)" 0/
newcase n5; jq -nc '[range(100) | {number: (1000 + .), title: "other", body: "", state: "open"}]' > "$C/open.json"
printf '[%s]\n' "$(issue 77 "$A")" > "$C/open2.json"; shard 0 1 "$A=0"; close FAKE_OPEN2="$C/open2.json"
eq "N5 page 2 is read" "$RC/$(closed)" 0/77
newcase n5e "$(issue 11 "$A")"; shard 0 1 "$A=0"; close FAKE_GET_STATUS=500
eq "N5 an unreadable list: exit 1, nothing closed" "$RC/$(closed)" 1/
}
g_n7() {
for w in FAKE_PATCH_STATUS=403 FAKE_PATCH_STUCK=1 FAKE_COMMENT_STATUS=500; do
  newcase "n7-${w%%=*}" "$(issue 11 "$A")"; shard 0 1 "$A=0"; close "$w"
  eq "N7 $w: exit 1" "$RC" 1
  [ -z "$(grep -i 'closed #' "$C/out" "$C/err")" ] && ok || bad "N7 $w: the output says closed"
  eq "N7 $w: still open" "$(jq -r '.[0].state' "$C/open.json")" open
done
eq "N7 no comment, no close" "$(grep -c PATCH "$C/sink")" 0
newcase n7t "$(issue 11 "$A")"; shard 0 1 "$A=0"; close NT_APP_TOKEN=
eq "N7 no App token: exit 1, no write" "$RC/$(grep -cE 'PATCH|POST' "$C/sink")" 1/0

}
g_n3() {
# ── N3 and the Rule 3 table: a log the real gate wrote ──────────────────────
TR="$T/tree"; mkdir -p "$TR/tests/mc"
sfx() { printf '#!/bin/bash\n%s\n' "$2" > "$TR/tests/$1"; }
sfx green-test.sh 'echo "9 passed, 0 failed"'
sfx counts-test.sh 'echo "8 passed, 0 failed, 1 skipped"'
sfx skipword-test.sh 'echo "SKIP: node, jq or flock missing"; exit 0'
sfx skipping-test.sh 'echo "x: no timeout(1) on PATH — skipping on this dev machine"; echo'
sfx fourskip-test.sh 'echo "4 SKIP, 9 passed"'
sfx early-test.sh 'echo "SKIP: one optional case"; echo "9 passed, 0 failed"'
sfx quiet-test.sh ':'
newcase n3 "$(issue 1 tests/green-test.sh)" "$(issue 2 tests/counts-test.sh)" "$(issue 3 tests/skipword-test.sh)" "$(issue 4 tests/skipping-test.sh)" \
  "$(issue 5 tests/fourskip-test.sh)" "$(issue 6 tests/early-test.sh)" "$(issue 7 tests/quiet-test.sh)" "$(issue 8 tests/green-test.sh.old)"
HARNESS_TEST_SANDBOX=1 bash "$SRC/bin/test-trace-safety.sh" --gate --verdict "$C/v/shard-0.txt" "$TR" > "$C/v/shard-0.log" 2>&1
eq "N3 fixture: the gate is green" "$(grep -c '^--- tests/.* rc=0' "$C/v/shard-0.log")" 7
eq "N3 the gate names the skipped suites" "$(sed -n 's/^SUITE-SKIP //p' "$C/v/shard-0.log" | LC_ALL=C sort | paste -sd, -)" tests/skipping-test.sh,tests/skipword-test.sh
close; eq "N3/T3 what a real gate log closes" "$(tr ',' '\n' <<<"$(closed)" | sort -n | paste -sd, -)" 1,2,5,6,7
newcase t3 "$(issue 11 "$A")"; shard 0 1 "$A=0"; shard 1 1 "$A=1"; close; eq "T3 rc 0 in one shard, rc 1 in another" "$RC/$(closed)" 0/
newcase t3b "$(issue 11 "$A")"; shard 0 1 "$A=0"; shard 1 0 "$A=1"; close; eq "T3 rc 1 in an unfinished shard also stops it" "$(closed)" ""
newcase t3c "$(issue 11 "$A")"; shard 0 1 "$A=0"; echo "SUITE-SKIP $A" >> "$C/v/shard-0.log"; close; eq "T3 a skip line stops it" "$(closed)" ""

}
g_n8() {
# ── N8 ──────────────────────────────────────────────────────────────────────
newcase n8 "$(issue 11 "$A")"; shard 0 1 "$A=0"; close NIGHTLY_AUTO_CLOSE=0
eq "N8 the switch off: exit 0, no tracker call" "$RC/$(grep -c . "$C/sink")" 0/0
newcase n8u "$(issue 11 "$A")"; shard 0 1 "$A=0"; close NIGHTLY_AUTO_CLOSE=; eq "N8 an unset variable is on" "$(closed)" 11
red6 n8r; green_c "$A" 2026-12-20T03:59:50Z > "$C/comments/21.json"; ticket NIGHTLY_AUTO_CLOSE=0
eq "N8 the switch off: a red night files a new one, as before" "$(evn create)/$(evn patch)" 1/0
}
g_n8b() {
CH="$T/ch"; SL=fixture-org/fixture-repo; mkdir -p "$CH/env" "$T/cb" "$T/var"
scratch_install_closure bin/ci-plan-settings.sh "$CH" >/dev/null || bad "could not install the ci-plan-settings closure"
printf '#!/bin/bash\nprintf "ALERT %%s\\n" "$*" >> "%s/cps"\n' "$T" > "$CH/bin/lane-alert.sh"
cat > "$T/cb/gh" <<SH
#!/bin/bash
shift; M=GET; P=""; v=""; n=""
while [ \$# -gt 0 ]; do case "\$1" in -X) M="\$2"; shift ;; value=*) v="\${1#value=}" ;; name=*) n="\${1#name=}" ;; repos/*) P="\$1" ;; esac; shift; done
[ -n "\$n" ] || n="\${P##*/}"; echo "GH \$M \$n \$v" >> "$T/cps"
r() { printf 'HTTP/2 %s X\r\n\r\n%s\n' "\$1" "\$2"; }
case "\$M" in GET) if [ -f "$T/var/\$n" ]; then r 200 "{\"name\":\"\$n\",\"value\":\"\$(cat "$T/var/\$n")\"}"; else r 404 '{}'; exit 1; fi ;;
  *) printf '%s' "\$v" > "$T/var/\$n"; r 201 '{}' ;; esac
SH
chmod +x "$CH/bin/lane-alert.sh" "$T/cb/gh"; printf 'GH_ADMIN_TOKEN=ghp_fixture_admin\n' > "$CH/env/github-admin.env"; printf -- '-' > "$T/var/CI_FULL_TRIGGERS"
cps() { : > "$T/cps"; env -u GH_TOKEN -u HARNESS_ENV_DIR -u CI_FULL_TRIGGERS -u CI_MAX_SHARDS -u CI_SHARD_BUDGET_S -u CI_ALWAYS_PREPUSH_SKIP -u CI_FULL_MAX_SHARDS -u NIGHTLY_AUTO_CLOSE \
  HARNESS="$CH" PATH="$T/cb:$T/stub:$PATH" LANE_GATE_DISABLE=1 HARNESS_REPO="$SL" "$@" bash "$CH/bin/ci-plan-settings.sh" > "$T/cps.out" 2>&1; }
cps NIGHTLY_AUTO_CLOSE=0; eq "N8 ci-plan-settings projects 0" "$(cat "$T/var/NIGHTLY_AUTO_CLOSE" 2>/dev/null)" 0
cps NIGHTLY_AUTO_CLOSE=1; eq "N8 ci-plan-settings projects 1" "$(cat "$T/var/NIGHTLY_AUTO_CLOSE" 2>/dev/null)" 1
cps NIGHTLY_AUTO_CLOSE=2; eq "N8 ci-plan-settings refuses 2" "$(cat "$T/var/NIGHTLY_AUTO_CLOSE" 2>/dev/null)/$(grep -c 'GH .*NIGHTLY_AUTO_CLOSE' "$T/cps")" 1/0
eq "N8 the refusal is one warn alert" "$(grep -c -- "--id ci-plan-settings-nightlyclose:$SL --severity warn" "$T/cps")" 1
cps; eq "N8 unset: no call for it" "$(grep -c NIGHTLY_AUTO_CLOSE "$T/cps")" 0

}

# The groups share no data (each case has its own dir), so they run at once.
for g in g_n1 g_n6 g_n6b g_n2 g_n7 g_n3 g_n8 g_n8b; do ( PASS=0; FAIL=0; "$g"; echo "$PASS $FAIL" > "$T/$g.count" ) > "$T/$g.log" 2>&1 & done
wait
for g in g_n1 g_n6 g_n6b g_n2 g_n7 g_n3 g_n8 g_n8b; do
  cat "$T/$g.log"
  if read -r p f < "$T/$g.count"; then PASS=$((PASS + p)); FAIL=$((FAIL + f)); else bad "group $g did not finish"; fi
done 2>/dev/null

# ── N9 the workflow ─────────────────────────────────────────────────────────
WF="$SRC/.github/workflows/harness-nightly.yml"
awk '/^      - name: /{ if (hit) exit; buf = "" } { buf = buf $0 "\n" } /bin\/nightly-close\.sh/ { if ($0 !~ /^ *#/) hit = 1 } END { if (hit) printf "%s", buf }' "$WF" > "$T/step"
[ -s "$T/step" ] && ok || bad "N9 no workflow step runs bin/nightly-close.sh"
for w in '!cancelled()' 'refs/heads/main' 'NT_APP_TOKEN: ${{ steps.app-token.outputs.token }}' 'NIGHTLY_AUTO_CLOSE: ${{ vars.NIGHTLY_AUTO_CLOSE }}' 'NT_RUN_URL:' 'NT_SHA:' 'NT_REPO:' 'GH_TOKEN:'; do
  grep -qF -- "$w" "$T/step" && ok || bad "N9 the step has no: $w"
done
V=$(grep -n 'bin/nightly-ticket.sh "\$RUNNER_TEMP' "$WF" | cut -d: -f1); W=$(grep -nE '^ +(run: )?.*bin/nightly-close\.sh "' "$WF" | cut -d: -f1)
[ -n "$V" ] && [ -n "$W" ] && [ "$W" -gt "$V" ] && ok || bad "N9 the close step must come after the verdict step"
eq "N9 the verdict step gets the switch too" "$(grep -c 'NIGHTLY_AUTO_CLOSE: ' "$WF")" 2

[ ! -s "$T/net-calls" ] && ok || bad "a network call was made: $(head -3 "$T/net-calls")"
echo "nightly-close: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
