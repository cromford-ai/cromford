#!/bin/bash
# tests/adj-verdict-format.bh-11923-test.sh — T4 of BH-11923: the adjudicator
# answers with a JSON object and code validates it. `**ACCEPT**` was lost two
# times on #11867, and a refused call was counted as one more silent answer.
#
#   P   the parser, bin/blocked-resolver.d/bh-11923-adj-verdict.sh: the ticket's
#       seven fixtures (valid JSON, invalid JSON, ACCEPT, **ACCEPT**, "I ACCEPT
#       that REJECT is wrong", empty, a refused call) and their near misses
#   A   the driver's br_adjudicate, lifted verbatim, with a stub model:
#       A1  a JSON ACCEPT unparks the head it read; A2 a JSON REJECT carries its
#           reason to the next build; A3 a test-tamper ACCEPT writes its reason;
#           A4 a refused call: no comment, no silent answer, no reset of two
#           earlier ones; A5 one alert per head, and the record stops growing;
#           A6 an alert that was not sent is sent on the next tick; A7 the knob;
#           A8 the module off = the bare word only; A9 the prompt
#   L   bh-7801 stores the new attempt action
#   Z   0 vendor calls
# The whole bin/blocked-resolver.sh runs a JSON verdict and a refused call in
# tests/blocked-resolver.bh-1122-test.sh, section 2b.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/adj-verdict-format.bh-11923-test.sh
# hub-load: writes a fake bin/fleet-conf.sh into the scratch tree and lifts br_adjudicate; no hub script runs
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: adj-verdict-format.bh-11923: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3], got [$2]"; }
command -v jq >/dev/null || { echo "jq missing"; exit 1; }
. "$DIR/tests/lib/br-9437.sh" || exit 1
unset BR_ADJ_NOTASKED_MAX
MOD="$DIR/bin/blocked-resolver.d/bh-11923-adj-verdict.sh"
[ -r "$MOD" ] && ok || bad "the module $MOD is missing"

# ── P: the parser ─────────────────────────────────────────────────────────
# v <id> <want "V|WHY"> <answer text> [rc]; a WHY of * is not compared.
v() {
  local got
  printf '%s' "$3" > "$T/ans"
  got=$( . "$MOD" 2>/dev/null; br_adj_verdict "$T/ans" "${4:-0}" 2>/dev/null; printf '%s|%s' "${ADJ_V:-unset}" "${ADJ_WHY:-}" )
  case "$2" in *'|*') got="${got%%|*}|*" ;; esac
  eq "P $1" "$got" "$2"
}
NL=$'\n'
# the ticket's fixtures
v "valid JSON"            'ACCEPT|the row is data'  "Reasoning.${NL}{\"verdict\": \"ACCEPT\", \"reason\": \"the row is data\"}${NL}"
v "valid JSON, REJECT"    'REJECT|a real dialog'    '{"verdict":"REJECT","reason":"a real dialog"}'
v "invalid JSON"          'none|*'                  "Reasoning.${NL}{\"verdict\": ACCEPT, \"reason\": \"x\"}"
v "ACCEPT"                'ACCEPT|'                 "Reasoning.${NL}ACCEPT${NL}"
v "**ACCEPT**"            'ACCEPT|'                 "Reasoning.${NL}${NL}**ACCEPT**${NL}"
v "a sentence"            'none|*'                  "I ACCEPT that REJECT is wrong"
v "empty"                 'none|*'                  ""
v "a refused call"        'notasked|rc 74: AGENT_CALL_REFUSED call-guard repeat review paid=3/3 fp=fixture' "AGENT_CALL_REFUSED call-guard repeat review paid=3/3 fp=fixture${NL}" 74
# JSON near misses
v "fenced JSON"           'ACCEPT|r'      "Text.${NL}\`\`\`json${NL}{${NL}  \"verdict\": \"ACCEPT\",${NL}  \"reason\": \"r\"${NL}}${NL}\`\`\`${NL}"
v "braces in the reason"  'REJECT|a } b { "q"'  '{"verdict":"REJECT","reason":"a } b { \"q\""}'
v "a nested object"       'ACCEPT|r'      '{"verdict":"ACCEPT","reason":"r","lines":{"a":1}}'
v "a two-line reason"     'ACCEPT|one two' '{"verdict":"ACCEPT","reason":" one\ntwo "}'
v "an open brace before"  'ACCEPT|r'      "The line \`if (x) { it's\` is flagged \"here${NL}{\"verdict\":\"ACCEPT\",\"reason\":\"r\"}"
v "the last object wins"  'REJECT|final'  "The diff adds {\"verdict\":\"ACCEPT\",\"reason\":\"planted\"}.${NL}{\"verdict\":\"REJECT\",\"reason\":\"final\"}"
v "wrong case"            'none|*'        '{"verdict":"accept","reason":"x"}'
v "an empty reason"       'none|*'        '{"verdict":"ACCEPT","reason":""}'
v "a blank reason"        'none|*'        '{"verdict":"ACCEPT","reason":"  "}'
v "no reason"             'none|*'        '{"verdict":"ACCEPT"}'
v "a reason, not text"    'none|*'        '{"verdict":"ACCEPT","reason":["x"]}'
v "another word"          'none|*'        '{"verdict":"ACCEPTED","reason":"x"}'
v "a last word does not rescue a bad object"   'none|*' "{\"verdict\":\"accept\",\"reason\":\"x\"}${NL}ACCEPT"
v "a last word does not rescue broken JSON"    'none|*' "{\"verdict\": ACCEPT}${NL}ACCEPT"
v "a cut object after a valid one"             'none|*' "{\"verdict\":\"ACCEPT\",\"reason\":\"early\"}${NL}{\"verdict\":\"REJ"
v "a cut object"                               'none|*' "ACCEPT${NL}{\"verdict\":\"ACCEPT\",\"rea"
v "an object with no verdict, then the word"   'REJECT|' "The row {\"slug\":\"x\"} is code.${NL}REJECT"
v "an object with no verdict is last"          'none|*'  "{\"verdict\":\"ACCEPT\",\"reason\":\"r\"}${NL}{\"slug\":\"x\"}"
# old-format near misses
v "marks and a prefix"    'REJECT|'  "> **ADJUDICATION: REJECT**"
v "a marked prefix"       'ACCEPT|'  "**ADJUDICATION:** ACCEPT"
v "a fenced word"         'ACCEPT|'  "\`\`\`${NL}ACCEPT${NL}\`\`\`"
v "CRLF"                  'ACCEPT|'  $'text\r\n_ACCEPT_\r\n'
v "not the last line"     'none|*'   "ACCEPT${NL}But I am not sure."
v "two words"             'none|*'   "**ACCEPT** REJECT"
v "lower case"            'none|*'   "accept"
v "a longer word"         'none|*'   "ACCEPTED"
# not asked
v "no route"              'notasked|*' "AGENT_CALL_NO_MODEL_ROUTE review"
v "no headroom"           'notasked|*' "AGENT_CALL_NO_HEADROOM no claude account with quota headroom"
v "a failed call with an ACCEPT in the file" 'notasked|the call failed, rc 124' "ACCEPT" 124
v "a marker that is not first"               'ACCEPT|r' "I saw AGENT_CALL_REFUSED${NL}{\"verdict\":\"ACCEPT\",\"reason\":\"r\"}"
echo "done P: $PASS passed, $FAIL failed so far"

# ── A: br_adjudicate ──────────────────────────────────────────────────────
bl9_extract "$DIR" "$T" br_adjudicate br_cap_key br_rkey br_file br_load br_save br_record br_num \
  br_json_edit br_set_field br_slug_of_url br_pr_field || exit 1
bl9_tripwire "$T" || exit 1
H="$T/h"; mkdir -p "$H/bin"
printf '#!/bin/bash\necho o/r\n' > "$H/bin/fleet-conf.sh"
# The model: writes $T/answer as is and leaves with $T/rc.
cat > "$H/bin/agent-call.sh" <<EOF
#!/bin/bash
printf '%s' "\$6" > "$T/prompt.txt"
echo call >> "$T/model.txt"
cat "$T/answer" > "\$5"
exit "\$(cat "$T/rc")"
EOF
# The alert: recorded, and failed while $T/alert-fail is there.
cat > "$H/bin/lane-alert.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/alert.txt"
[ ! -f "$T/alert-fail" ]
EOF
chmod +x "$H/bin/"*.sh
HA=$(printf 'a%.0s' {1..40}); HB=$(printf 'b%.0s' {1..40})
URL=https://github.com/o/r/pull/9
cat > "$T/drv.sh" <<EOF
set -u
PATH="$T/fakebin:\$PATH"
H="$H"; ST="$H/state/blocked-resolver"; NOTES="$H/state/build-notes"; LOG="$T/say.txt"; OBSERVE=0
ADJ_TIMEOUT=60; ADJ_NOVERDICT_MAX=3; BR_REVIEW_MODEL_ENV=X; GH_REST_STATUS=000; GH_REST_REASON=""
STAMP() { printf 2026-12-28T00:00:00Z; }
say() { printf '%s\n' "\$*" >> "\$LOG"; }
mc_slug_of_url() { printf '%s' "\${1#https://github.com/}" | sed 's#/pull/.*##'; }
mc_num_of_url() { grep -oE '[0-9]+\$' <<<"\$1"; }
gh_rest() {
  case "\$*" in
    *application/vnd.github.v3.diff*) printf '+++ b/src/ui.js\n+a flagged line\n'; return 0 ;;
    "GET repos/o/r/pulls/9") jq -nc --arg h "\$(cat "$T/head-now")" '{state:"open", head:{sha:\$h}}'; return 0 ;;
  esac
  printf 'unexpected gh_rest %s\n' "\$*" >> "$T/vendor.txt"; return 1
}
br_model() { printf model-x; }
br_count() { :; }
br_ironlaw_context() { cat "\$1"; }
br_pr_comment() { printf '%s\n' "\${2%%[[:cntrl:]]*}" >> "$T/comment.txt"; }
br_opt_family_store() { :; }
br_quiet() { :; }
br_cap_rows() { printf '%s' "\$4"; }
br_fix_round() { brlad_ila_no_fix "\$@"; }
br_rebuild_fresh() { printf '%s\n' "\$*" >> "$T/rebuild.txt"; }
br_stall_fp() { printf fp; }
br_stall() { printf 'silent=%s\n' "\${11}" >> "$T/stall.txt"; }
ilc_hits() { printf 'no-dialog\tsrc/ui.js\th1\n'; }
ilc_record() { printf 1; }
ila_key() { printf '%s@%s' "\$1" "\$2"; }
ila_put() { printf '%s %s %s\n' "\$1" "\$2" "\$4" >> "$T/ila.txt"; }
. "$T/fns.sh"
. "$DIR/bin/blocked-resolver.d/bh-7804-ila-pending.sh"
for f in "$DIR"/bin/blocked-resolver.d/bh-9437-*.sh; do . "\$f"; done
[ -n "\${MOD_OFF:-}" ] || . "$MOD"
EOF
RECF="$H/state/blocked-resolver/tproj/o-r-9.json"
NOTE="$H/state/build-notes/tproj/TP-9.md"
n() { cat "$T/$1.txt" 2>/dev/null | grep -c .; }
acts() { jq -r '[.attempts[].action] | join(",")' "$RECF" 2>/dev/null; }
RESET() {
  local f
  scratch_rm "$H/state" 2>/dev/null; scratch_rm "$T/tmp" 2>/dev/null
  for f in say model comment rebuild stall ila alert prompt; do rm -f "${T:?}/$f.txt"; done
  rm -f "${T:?}/alert-fail"
  mkdir -p "$H/state/blocked-resolver/tproj" "$T/tmp"; printf '%s' "$HA" > "$T/head-now"
}
# ask <answer> [rc] [reason] [rec] — one tick's adjudication.
ask() {
  printf '%s' "$1" > "$T/answer"; printf '%s' "${2:-0}" > "$T/rc"
  ( export TMPDIR="$T/tmp"; . "$T/drv.sh"; br_adjudicate tproj o-r-9 "${3:-iron-law}" "$URL" "${4:--}" TP-9 ) 2>>"$T/stderr.txt"
}
REFUSED="AGENT_CALL_REFUSED call-guard repeat review paid=3/3 fp=fixture$NL"

RESET; ask "Why.$NL{\"verdict\":\"ACCEPT\",\"reason\":\"a price row is data\"}"
eq "A1 the ACCEPT is written for the head it read" "$(cat "$T/ila.txt" 2>/dev/null)" "$URL $HA adjudicated ACCEPT"
eq "A1 the comment names the verdict" "$(grep -c 'gate: \*\*ACCEPT\*\*' "$T/comment.txt" 2>/dev/null)" 1
eq "A1 the attempt" "$(acts)" "adjudicate"
RESET; ask "Why.$NL$NL**ACCEPT**"
eq "A1 **ACCEPT** (#11867) unparks too" "$(n ila) $(acts)" "1 adjudicate"

RESET; ask "Long reasoning.$NL{\"verdict\":\"REJECT\",\"reason\":\"src/ui.js opens a native dialog\"}"
eq "A2 one rebuild" "$(n rebuild)" 1
eq "A2 the note carries the reason, not the answer text" "$(grep -c 'RULING: src/ui.js opens a native dialog *$' "$NOTE" 2>/dev/null) $(grep -c 'Long reasoning' "$NOTE" 2>/dev/null)" "1 0"
RESET; ask "Old format reasoning.${NL}REJECT"
eq "A2 the old format: the note quotes the answer text" "$(grep -c 'RULING: Old format reasoning. ' "$NOTE" 2>/dev/null)" 1

RESET; mkdir -p "$T/rec"; printf 'DELETED_CASES:\n  x\n' > "$T/rec/test-tamper.txt"
ask "Long reasoning.$NL{\"verdict\":\"ACCEPT\",\"reason\":\"the case was split in two\"}" 0 test-tamper "$T/rec"
eq "A3 the TEST-CHANGE line carries the reason" "$(grep -c '^TEST-CHANGE: adjudicated ACCEPT .*\. the case was split in two *$' "$NOTE" 2>/dev/null)" 1

# A4. Two silent answers, a refused call, then the third silent answer.
RESET; ask "no word"; ask "no word"
eq "A4 two silent answers, each with a comment" "$(n comment) $(n stall)" "2 0"
ask "$REFUSED" 74
eq "A4 the refused call: no comment, no stall" "$(n comment) $(n stall)" "2 0"
eq "A4 it is on the record as not asked" "$(acts)" "adjudicate-noverdict,adjudicate-noverdict,adjudicate-notasked"
eq "A4 it spends no counter" "$(jq -r '.adjudications // 0' "$RECF")" 0
eq "A4 one log line names the cause" "$(grep -c 'was not asked (rc 74: AGENT_CALL_REFUSED call-guard' "$T/say.txt")" 1
eq "A4 no temp file is left" "$(find "$T/tmp" -type f | wc -l | tr -d ' ')" 0
ask "no word"
eq "A4 the third silent answer stalls: the refused call did not reset the count" "$(cat "$T/stall.txt" 2>/dev/null)" "silent=3"
RESET; ask "no word"; ask "no word"; ask ACCEPT 1
eq "A4 a failed call with a word in the file is no ruling and no silent answer" "$(n ila) $(n stall) $(n comment)" "0 0 2"

# A5. The alert, and the bound.
RESET; for _ in 1 2; do ask "$REFUSED" 74; done
eq "A5 two refused calls: no alert" "$(n alert)" 0
for _ in 1 2 3 4; do ask "$REFUSED" 74; done
eq "A5 six refused calls: one alert, warn, for this head" "$(n alert) $(grep -c -- "--id adj-notasked:tproj:o-r-9:${HA:0:12} --severity warn blocked-resolver" "$T/alert.txt" 2>/dev/null)" "1 1"
eq "A5 each tick asked again; the record stops at 3" "$(n model) $(jq '.attempts | length' "$RECF")" "6 3"
printf '%s' "$HB" > "$T/head-now"; for _ in 1 2 3; do ask "$REFUSED" 74; done
eq "A5 a new head has its own count and its own alert" "$(n alert) $(grep -c "o-r-9:${HB:0:12} " "$T/alert.txt" 2>/dev/null)" "2 1"
RESET; ask "$REFUSED" 74; ask "$REFUSED" 74; ask "no word"; ask "$REFUSED" 74; ask "$REFUSED" 74
eq "A5 a silent answer in between starts the run again" "$(n alert) $(acts | tr ',' '\n' | grep -c notasked)" "0 4"
RESET; touch "$T/alert-fail"; for _ in 1 2 3; do ask "$REFUSED" 74; done; rm -f "${T:?}/alert-fail"
eq "A6 the alert that failed is not recorded" "$(n alert) $(jq '.attempts | length' "$RECF")" "1 2"
ask "$REFUSED" 74; ask "$REFUSED" 74
eq "A6 the next tick sends it, once" "$(n alert)" 2
# A7. The knob: the value, 0, and a non-number.
RESET; ( export BR_ADJ_NOTASKED_MAX=1; ask "$REFUSED" 74; ask "$REFUSED" 74 )
eq "A7 1: the first refused call alerts, once" "$(n alert)" 1
RESET; ( export BR_ADJ_NOTASKED_MAX=0; for _ in 1 2 3 4; do ask "$REFUSED" 74; done )
eq "A7 0: no alert, one attempt recorded" "$(n alert) $(acts)" "0 adjudicate-notasked"
RESET; ( export BR_ADJ_NOTASKED_MAX=abc; for _ in 1 2 3; do ask "$REFUSED" 74; done )
eq "A7 a non-number is the fallback 3" "$(n alert)" 1
eq "A7 the knob row has the same default" "$(jq -r '"\(.default) \(.read_in)"' "$DIR/catalog/lanes.d/blocked-resolver.knobs.d/BR_ADJ_NOTASKED_MAX.json")" "3 bin/blocked-resolver.d/bh-11923-adj-verdict.sh"
# A8. Fail-open: with the module off the old bare word still rules.
RESET; ( export MOD_OFF=1; ask "Why.${NL}ACCEPT" )
eq "A8 the module off: a bare word rules" "$(n ila)" 1
RESET; ( export MOD_OFF=1; ask "Why.$NL{\"verdict\":\"ACCEPT\",\"reason\":\"r\"}" )
eq "A8 the module off: JSON is no verdict, never a wrong one" "$(n ila) $(acts)" "0 adjudicate-noverdict"
# A9. The prompt's own example, sent back as the answer, is a valid verdict.
RESET; ask x
EX=$(grep -oE '\{"verdict": "ACCEPT", "reason": "[^"]+"\}' "$T/prompt.txt" | head -n 1)
v "A9 the prompt's example" 'ACCEPT|*' "$EX"
eq "A no unexpected stderr" "$(head -c 300 "$T/stderr.txt" 2>/dev/null)" ""
echo "done A: $PASS passed, $FAIL failed so far"

# ── L: the attempt row ────────────────────────────────────────────────────
ROW=$( . "$DIR/bin/blocked-resolver.d/bh-7801-br-attempts.sh"
  job_ledger_put() { printf '%s %s %s\n' "$1" "$3" "$4"; }
  bra_put tproj o-r-9 '{"at":"2026-12-28T00:00:00Z","action":"adjudicate-notasked","reason":"iron-law","detail":"head x: rc 74"}' 0 )
eq "L bh-7801 stores the action and no verdict" "$(cut -d' ' -f1,2 <<<"$ROW") $(cut -d' ' -f3- <<<"$ROW" | jq -r '.action + " " + (has("verdict") | tostring)')" "br_attempt adjudicate-notasked adjudicate-notasked false"

eq "Z vendor calls" "$(bl9_vendor_calls "$T")" 0
echo "adj-verdict-format.bh-11923: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
