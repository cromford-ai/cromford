#!/bin/bash
# tests/review-send-money.bh-11929-test.sh — BH-11929: the send and money lens of the
# review router (bin/lib/review-specialists.sh): its trigger rows, its prompt, its call
# and the `replay` command. Only bin/agent-call.sh and GitHub are stubs.
#   S1  the trigger rows of catalog/review-specialists.tsv, through the real matcher
#   S1b a ticket that cannot be read, where a path decides access only: the router row is
#       failed and names send-money, and access is planned
#   S2  the prompt: its sections, its nine checklist items and its answer format
#   S3  the call: route, guard key, and the tool limit of each runner
#   S4  S4 synthetic refused-send case: routing, reader pack, parse
#   S5  S5 synthetic pushed-out-prior case: routing, reader pack, parse
#       The fixtures and their answers are written by hand. Neither case says that a
#       model finds a fault, and neither is a recorded head
#   S6  `replay` with no lens runs access; an unknown lens buys nothing
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/review-send-money.bh-11929-test.sh
# hub-load: S4 to S6 write a stub of bin/agent-call.sh, the one paid call of the lib
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/lead-worklist-fixture.bh-4956.sh" || exit 1
. "$(dirname "$0")/lib/lead-gates-fixture.bh-5875.sh" || exit 1
. "$(dirname "$0")/lib/review-specialists-fixture.bh-11928.sh" || exit 1
PASS=0; FAIL=0
TREE=$(cd "$(dirname "$0")/.." && pwd)
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got '$2', want '$3'"; }
has() { grep -qF -- "$2" <<<"$3" && ok || bad "$1: '$2' is not in: $3"; }
for c in jq flock node curl; do command -v "$c" >/dev/null || { echo "SKIP: $c missing"; exit 0; }; done
# The jobs worker imports catalogs that are git-ignored and composed.
bash "$TREE/bin/compose-test-catalogs.sh" >/dev/null || { echo "FAIL: setup: compose-test-catalogs"; exit 1; }
RSF_CURL=$(command -v curl)
lwf_setup
lgf_setup
src=0; rsf_setup || src=$?
[ "$src" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
[ -n "${RSF_URL:-}" ] || { echo "setup: the worker did not start: $(cat "$T/rp.err")"; exit 1; }
trap 'rsf_stop; __scratch_exit_trap' EXIT
HA=$(printf '%040d' 101)

# The tree that S3 to S6 run: the real libs and prompts, and a stub for the paid call.
C="$T/lc"; mkdir -p "$C/bin"
for s in bin/lib/review-specialists.sh bin/jobs-client.sh; do scratch_install_closure "$s" "$C" >/dev/null || bad "setup: no closure of $s"; done
mkdir -p "$C/prompts"; cp -r "$TREE/prompts/lead-review.d" "$C/prompts/"; cp "$H/fleet.conf" "$C/"
cat > "$C/bin/agent-call.sh" <<EOS
#!/bin/bash
jq -nc '\$ARGS.positional as \$a | {stage:\$a[0], model:\$a[2], role:env.AGENT_CALL_ROLE, fp:env.AGENT_CALL_FP, pr:env.AGENT_CALL_PR, runners:env.AGENT_CALL_RUNNERS, one:env.AGENT_CALL_ONE_CALL,
  tools:env.AGENT_CALL_TOOLS, notools:env.AGENT_CALL_NO_TOOLS, codex:env.AGENT_CALL_NO_TOOLS_CODEX}' --args "\$@" >> "$C/calls"
cp "\${6#@}" "$C/prompt.sent"; cat "$C/answer" > "\$5" 2>/dev/null
echo '{"total_cost_usd":0.25}' > "\$5.json"
EOS
chmod +x "$C/bin/agent-call.sh"
calls() { [ -e "$C/calls" ] && grep -c . "$C/calls" || echo 0; }
cv() { tail -n 1 "$C/calls" | jq -r "$1 // \"unset\""; }
# lib <args...> — one function of the lib; OUT, RC, $T/lib.log.
lib() {
  RC=0
  OUT=$(cd "$T" && HARNESS="$C" bash -c 'log() { printf "%s\n" "$*" >&2; }; . "$HARNESS/bin/lib/review-specialists.sh" || exit 97; "$@"' _ "$@" 2> "$T/lib.log") || RC=$?
}
sect() { awk -v s="## $1" '$0 == s { on = 1; next } /^## / { on = 0 } on' <<<"$OUT"; }

# ── S1: the trigger rows ──
# One case per line: <kind>|<want rule, or -, or null>|<text>. add and del are a changed
# line, ctx is a context line, path is a changed path, ticket is the ticket title.
cat > "$T/cases" <<'EOC'
add|send-diff|await gmail.users.messages.send({
add|send-diff|await sendSms(phone, text)
add|send-diff|await sendSlackMessage(channel, text)
add|send-diff|await slack.chat.postMessage({ channel })
add|send-diff|await send_telegram(chat, text)
add|send-diff|await deliverWebhook(url, body)
add|send-diff|await resend.emails.create(mail)
add|send-diff|if (!sendGate(mail)) return;
del|send-diff|if (await sendLog.find(key)) return "already sent";
add|send-diff|INSERT INTO send_log
add|money-diff|await stripe.charges.create(
add|money-diff|const dailyCap = row.value
add|money-diff|await createRefund(order)
add|vendor-diff|"$H/bin/agent-call.sh" triage fleet
add|vendor-diff|await generateText({
add|vendor-diff|const r = await openai.chat.completions.create({
path|send-path|src/lib/sendGate.ts
path|send-path|src/lib/sentLog.ts
path|send-path|src/app/api/webhooks/stripe/route.ts
path|send-path|src/lib/billing/plan.ts
path|send-path|src/components/sentence.tsx
ticket|ticket|The same email is sent twice
ticket|ticket|Raise the spend cap of the agent
ticket|ticket|The metered call has no dedup
unread|null|a diff that was not read whole
add|-|// resend the form on error
add|-|res.send(body)
add|-|const sender = row.sender
add|-|striped rows
add|-|metered dose text
add|-|captureDay()
add|-|# bin/agent-call.sh refuses with rc 78
add|-|// openrouter is a runner
path|-|src/lib/ascend.ts
path|-|src/lib/presentation.ts
path|-|src/lib/blackmail.ts
path|-|src/lib/consent.ts
ticket|-|Send button is misaligned
ticket|-|press the key twice to save
ctx|-|await gmail.users.messages.send({
off|-|await gmail.users.messages.send({
EOC
grep -v '^#' "$TREE/catalog/review-specialists.tsv" | jq -Rnc '{mode:"shadow", tier:"medium", rules:[inputs | select(. != "") | split("\t") | {lens:.[0], rule:.[1], value:.[2], note:.[3]}]}' > "$T/ctx"
jq -c '.rules |= map(.value = "off")' "$T/ctx" > "$T/ctx.off"
eq "S1 the TSV has the five rules" "$(jq -r '[.rules[] | select(.lens == "send-money") | .rule] | join(" ")' "$T/ctx")" "money-diff send-diff send-path ticket vendor-diff"
# The matcher on the files that the router makes from a GitHub compare.
bash -c '
  . "$1/bin/lib/review-specialists.sh" || exit 97
  i=0; while IFS="|" read -r kind want text; do
    i=$((i + 1)); d="$2/m$i"; mkdir -p "$d"; f=src/a.ts; l="+const x = 1;"; whole=1; ctx="$2/ctx"; : > "$d/ticket"
    case "$kind" in
      add) l="+$text" ;; del) l="-$text" ;; ctx) l=" $text" ;; path) f="$text" ;; ticket) printf "%s\n" "$text" > "$d/ticket" ;;
      unread) whole=0 ;; off) l="+$text"; ctx="$2/ctx.off" ;;
    esac
    jq -nc --arg f "$f" --arg l "$l" "{files:[{filename:\$f, status:\"modified\", patch:(\"@@ -1,2 +1,2 @@\n context\n\" + \$l)}]}" > "$d/cmp"
    _rsp_inputs "$d/cmp" "$d" && got=$(rs_match "$ctx" "$d" "$whole") || got=error
    got=$(jq -r "first(.lenses[] | select(.lens == \"send-money\") | .trigger_rule // \"null\") // \"-\"" <<<"$got" 2>/dev/null)
    printf "%s|%s|%s: %s\n" "${got:-error}" "$want" "$kind" "$text"
  done < "$2/cases"' _ "$C" "$T" > "$T/s1.out" 2>&1
while IFS='|' read -r got want name; do eq "S1 $name" "$got" "$want"; done < "$T/s1.out"
eq "S1 every case ran" "$(grep -c . "$T/s1.out")" "$(grep -c . "$T/cases")"

# ── S1b: only the ticket can decide this lens, and it cannot be read ──
rsf_reset; rsf_pr 101 "$HA" 55; : > "$FX/issuefail"
lgf_cmp "$HA" '[["src/lib/access/x.ts","modified",1,1,"@@ -1,2 +1,2 @@\n context\n-old\n+new"]]'; rsf_plan 101 "$HA"
eq "S1b the rows" "$(rsf_row "$HA" router status) $(rsf_row "$HA" access status) $(rsf_row "$HA" send-money status)" "failed planned NOROW"
has "S1b the reason" "only its text can decide: send-money" "$(rsf_row "$HA" router reason)"
rm -f "$FX/issuefail"; jq -nc '{number:55, title:"The mail is sent twice", body:""}' > "$FX/issue.55"; rsf_plan 101 "$HA"
eq "S1b the next plan reads it" "$(rsf_row "$HA" router status) $(rsf_row "$HA" send-money trigger_rule)" "done ticket"

# ── S2: the prompt ──
P="$T/p"; mkdir -p "$P/src/lib"; git init -q -b main "$P"
pc() { git -C "$P" add -A && git -C "$P" -c user.email=t@t -c user.name=t commit -qm "$1"; }
printf 'export async function sendMail(mail) {\n  return mailer.sendEmail(mail);\n}\n' > "$P/src/lib/send-mail.ts"
printf 'import { sendMail } from "./send-mail";\nexport const retryAll = (mails) => mails.map(sendMail);\n' > "$P/src/lib/retry.ts"
pc base
printf 'export async function sendMail(mail) {\n  await log(mail);\n  return mailer.sendEmail(mail);\n}\n' > "$P/src/lib/send-mail.ts"
pc head
echo "ticket-body-line" > "$T/ticket.txt"
lib rs_prompt send-money "$P" main~1 main "$T/ticket.txt"
eq "S2 rc" "$RC" 0
has "S2 the worktree" "$P" "$(sect Worktree)"
has "S2 the ticket" "ticket-body-line" "$(sect Ticket)"
has "S2 the reader pack" "src/lib/retry.ts" "$(sect "Reader pack")"
has "S2 the diff" "+  await log(mail);" "$(sect Diff)"
eq "S2 no Tools section" "$(grep -c '^## Tools$' <<<"$OUT")" 0
i=0
while IFS= read -r k; do
  i=$((i+1)); grep -qE "^$i\. \*\*$k" <<<"$OUT" && ok || bad "S2 the checklist has no item $i '$k'"
done <<'EOC'
Exactly once per real send
Dedup before the spend
Three outcomes: ok, empty, failed
Each path that does not succeed writes a terminal state
A refusal never reads as success
A cap, a `take`, a page or a compare list cannot drop a prior that was sent
Attempts have a maximum
Polling cost is window times frequency
A cap or a spend that cannot be read makes no paid call
EOC
item() { grep -E "^$1\. " <<<"$OUT"; }
has "S2 item 2: the key" "fingerprint of the input" "$(item 2)"
has "S2 item 3: empty" "terminal" "$(item 3)"
has "S2 item 4: a retry can pass" "a later retry can still pass when the cause clears" "$(item 4)"
has "S2 the answer line" 'SEND: <file:line> | <what goes out or is paid> | <the key that stops a repeat> | <what ok, empty and failed store> | <test>' "$OUT"
has "S2 the verdict line" 'VERDICT: MERGE|MERGE-WITH-NOTES|BLOCK' "$OUT"
# The merge record counts a BLOCK only with a severity, a place and a proof.
grep '^- \[BLOCK' "$TREE/prompts/lead-review.d/send-money.md" | sed 's#path/to/file:line#app/a.ts:3#' > "$T/lens-format"
eq "S2 each BLOCK line of the format stops a merge" "$(HARNESS="$TREE" bash -c '. "$1"; rf_parse "$2"' _ "$TREE/bin/lib/review-findings.sh" "$T/lens-format" | cut -f2,5 | tr '\t\n' '| ')" "money|1 wrong-data|1 "
eq "S2 the prompt names no project-6 file or PR" "$(grep -ciE 'project-6|#?3287|#?3363' "$TREE/prompts/lead-review.d/send-money.md")" 0
lib rs_prompt send-money "$P" main~1 main - none
has "S2 none: the Tools section" "You have no tools" "$(sect Tools)"

# ── S3: the call ──
echo prompt > "$C/prompt"; echo x > "$C/answer"
lc() { lib rs_lens_call "$1" a/b 7 "$HA" proj "$2" "$3" m-fixture 60 "$C/prompt" "$C/out" "$P" 1; } # lc <lens> <runs> <runner>
lc send-money 1 claude
eq "S3 rc, calls" "$RC $(calls)" "0 1"
eq "S3 the stage and the role" "$(cv .stage) $(cv .role)" "review-send-money review-send-money"
key=$(cv .fp); eq "S3 the guard key" "$key" "lead:a/b#7@$HA~lenssendmoneyr1g1"
eq "S3 claude: the tools" "$(cv .tools) $(cv .notools) $(cv .codex)" "Read,Grep,Glob unset unset"
eq "S3 one vendor call per row" "$(cv .one) $(cv .runners)" "1 claude"
lc access 1 claude
eq "S3 access keeps its stage and key" "$(cv .stage) $(cv .role) $(cv .fp)" "review-access review-access lead:a/b#7@$HA~lensaccessr1g1"
[ "$key" != "$(cv .fp)" ] && [ "$key" != "lead:a/b#7@$HA" ] && ok || bad "S3 the key is not the lens's own: $key"
AGENT_CALL_TOOLS=Bash lc send-money 1 codex
eq "S3 codex: no tools" "$(cv .notools) $(cv .codex) $(cv .tools)" "1 1 unset"
lc send-money 99999999 claude
eq "S3 a guard word of 24 characters" "$RC $(cv .fp)" "0 lead:a/b#7@$HA~lenssendmoneyr99999999g1"
n=$(calls)
lc send-money 999999999 claude; eq "S3 a guard word of 25 characters: rc, calls" "$RC $(calls)" "2 $n"
lc other 1 claude; eq "S3 a lens with no route: rc, calls" "$RC $(calls)" "2 $n"

# ── S4, S5: the two synthetic cases, through the `replay` command ──
part() { awk -v s="=== $2" '/^=== / { on = ($0 == s); next } on' "$TREE/tests/fixtures/review-specialists.bh-11929/$1.diff"; }
replay() { RC=0; ( cd "$T" && HARNESS="$C" FLEET_CONF="$C/fleet.conf" bash "$C/bin/lib/review-specialists.sh" replay "$@" ) > "$T/replay.out" 2> "$T/replay.err" || RC=$?; }
# syn <case> <fixture> <file outside the diff that has the other half of the fault> <rule> <class>
syn() {
  local k="$1" R="$T/$2" b h f files
  case "$(head -n 1 "$TREE/tests/fixtures/review-specialists.bh-11929/$2.diff")" in "SYNTHETIC fixture (BH-11929): written by hand, not the recorded project-6 head.") ok ;; *) bad "$k: line 1 of $2.diff does not say SYNTHETIC" ;; esac
  git init -q -b main "$R"
  for f in base change; do
    part "$2" "$f" > "$T/part"; git -C "$R" apply --index "$T/part" || { bad "$k: the $f part does not apply"; return; }
    git -C "$R" -c user.email=t@t -c user.name=t commit -qm "$f"
  done
  b=$(git -C "$R" rev-parse HEAD~1); h=$(git -C "$R" rev-parse HEAD)
  git -C "$R" diff --name-only "$b" "$h" > "$T/names"
  grep -qxF -- "$3" "$T/names" && bad "$k: $3 is in the diff, so the reader pack proves nothing" || ok
  files=$(while IFS= read -r f; do git -C "$R" diff "$b" "$h" -- "$f" | sed -n '/^@@/,$p' | jq -Rsc --arg f "$f" '[$f, "modified", 1, 1, rtrimstr("\n")]'; done < "$T/names" | jq -sc .)
  rsf_reset; rsf_pr 101 "$h" 55; jq -nc '{number:55, title:"A plain ticket", body:"Nothing here."}' > "$FX/issue.55"
  lgf_cmp "$h" "$files"; rsf_plan 101 "$h"
  eq "$k the lens is planned" "$(rsf_row "$h" send-money status) $(rsf_row "$h" send-money trigger_rule)" "planned $4"
  printf 'm-access claude\n' > "$FX/ladder.review-access"; printf 'm-money claude\n' > "$FX/ladder.review-send-money"
  f=$(rsf_rows "$h"); part "$2" answer > "$C/answer"; rm -f "$C/calls"
  replay "$R" main~1 main cromford send-money
  eq "$k replay: rc" "$RC" 0
  eq "$k replay: one call on the route of the lens, no PR" "$(calls) $(cv .stage) $(cv .model) $(cv .pr)" "1 review-send-money m-money "
  OUT=$(cat "$C/prompt.sent"); has "$k the reader pack holds the file" "- $3 (shares " "$(sect "Reader pack")"
  has "$k the prompt is the lens's" "# Send and money review" "$OUT"
  eq "$k replay prints the answer" "$(cat "$T/replay.out")" "$(cat "$C/answer")"
  has "$k replay: the parse" "replay ${h:0:12}: BLOCK $5 by m-money, cost 0.25" "$(cat "$T/replay.err")"
  eq "$k replay stores nothing" "$(rsf_rows "$h") $(rsf_row "$h" send-money "status || ' ' || runs")" "$f planned 0"
}
syn "S4 synthetic refused-send case: routing, reader pack, parse:" TK-3287 src/lib/outreach/already-sent.ts send-diff wrong-data
syn "S5 synthetic pushed-out-prior case: routing, reader pack, parse:" TK-3363 src/lib/outreach/queue-draft.ts send-path money

# ── S6: the lens argument ──
R="$T/TK-3363"; rm -f "$C/calls"; replay "$R" main~1 main cromford
eq "S6 four arguments: access" "$RC $(calls) $(cv .stage) $(cv .model)" "0 1 review-access m-access"
has "S6 four arguments: its prompt" "# Access review" "$(cat "$C/prompt.sent")"
replay "$R" main~1 main cromford nolens; eq "S6 an unknown lens: rc, calls" "$RC $(calls)" "1 1"
has "S6 an unknown lens: said" "nolens" "$(cat "$T/replay.err")"
replay "$R" main~1 main; eq "S6 three arguments: rc, calls" "$RC $(calls)" "2 1"

echo "review-send-money.bh-11929: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
