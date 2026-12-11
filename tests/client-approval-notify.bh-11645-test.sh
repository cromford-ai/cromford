#!/bin/bash
# tests/client-approval-notify.bh-11645-test.sh — BH-11645 (BH-9887 scope 3):
# bin/client-approval-notify.sh <project> <ticket_key> runs on the hub when the
# board's notify (approval.decided) reaches the wake loop. It finds the open C0
# markers of that ticket and runs the REAL bin/client-approval-take.sh for each
# with CA_TAKE_NOTIFY=1, so the take asks the jobs worker now instead of after
# client_approval_board.poll_s. The box still asserts nothing: only the
# worker's answer writes the marker's take.
#
# WHAT IS DRIVEN. The real notify script, the real take script, the real
# bin/lib/client-approval.sh, fleet-conf.sh, tracker.sh and alert-line.sh in a
# scratch tree. The jobs client is a stub (bin/jobs-client.sh in the scratch
# tree, no network): _jobs_req records each call and answers from
# $ROWS/answer-status + answer-body with the real client's rc contract;
# setting_get reads $ROWS/<key>. The verdict seams are stub libs. A curl on
# PATH records any call, so N12 can prove that nothing reaches the network.
#   N1  one open marker of TK-77, take pending 5 s ago (inside poll_s) -> ONE
#       worker POST; the marker take is the worker answer (approved)
#   N2  markers of TK-770 and TK-7 only -> 0 POSTs, the `no open request` line
#   N3  status failed / no-ticket / absent-route -> 0 POSTs
#   N4  close closed / superseded -> 0 POSTs
#   N5  a terminal take (approved+published, hold+posted, off, cap-spent) -> 0
#   N6  a v2 marker -> 0 POSTs      N7 ticket_id TK-77, key TK-77 -> 1 POST
#   N8  switch off / no row / unreadable -> 0 POSTs, one line naming the switch
#   N9  bad args -> exit 2, 0 POSTs
#   N10 5 open heads, notify_max_heads row 3 -> 3 POSTs, newest updated_at first
#   N11 the take alone inside poll_s -> 0 POSTs; CA_TAKE_NOTIFY=1 -> 1 POST;
#       take absent-route inside absent_recheck_s with CA_TAKE_NOTIFY=1 -> 0
#   N12 no curl call; every jobs call is the take POST; no secret in any log
#   D1  CA_NOTIFY_MAX_HEADS_DEFAULT equals the seed row; the knob fragment
#       default equals the class fallback
#   M1-M3 the D1 self-check on mutated copies of the scripts
# Run: HARNESS_TEST_SANDBOX=1 bash tests/client-approval-notify.bh-11645-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }

NOTIFY="$DIR/bin/client-approval-notify.sh"
TAKE="$DIR/bin/client-approval-take.sh"
[ -f "$NOTIFY" ] && ok || bad "missing $NOTIFY"
H="$T/h"; ROWS="$T/rows"
SECRET=fixture-harness-secret-11645
SLUG=example-org/project-3
SWITCH="client_approval_board.example-org.project-3"
export FLEET_CONF="$H/fleet.conf" ROWS

install_tree() { # the scripts under test; $MUT_NOTIFY / $MUT_TAKE lay a mutant over them
  scratch_rm "$H"; scratch_rm "$ROWS"
  mkdir -p "$H/bin/lib" "$H/env" "$H/logs" "$H/state" "$H/locks" "$ROWS" "$T/pathbin"
  for f in bin/client-approval-take.sh bin/fleet-conf.sh bin/internal-token-for.sh bin/lib/tracker.sh bin/alert-line.sh bin/lib/client-approval.sh bin/client-approval-notify.sh; do
    [ -e "$DIR/$f" ] || continue
    scratch_install_closure "$f" "$H" >/dev/null || { echo "FAIL: closure of $f"; exit 1; }
  done
  [ -n "${MUT_NOTIFY:-}" ] && cp "$MUT_NOTIFY" "$H/bin/client-approval-notify.sh"  # scratch-closure-allow: lays the M* mutant over the copy scratch_install_closure made
  [ -n "${MUT_TAKE:-}" ] && cp "$MUT_TAKE" "$H/bin/client-approval-take.sh"    # scratch-closure-allow: lays the M* mutant over the copy scratch_install_closure made
  chmod +x "$H/bin/"*.sh 2>/dev/null
  cat > "$H/bin/jobs-client.sh" <<'SH'
# stub jobs client (no network). setting_get <key> -> $ROWS/<key>, rc 2 no row,
# rc 1 when $ROWS/settings-down exists.
setting_get() { [ -e "$ROWS/settings-down" ] && return 1; [ -r "$ROWS/$1" ] || return 2; cat "$ROWS/$1"; }
_jobs_req() {
  local code body
  printf '%s %s %s\n' "$1" "$2" "${3:-}" >> "$ROWS/jobs-calls"
  JOBS_HTTP=""; JOBS_BODY=""
  code=$(cat "$ROWS/answer-status" 2>/dev/null || echo 200)
  body=$(cat "$ROWS/answer-body" 2>/dev/null)
  JOBS_HTTP="$code"; JOBS_BODY="$body"
  case "$code" in
    2*) printf '%s' "$body"; return 0 ;;
    409) printf '%s' "$body"; return 9 ;;
    404) return 2 ;;
    *) return 1 ;;
  esac
}
job_ledger_put() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$ROWS/ledger-calls"; }
SH
  cat > "$H/bin/lib/verdicts.sh" <<'SH'
vd_standing() { return 1; }
SH
  cat > "$H/bin/lib/verdict-status.sh" <<'SH'
vs_publish() { return 0; }
la_decide() { return 0; }
la_memo_reset() { :; }
SH
  cat > "$T/pathbin/curl" <<'SH'
#!/bin/bash
echo "$*" >> "$ROWS/curl-calls"
exit 7
SH
  chmod +x "$T/pathbin/curl"
  cat > "$H/fleet.conf" <<'CONF'
# <project> <repo> <prod> <board-api-prefix> <offset> [box] [ip]
project-3  example-org/project-3  https://om.example  /api/feature-board  6 box-1 192.0.2.1
CONF
  printf 'on' > "$ROWS/$SWITCH"
  answer 200 "$APPROVED"
}
APPROVED='{"result":"approved","verdict":{"id":41,"repo":"example-org/project-3","source":"client-approval","verdict":"MERGE","reviewer":"Dana","report_url":"https://board.example/approvals/1"}}'
answer() { printf '%s' "$1" > "$ROWS/answer-status"; printf '%s' "${2:-}" > "$ROWS/answer-body"; }
hx() { printf '%040x' "$1"; }
mk() { printf '%s/state/client-approval/project-3/%s-%s.json' "$H" "$1" "$(hx "$1")"; }
take_of() { jq -r '.take // ""' "$(mk "$1")" 2>/dev/null; }
# mark <pr> <ticket_id> [status] [jq-update] — a C0 marker; its last take was
# 5 s ago (inside poll_s) and pending, unless the update says otherwise.
mark() {
  local f now; f=$(mk "$1"); mkdir -p "${f%/*}"; now=$(date -u +%s)
  jq -nc --argjson pr "$1" --arg h "$(hx "$1")" --arg t "$2" --arg s "${3:-done}" --argjson now "$now" \
    '{v:1,project:"project-3",repo:"example-org/project-3",pr:$pr,head:$h,ticket_id:$t,status:$s,attempts:0,
      last_http:"201",checked_at:$now,request_id:"req_\($pr)",approvers:["Dana"],comment:"posted",comment_attempts:0,
      hub:"written",take:"pending",take_at:($now - 5),updated_at:($now - 100 + $pr)}' \
    | jq -c "${4:-.}" > "$f"
}
notify() { # notify <project> <key> — the real notify script; prints rc=<n>
  ( cd "$T" && PATH="$T/pathbin:$PATH" HARNESS="$H" ROWS="$ROWS" HARNESS_SECRET="$SECRET" \
      bash "$H/bin/client-approval-notify.sh" "$1" "$2" >>"$T/run.out" 2>&1 ); echo "rc=$?"
}
take() { # take <pr> [env...] — the real take script alone
  local pr="$1"; shift
  ( cd "$T" && env PATH="$T/pathbin:$PATH" HARNESS="$H" ROWS="$ROWS" HARNESS_SECRET="$SECRET" "$@" \
      bash "$H/bin/client-approval-take.sh" project-3 "$SLUG" "$pr" "$(hx "$pr")" >>"$T/run.out" 2>&1 ); echo "rc=$?"
}
posts() { local c; c=$(grep -c '^POST /api/client-approvals ' "$ROWS/jobs-calls" 2>/dev/null); echo "${c:-0}"; }
post_prs() { grep '^POST /api/client-approvals ' "$ROWS/jobs-calls" 2>/dev/null | cut -d' ' -f3- | jq -r .pr | paste -sd, -; }
logc() { local c; c=$(grep -c -- "$1" "$H/logs/client-approval.log" 2>/dev/null); echo "${c:-0}"; }
want() { [ "$2" = "$3" ] || { echo "$1: expected '$3', got '$2' | log: $(tail -3 "$H/logs/client-approval.log" 2>/dev/null)"; return 1; }; }

case_N1() { # one open head, inside poll_s -> asked now; the answer writes the take
  install_tree; mark 1 TK-77
  want "N1 rc" "$(notify project-3 TK-77)" rc=0 || return 1
  want "N1 posts" "$(posts)" 1 || return 1
  want "N1 body" "$(grep client-approvals "$ROWS/jobs-calls" | cut -d' ' -f3- | jq -c '[.repo,.pr,.head_sha]')" "[\"$SLUG\",1,\"$(hx 1)\"]" || return 1
  want "N1 take is the worker answer" "$(take_of 1)" approved || return 1
  want "N1 asked line" "$(logc 'notify TK-77: asked 1 of 1 open head(s)')" 1 || return 1
  want "N1 take (notify) line" "$(logc 'take (notify)')" 1 || return 1
  answer 200 '{"result":"pending"}'; mark 2 TK-78
  notify project-3 TK-78 >/dev/null
  want "N1 pending answer" "$(take_of 2)" pending
}
case_N2() { # a prefix near miss is another ticket
  install_tree; mark 1 TK-770; mark 2 TK-7
  want "N2 rc" "$(notify project-3 TK-77)" rc=0 || return 1
  want "N2 posts" "$(posts)" 0 || return 1
  want "N2 no-open line" "$(logc 'notify TK-77: no open request for this ticket')" 1
}
case_N3() { # the board never took the request
  local s
  for s in failed no-ticket absent-route; do
    install_tree; mark 1 TK-77 "$s"
    want "N3 $s rc" "$(notify project-3 TK-77)" rc=0 || return 1
    want "N3 $s posts" "$(posts)" 0 || return 1
  done
}
case_N4() { # a closed request
  local c
  for c in closed superseded; do
    install_tree; mark 1 TK-77 done ".close = \"$c\""
    notify project-3 TK-77 >/dev/null
    want "N4 $c posts" "$(posts)" 0 || return 1
  done
}
case_N5() { # a terminal take is never asked again
  local u
  for u in '.take = "approved" | .published = "1"' '.take = "hold" | .hold_comment = "posted"' \
           '.take = "off"' '.take = "cap-spent"'; do
    install_tree; mark 1 TK-77 done "$u"
    notify project-3 TK-77 >/dev/null
    want "N5 [$u] posts" "$(posts)" 0 || return 1
    want "N5 [$u] not an open head" "$(logc 'notify TK-77: no open request for this ticket')" 1 || return 1
  done
}
case_N6() { install_tree; mark 1 TK-77 done '.v = 2'; notify project-3 TK-77 >/dev/null; want "N6 posts" "$(posts)" 0; }
case_N7() { install_tree; mark 1 TK-77; notify project-3 TK-77 >/dev/null; want "N7 posts" "$(posts)" 1; }
case_N8() { # the C0 switch
  local mode
  for mode in off none unreadable; do
    install_tree; mark 1 TK-77
    case "$mode" in
      off) printf 'off' > "$ROWS/$SWITCH" ;;
      none) rm -f "$ROWS/$SWITCH" ;;
      unreadable) touch "$ROWS/settings-down" ;;
    esac
    want "N8 $mode rc" "$(notify project-3 TK-77)" rc=0 || return 1
    want "N8 $mode posts" "$(posts)" 0 || return 1
    want "N8 $mode line" "$(logc "notify TK-77: switch $mode for $SLUG, nothing asked")" 1 || return 1
  done
}
case_N9() { # bad arguments
  install_tree; mark 1 TK-77
  want "N9 project with a space" "$(notify 'a b' TK-77)" rc=2 || return 1
  want "N9 key with #" "$(notify project-3 '#7')" rc=2 || return 1
  want "N9 key of 49 chars" "$(notify project-3 "$(printf 'x%.0s' $(seq 1 49))")" rc=2 || return 1
  want "N9 project not in fleet.conf" "$(notify project-1 TK-77)" rc=2 || return 1
  want "N9 posts" "$(posts)" 0
}
case_N10() { # heads capped by the row, newest first
  install_tree; local i
  for i in 1 2 3 4 5; do mark "$i" TK-77; done
  printf '3' > "$ROWS/client_approval_board.notify_max_heads"
  notify project-3 TK-77 >/dev/null
  want "N10 posts" "$(posts)" 3 || return 1
  want "N10 order" "$(post_prs)" 5,4,3 || return 1
  want "N10 line" "$(logc 'notify TK-77: asked 3 of 5 open head(s)')" 1
}
case_N11() { # CA_TAKE_NOTIFY skips poll_s only
  install_tree; mark 1 TK-77
  take 1 >/dev/null
  want "N11 alone inside poll_s" "$(posts)" 0 || return 1
  take 1 CA_TAKE_NOTIFY=1 >/dev/null
  want "N11 with CA_TAKE_NOTIFY=1" "$(posts)" 1 || return 1
  install_tree; mark 1 TK-77 done '.take = "absent-route"'
  take 1 CA_TAKE_NOTIFY=1 >/dev/null
  want "N11 absent-route inside absent_recheck_s" "$(posts)" 0
}
case_N12() { # no network, only the take POST, no secret in a log
  install_tree; mark 1 TK-77; mark 2 TK-77
  notify project-3 TK-77 >/dev/null
  want "N12 posts" "$(posts)" 2 || return 1
  want "N12 no curl" "$( [ -s "$ROWS/curl-calls" ] && cat "$ROWS/curl-calls")" "" || return 1
  want "N12 only the take POST" "$(grep -vc '^POST /api/client-approvals ' "$ROWS/jobs-calls")" 0 || return 1
  grep -rl -- "$SECRET" "$H/logs" "$H/state" "$T/run.out" >/dev/null 2>&1 && { echo "N12 the secret is in a log"; return 1; }
  return 0
}

check() { local out; if out=$("$1" 2>&1); then ok; else bad "$1 — $out"; fi; }
for c in N1 N2 N3 N4 N5 N6 N7 N8 N9 N10 N11 N12; do check "case_$c"; done

# ── D1: code fallbacks equal the seed row and the knob fragment ─────────────
SEED=$(ls "$DIR"/worker/jobs/schema.d/*-bh-11645-client-approval-notify-seed.sql 2>/dev/null | head -1)
[ -n "$SEED" ] && ok || bad "D1: the seed fragment exists"
seedv=$(grep -o "('client_approval_board\.notify_max_heads','[0-9]*'" "${SEED:-/dev/null}" | sed -E "s/.*','([0-9]+)'/\1/")
codev=$(grep -oE '^CA_NOTIFY_MAX_HEADS_DEFAULT=[0-9]+' "$NOTIFY" 2>/dev/null | cut -d= -f2)
[ -n "$seedv" ] && ok || bad "D1 notify_max_heads is seeded"
eq "D1 notify_max_heads" "$codev" "$seedv"
knobv=$(jq -r .default "$DIR/catalog/lanes.d/wake-loop.knobs.d/WAKE_CLIENT_APPROVAL_MAX.json" 2>/dev/null)
classv=$(grep -oE 'WAKE_CLIENT_APPROVAL_MAX:-[0-9]+' "$DIR/bin/lib/wake-class-client-approval.sh" 2>/dev/null | head -1 | cut -d- -f2)
[ -n "$knobv" ] && ok || bad "D1 the knob fragment has a default"
eq "D1 WAKE_CLIENT_APPROVAL_MAX" "$classv" "$knobv"

# ── M: each mutant must turn its case red ───────────────────────────────────
mutant() { # mutant <name> <notify|take> <sed> <case>
  local src m
  if [ "$2" = notify ]; then src="$NOTIFY"; else src="$TAKE"; fi
  m="$T/mut-$1.sh"
  sed -e "$3" "$src" > "$m"
  if cmp -s "$m" "$src"; then bad "$1: the sed changed nothing"; return; fi
  if [ "$2" = notify ]; then MUT_NOTIFY="$m"; else MUT_TAKE="$m"; fi
  if "$4" >/dev/null 2>&1; then bad "$1: $4 stayed GREEN on the mutant"; else ok; fi
  MUT_NOTIFY=""; MUT_TAKE=""
}
MUT_NOTIFY=""; MUT_TAKE=""
if [ -f "$NOTIFY" ]; then
  mutant M1-no-notify-override-N1 take 's/DUE_POLL_S=0/DUE_POLL_S="$POLL_S"/' case_N1
  mutant M1-no-notify-override-N11 take 's/DUE_POLL_S=0/DUE_POLL_S="$POLL_S"/' case_N11
  mutant M2-no-ticket-match notify 's/(.ticket_id | ascii_downcase) == \$k/true/; s/"\\"ticket_id\\":\\"\$KEY\\""/"\\"ticket_id\\":"/' case_N2
  mutant M3-not-due-ignored notify 's/ca_take_due "\$m" 0 "\$RECHECK_S" || continue/true/' case_N5
fi

echo "client-approval-notify (BH-11645): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
