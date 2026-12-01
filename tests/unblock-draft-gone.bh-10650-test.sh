#!/bin/bash
# tests/unblock-draft-gone.bh-10650-test.sh — BH-10650: the queue collector
# drops a draft the batch_failure tool calls gone (one UBQ_GONE log line, no
# record, no card, no model call), and a per-draft unreadable batch_failure is
# ONE record per reason with a count, not one record (and card) per draft.
#
#   G1  the tool replies {gone:true} for a red-batch draft: 0 records, 1
#       UBQ_GONE line, rc 0. G1t: a bin/unblock.sh tick on a gone reply that
#       also carries the failed batch makes 0 claims, 0 model calls and logs
#       UBQ_GONE (the drop comes before the record build).
#   G2  near miss: the same red batch with gone:false gives the normal U1
#       decision for the culprit.
#   G3  the tool fails tool-error:github_http_404 (no gone): still the BH-8748
#       token-refused record, not dropped.
#   G4  three drafts fail tool-error:github_http_500: 1 record, subject
#       queue:<repo>:batch_failure:tool-error:github_http_500, count 3, drafts
#       [9001,9002,9003], input batch_failure:9001.
#   G5  two reasons over three drafts: 2 records, counts 2 and 1.
#   G6  rules mode on G4: 1 U12 decision key for the three drafts, keyed on
#       head "window:2026-10-28T00:00:00Z" (the UTC day bucket of
#       UNBLOCK_UNREAD_BUCKET_H 24, not the null-head fallback key).
#   G7  a lane defect (tool missing) gives the seam record and no aggregate.
#   G8  same reason in one bucket: the set {9001} growing to {9001,9002},
#       shrinking back, or moving to other drafts {9002,9003} keeps ONE U12
#       key (one card per cause, the lead's BLOCK on 9a8763b0); the same
#       reason in the next UTC day is a new key (a lasting cause is not 180
#       days of silence); a bucket of 1 h splits 12:00 from 13:00.
#
# The scratch harness, fake tool, gh stub and tick driver are the ones of
# tests/unblock-seam-defect.bh-8748-test.sh; the fake tool adds a
# "gone:<reason>" mode. 0 network calls.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/unblock-draft-gone.bh-10650-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
no() { FAIL=$((FAIL + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "want '$3' got '$2'"; fi; }

FX="$SRC/tests/fixtures/unblock"
RULES="$SRC/catalog/unblock-rules.d"
R=example-org/cromford
R2=example-org/other-repo
NOW=2026-10-28T12:00:00Z

mkcase() { # mkcase <name> -> prints the case dir
  local C="$T/$1" lib
  mkdir -p "$C/h/mcp/tools" "$C/h/mcp/lib" "$C/bin" "$C/h/logs" "$C/h/state" "$C/h/bin"
  for lib in bin/lib/unblock/collectors/queue.sh bin/lib/unblock/rules.sh bin/lib/gh-rest.sh \
             bin/lib/unblock/card.sh bin/lib/unblock/seam-defect.sh; do
    [ -e "$SRC/$lib" ] || continue
    ( cd "$SRC" && scratch_install_closure "$lib" "$C/h" ) >/dev/null || return 1
  done
  cp "$SRC/mcp/lib/config.mjs" "$C/h/mcp/lib/config.mjs"
  cat > "$C/h/mcp/tools/batch-failure.mjs" <<'JS'
import { readFileSync, appendFileSync } from 'node:fs';
appendFileSync(process.env.BF_LOG, 'import\n');
const text = (t) => [{ type: 'text', text: t }];
export const tools = [{
  name: 'batch_failure', kind: 'read', inputSchema: { type: 'object' },
  handler: async (a, ctx) => {
    const e = process.env;
    const tok = e.HARNESS_MCP_GITHUB_TOKEN ? (e.HARNESS_MCP_GITHUB_TOKEN === 'fixture-token' ? 'fixture' : 'other') : 'none';
    appendFileSync(e.BF_LOG, `call ${a.repo} ${a.draft} console_eq=${e.HARNESS_CONSOLE_URL === e.CONSOLE_URL} url=${ctx.cfg.url} token=${tok}\n`);
    if (!e.HARNESS_MCP_GITHUB_TOKEN) {
      return { content: text('github_auth_not_configured'), isError: true };
    }
    const fx = JSON.parse(readFileSync(e.GH_FX, 'utf8'));
    const mode = (fx.bf_mode || {})[String(a.draft)] || '';
    if (mode.startsWith('gone:')) {
      const g = { gone: true, repo: a.repo, draft: a.draft, reason: mode.slice(5) };
      return { content: text(JSON.stringify(g)), structuredContent: g };
    }
    if (mode.startsWith('error:')) {
      return { content: text(mode.slice(6)), isError: true };
    }
    const v = fx.batch_failure[String(a.draft)];
    if (!v) return { content: text('no such draft'), isError: true };
    if (mode === 'array') return { content: text('[]'), structuredContent: [v] };
    return { content: text(JSON.stringify(v)), structuredContent: v };
  },
}];
JS
  # The App token mint: logs its args beside itself, prints a fixture token
  # unless tok-empty exists. No network.
  cat > "$C/h/bin/gh-token.sh" <<'SH'
#!/bin/bash
d=$(cd "$(dirname "$0")/.." && pwd)
echo "$*" >> "$d/tok.log"
[ -e "$d/tok-empty" ] || echo fixture-token
SH
  cat > "$C/bin/gh" <<'SH'
#!/bin/bash
m=GET; p=
while [ $# -gt 0 ]; do
  case "$1" in api|-i) ;; -X) m="$2"; shift ;; -H) shift ;; *) p="$1" ;; esac
  shift
done
echo "$m $p" >> "$GH_LOG"
if [ "$m" != GET ]; then printf 'HTTP/2 405\r\n\r\n{"message":"fixture: writes refused"}\n'; exit 1; fi
if jq -e --arg p "$p" '.gh | has($p)' "$GH_FX" >/dev/null; then
  printf 'HTTP/2 200\r\ncontent-type: application/json\r\n\r\n'; jq -c --arg p "$p" '.gh[$p]' "$GH_FX"; exit 0
fi
printf 'HTTP/2 404\r\ncontent-type: application/json\r\n\r\n{"message":"Not Found"}\n'; exit 1
SH
  # The one sanctioned alert writer, as a stub: appends its text, or fails
  # when alert-fail exists.
  cat > "$C/h/bin/alert-line.sh" <<'SH'
#!/bin/bash
d=$(cd "$(dirname "$0")/.." && pwd)
[ -e "$d/alert-fail" ] && exit 1
echo "$*" >> "$d/logs/ALERTS.log"
SH
  chmod +x "$C/bin/"* "$C/h/bin/gh-token.sh" "$C/h/bin/alert-line.sh"
  jq -n '[range(1;22)] | map({key: "G\(.)", value: {title: "fixture guardrail G\(.)"}}) | from_entries' > "$C/cites.json"
  : > "$C/gh.log"; : > "$C/bf.log"; : > "$C/h/tok.log"; : > "$C/h/logs/ALERTS.log"
  # The driver: what the lane runs, sourced in a clean shell.
  cat > "$C/drive.sh" <<'SH'
#!/bin/bash
. "$HARNESS/bin/lib/gh-rest.sh" || exit 9
. "$HARNESS/bin/lib/unblock/collectors/queue.sh" || exit 9
vd_standing() { local l; l=$(jq -r --arg k "$1#$2 $3" '.verdicts[$k] // empty' "$GH_FX"); [ -n "$l" ] || return 1; printf '%s\n' "$l"; }
mc_attempt_has() { jq -e --arg l "$1" '(.attempts // []) | index($l) != null' "$GH_FX" >/dev/null; }
mc_requeued_mark() { jq -r --arg k "$1 $2" '(.requeued // {})[$k] // empty' "$GH_FX"; }
setting_get() { local v; v=$(jq -r --arg k "$1" '(.settings // {})[$k] // empty' "$GH_FX"); [ -n "$v" ] || return 2; printf '%s' "$v"; }
ubt_log() { printf '%s\n' "$*" >> "$CASE/ubt.log"; }
if [ "${3:-}" = rules ]; then
  . "$HARNESS/bin/lib/unblock/rules.sh" || exit 9
  ub_collect_queue "$1" "$2" | tee "$CASE/stalls.jsonl" | ub_rules_eval "$RULES" > "$CASE/decisions.jsonl"
else
  ub_collect_queue "$1" "$2" > "$CASE/stalls.jsonl"
fi
SH
  printf '%s' "$C"
}

# seed <case dir> [jq transform]: three closed mergify drafts 9001-9003 on both
# slugs, each a passed batch, and empty open lists.
seed() {
  jq -n --arg now "$NOW" --arg r "$R" --arg r2 "$R2" '
    def drafts: [range(9001; 9004) | {number: ., user: {login: "mergify[bot]"},
      head: {ref: "mergify/merge-queue/\(.)abc"}, merged_at: null, closed_at: "2026-10-28T10:00:00Z"}];
    def closed($s): "repos/\($s)/pulls?state=closed&sort=updated&direction=desc&per_page=100";
    def open($s): "repos/\($s)/pulls?state=open&per_page=100";
    {now: $now,
     gh: {(closed($r)): drafts, (closed($r2)): drafts, (open($r)): [], (open($r2)): []},
     batch_failure: ([range(9001; 9004) | {key: "\(.)", value: {batch_state: "passed", complete: true, prs: []}}] | from_entries),
     bf_mode: {}}' | jq "${2:-.}" > "$1/fx.json"
}

# collect <case dir> [slug] [rules]: the collector under `env -i` with only the
# lane's normal env.
collect() {
  local C="$1" slug="${2:-$R}" now
  now=$(date -u -d "$(jq -r .now "$C/fx.json")" +%s)
  # shellcheck disable=SC2086 # CASE_GH_URL is one word or empty, by design
  env -i PATH="$C/bin:$PATH" HOME="$C" HARNESS="$C/h" CONSOLE_URL=http://192.0.2.10 \
    ${CASE_GH_URL:+HARNESS_MCP_GITHUB_URL=$CASE_GH_URL} \
    GH_FX="$C/fx.json" GH_LOG="$C/gh.log" BF_LOG="$C/bf.log" TMPDIR="$C" GH_ETAG=0 \
    UNBLOCK_NOW="$now" ${UNBLOCK_UNREAD_BUCKET_H:+UNBLOCK_UNREAD_BUCKET_H=$UNBLOCK_UNREAD_BUCKET_H} CASE="$C" RULES="$RULES" UNBLOCK_CITES_FILE="$C/cites.json" \
    bash "$C/drive.sh" cromford "$slug" "${3:-}" 2> "$C/collect.err"
  echo $? > "$C/rc"
}
unread() { jq -c 'select(.kind == "queue-unreadable")' "$1/stalls.jsonl"; }
calls() { grep -c '^call ' "$1/bf.log"; }

# tickrun <case dir>: one bin/unblock.sh tick in shadow on the case fixture; sets TL to the tick line.
tickrun() {
  local C="$1" S TNOW
  for S in bin/unblock.sh bin/fleet-conf.sh bin/jobs-client.sh; do
  ( cd "$SRC" && scratch_install_closure "$S" "$C/h" ) >/dev/null || no "F4 setup: closure $S"
  done
  mkdir -p "$C/h/catalog/unblock-rules.d" "$C/col" "$C/h/env"
  cp "$RULES"/*.json "$C/h/catalog/unblock-rules.d/"
  # scratch-closure-allow: places the already-installed queue collector into the UNBLOCK_COLLECTORS_DIR seam the tick reads; the closure itself comes from scratch_install_closure above
  cp "$C/h/bin/lib/unblock/collectors/queue.sh" "$C/col/queue.sh"
  : > "$C/h/env/global.env"
  printf 'cromford example-org/cromford - - 3 hub 192.0.2.10\n' > "$C/h/fleet.conf"
  TNOW=$(date -u -d "$NOW" +%s)
  jq -nc --argjson fa "$TNOW" '{fetched_at: $fa, values: {"unblock.project.cromford.mode": "shadow", "unblock.enabled": "1"}, seeded: {}}' \
  > "$C/h/state/settings-cache.json"
  cat > "$C/fx.sh" <<'SH'
setting_get() {
  case "$1" in unblock.enabled) printf 1; return 0 ;; esac
  return 2
}
lane_gate_or_exit() { return 0; }
lane_env_apply() { return 0; }
_jobs_req() {
  printf '%s %s %s\n' "$1" "$2" "${3:-}" >> "$JOBS_LOG"
  case "$1 $2" in
    "POST /api/unblock/decisions/claim") printf '{"claimed":true,"id":1}'; return 0 ;;
    "POST /api/unblock/decisions/record") printf '{"ok":true}'; return 0 ;;
  esac
  return 1
}
vd_standing() { return 1; }
mc_attempt_has() { return 1; }
mc_requeued_mark() { return 0; }
SH
  : > "$C/jobs.log"; : > "$C/model.log"
  printf '#!/bin/bash\necho "model $*" >> "%s"\n' "$C/model.log" > "$C/bin/claude"; chmod +x "$C/bin/claude"
  ( env -i PATH="$C/bin:$PATH" HOME="$C" HARNESS="$C/h" CONSOLE_URL=http://192.0.2.10 GH_FX="$C/fx.json" GH_LOG="$C/gh.log" \
    BF_LOG="$C/bf.log" JOBS_LOG="$C/jobs.log" GH_ETAG=0 TMPDIR="$C" UNBLOCK_NOW="$TNOW" UB_NOW="$TNOW" \
    UNBLOCK_FIXTURE="$C/fx.sh" UNBLOCK_COLLECTORS_DIR="$C/col" HARNESS_TEST_SANDBOX=1 LANE_GATE_DISABLE=1 \
    LANE_GATE_NOW="$TNOW" LANE_GATE_CACHE_S=60 UNBLOCK_TIMED=1 JOBS_URL= HARNESS_SECRET= \
    bash "$C/h/bin/unblock.sh" tick --project cromford ) > "$C/tick.out" 2>&1
  TL=$(grep ' tick cromford mode=' "$C/h/logs/unblock.log" 2>/dev/null | tail -n1)
}

# ---------------------------------------------------------------- G1
# The 7699 fixture: a FAILED batch with culprit #7617 (U1 when it is read).
C=$(mkcase g1) || exit 1
jq '.bf_mode = {"7699": "gone:draft_not_found"}' "$FX/batch-7699.json" > "$C/fx.json"; collect "$C" "$R" rules
check "G1 rc 0" "$(cat "$C/rc")" "0"
check "G1 0 stall records" "$(grep -c . "$C/stalls.jsonl")" "0"
check "G1 0 decisions" "$(grep -c . "$C/decisions.jsonl")" "0"
check "G1 one UBQ_GONE line" "$(grep -c "^UBQ_GONE $R draft 7699 (draft_not_found)\$" "$C/ubt.log" 2>/dev/null)" "1"
# G1t: gone:true on a reply that ALSO carries the failed batch (culprit #7617),
# so the drop must come before the record build, or a card follows.
C=$(mkcase g1t) || exit 1
jq '.batch_failure["7699"] += {gone: true, reason: "draft_not_found"}' "$FX/batch-7699.json" > "$C/fx.json"
# The tick's clock is the fixture's, or the drafts window drops 7699 unread.
NOW_SAVE=$NOW; NOW=$(jq -r .now "$C/fx.json"); tickrun "$C"; NOW=$NOW_SAVE
check "G1t the tick read draft 7699 (1 tool call)" "$(calls "$C")" "1"
case "$TL" in *" records=0 "*) ok "G1t tick: records=0" ;; *) no "G1t tick: records=0" "$TL $(head -c 600 "$C/tick.out")" ;; esac
check "G1t no claim (no card)" "$(grep -c 'claim' "$C/jobs.log")" "0"
check "G1t 0 model calls" "$(wc -l < "$C/model.log" | tr -d ' ')" "0"
check "G1t the tick log carries UBQ_GONE" "$(grep -c "UBQ_GONE $R draft 7699 (draft_not_found)" "$C/h/logs/unblock.log")" "1"

# ---------------------------------------------------------------- G2
C=$(mkcase g2) || exit 1
jq '.batch_failure["7699"].gone = false' "$FX/batch-7699.json" > "$C/fx.json"; collect "$C" "$R" rules
check "G2 gone:false: U1 for the culprit #7617" \
  "$(jq -rs --arg s "$R#7617" 'map(select(.subject == $s)) | map(.rule_id) | join(",")' "$C/decisions.jsonl")" "U1-batch-culprit"
check "G2 no UBQ_GONE line" "$(cat "$C/ubt.log" 2>/dev/null | grep -c UBQ_GONE)" "0"

# ---------------------------------------------------------------- G3
C=$(mkcase g3) || exit 1; seed "$C" '.bf_mode["9002"] = "error:github_http_404"'; collect "$C"
check "G3 a 404 with no gone: the token-refused record stays" \
  "$(unread "$C" | jq -sc 'map([.reason, .lane_defect, .drafts])')" '[["token-refused:github_http_404",true,[9002]]]'
check "G3 no UBQ_GONE line" "$(cat "$C/ubt.log" 2>/dev/null | grep -c UBQ_GONE)" "0"

# ---------------------------------------------------------------- G4
C=$(mkcase g4) || exit 1
seed "$C" '.bf_mode = {"9001": "error:github_http_500", "9002": "error:github_http_500", "9003": "error:github_http_500"}'; collect "$C"
check "G4 three drafts, one reason: ONE record" "$(unread "$C" | wc -l | tr -d ' ')" "1"
check "G4 subject has the reason, not a draft number" "$(unread "$C" | jq -r .subject)" "queue:$R:batch_failure:tool-error:github_http_500"
check "G4 count, drafts, input, reason, no lane_defect" \
  "$(unread "$C" | jq -c '[.count, .drafts, .input, .reason, (.lane_defect // "absent"), .subject_kind]')" \
  '[3,[9001,9002,9003],"batch_failure:9001","tool-error:github_http_500","absent","lane"]'
check "G4 3 tool calls (every draft read)" "$(calls "$C")" "3"

# ---------------------------------------------------------------- G5
C=$(mkcase g5) || exit 1
seed "$C" '.bf_mode = {"9001": "error:github_http_500", "9002": "array", "9003": "error:github_http_500"}'; collect "$C"
check "G5 two reasons: 2 records, counts 2 and 1" \
  "$(unread "$C" | jq -sc 'map([.reason, .count, .drafts])')" \
  '[["tool-error:github_http_500",2,[9001,9003]],["bad-output",1,[9002]]]'

# ---------------------------------------------------------------- G6
C=$(mkcase g6) || exit 1
seed "$C" '.bf_mode = {"9001": "error:github_http_500", "9002": "error:github_http_500", "9003": "error:github_http_500"}'
collect "$C" "$R" rules
check "G6 rules mode: 1 U12 decision for the 3 drafts" \
  "$(jq -sc 'map(select(.rule_id == "U12")) | length' "$C/decisions.jsonl")" "1"
check "G6 U12 keys on the record's head (window:<UTC day>), not the null-head fallback" \
  "$(jq -sc 'map([.head, (.matched_rule // "keyed")])' "$C/decisions.jsonl")" '[["window:2026-10-28T00:00:00Z","keyed"]]'
check "G6 one decision key" "$(jq -r '.decision_key // empty' "$C/decisions.jsonl" | sort -u | grep -c .)" "1"

# ---------------------------------------------------------------- G7
C=$(mkcase g7) || exit 1; seed "$C"; rm -f "$C/h/mcp/tools/batch-failure.mjs"; collect "$C"
check "G7 lane defect: only the seam record, no aggregate" \
  "$(unread "$C" | jq -sc 'map([.reason, .lane_defect, (.count // "absent")])')" '[["tool-missing",true,"absent"]]'

# ---------------------------------------------------------------- G8
g8key() { # g8key <case name> <fx jq filter> [bucket h]: the U12 decision key of one rules-mode tick
  local C; C=$(mkcase "$1") || return 1
  seed "$C" "$2"; UNBLOCK_UNREAD_BUCKET_H="${3:-}" collect "$C" "$R" rules
  jq -r 'select(.rule_id == "U12") | .decision_key // empty' "$C/decisions.jsonl"
}
# later(<iso now>): move the tick and every draft's closed_at so the drafts
# stay inside UNBLOCK_BATCH_WINDOW_H
later() { printf '.now = "%s" | .gh |= map_values(if type == "array" then map(.closed_at = "%s") else . end)' "$1" "$2"; }
E5='"error:github_http_500"'
K1=$(g8key g8a ".bf_mode = {\"9001\": $E5}")
K2=$(g8key g8b ".bf_mode = {\"9001\": $E5, \"9002\": $E5}")
K3=$(g8key g8c ".bf_mode = {\"9002\": $E5, \"9003\": $E5}")
K4=$(g8key g8d ".bf_mode = {\"9001\": $E5}")
K5=$(g8key g8e "$(later 2026-10-29T03:00:00Z 2026-10-29T01:00:00Z) | .bf_mode = {\"9001\": $E5, \"9002\": $E5}")
K6=$(g8key g8f "$(later 2026-10-28T13:00:00Z 2026-10-28T11:00:00Z) | .bf_mode = {\"9001\": $E5}" 1)
K7=$(g8key g8g ".bf_mode = {\"9001\": $E5}" 1)
check "G8 tick 1 has one U12 key" "$(printf '%s\n' "$K1" | grep -c .)" "1"
check "G8 tick 2 has one U12 key" "$(printf '%s\n' "$K2" | grep -c .)" "1"
check "G8 the set grows {9001} -> {9001,9002}: the same key" "$K2" "$K1"
check "G8 the set moves to other drafts {9002,9003}: the same key" "$K3" "$K1"
check "G8 the set shrinks back to {9001}: the same key" "$K4" "$K1"
check "G8 the next UTC day, same reason: a new key" "$(printf '%s\n%s\n' "$K1" "$K5" | sort -u | grep -c .)" "2"
check "G8 bucket knob 1 h: 12:00 and 13:00 are 2 keys" "$(printf '%s\n%s\n' "$K6" "$K7" | sort -u | grep -c .)" "2"
check "G8 bucket knob 1 h: one key per tick" "$(printf '%s\n%s\n' "$K6" "$K7" | grep -c .)" "2"

echo "unblock-draft-gone: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
