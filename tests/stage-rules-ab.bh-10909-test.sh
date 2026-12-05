#!/bin/bash
# tests/stage-rules-ab.bh-10909-test.sh — BH-10909 (slice C2 of BH-9048): the
# stage-rules A/B replay, bin/stage-rules-ab.sh, driven as the cron line runs it.
#
# Every case runs the SHIPPED script against a scratch HARNESS that holds fakes:
#   bin/agent-call.sh        writes $OUT, $OUT.rules (by project label) and a
#                            per-call cost.csv with the real header; logs each
#                            call; reads the ledger row of its own fp DURING the
#                            call. 0 vendor calls.
#   bin/lib/stage-rules.sh   a fake C1 resolver (sr_resolve) per (stage, label).
#   bin/lib/lane-model.sh    a fake lane_role_model.
#   bin/lib/gh-rest.sh       a fake gh_rest_comment that logs each post.
#   bin/alert-line.sh        appends one line to logs/ALERTS.log.
# and a real git repo under a scratch REPOS_ROOT for the recorded shas.
#
#   S1 S2       sample and sanitized inputs (Task 1)
#   P1 P2 P3    preflight (Task 2), with a fake resolver
#   P4          preflight with the REAL C1 resolver and the real seed row
#   A1          arm check on $OUT.rules
#   L1-L6       ledger, attempt before the call, dedup (Task 3)
#   C1 C2       per-call cost sink, header-name sums (Task 4)
#   B1          budget knob (Task 5)
#   D1 D2       decision table and report lines (Task 6)
#   R1 R2 R3    the one-time post (Task 7)
#   Y1          --dry-run (Task 9)
#   X1          exit codes
#   K1          registry defaults == script fallbacks
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/stage-rules-ab.bh-10909-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/jobs-schema.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$DIR/bin/stage-rules-ab.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
[ -n "${T:-}" ] && [ -d "$T" ] || { echo "FAIL: no scratch dir"; exit 1; }

HDR="ts,host,project,stage,runner,model,rc,duration_s,input_toks,output_toks,cache_read,cache_write,cost_usd,billing_mode,auth_fp,auth_account,session_id,row_source,result_usd,ticket,job_id,pr,run_id,note,lane_id,guard_fp"

# ── fixture ──────────────────────────────────────────────────────────────────
# fx <name> — a fresh world: H (harness), R (repos root), F (fake control dir),
# a git repo with commits SHA1..SHA4, and no build dirs yet.
fx() {
  W="$T/$1"; H="$W/h"; R="$W/repos"; F="$W/fake"
  mkdir -p "$H/bin/lib" "$H/logs" "$H/state" "$H/catalog" "$H/builds" "$R" "$F"
  cp "$DIR/catalog/review-always-block.tsv" "$H/catalog/"
  printf '%s\n' "$HDR" > "$H/logs/cost.csv"
  cat > "$H/bin/agent-call.sh" <<'EOF'
#!/bin/bash
STAGE=$1; PROJECT=$2; MODEL=$3; OUT=$5; PROMPT=$6
F="$SAB_FAKE"; key="$STAGE.$PROJECT"
st=$(jq -r '.outcome+" "+(.attempts|tostring)' "$HARNESS/state/stage-rules-ab/${AGENT_CALL_FP:-x}.json" 2>/dev/null)
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$STAGE" "$PROJECT" "$MODEL" "${AGENT_CALL_FP:-}" "$PWD" "$PROMPT" "$st" \
  "${AGENT_CALL_TOOLS:-}" "${AGENT_CALL_GUARD_STAGE:-}" >> "$F/calls.log"
printf '%s\n' "${AGENT_SYSTEM_APPEND:-}" > "$F/append.$key"
cp "${PROMPT#@}" "$F/prompt.$key" 2>/dev/null
rc=0; [ -f "$F/rc.$key" ] && rc=$(cat "$F/rc.$key")
# billed.<key>: a rung ran and billed, then the ladder exited 74-79 (refute finding 1).
case "$rc" in 7[4-9]) [ -f "$F/billed.$key" ] || exit "$rc" ;; esac
if [ -f "$F/rules.$key" ]; then
  r=$(cat "$F/rules.$key"); [ "$r" = none ] || printf '%s\n' "$r" > "$OUT.rules"
elif [ "$PROJECT" = cromford-ab-stage ]; then
  printf 'stage %s abcdef123456 /x/%s.md\n' "$STAGE" "$STAGE" > "$OUT.rules"
fi
if [ -f "$F/answer.$key" ]; then cat "$F/answer.$key" > "$OUT"
else printf 'SIZE: M\nKIND: infra\nVERDICT: APPROVE\n' > "$OUT"; fi
hdr=$(cat "$F/cost-header" 2>/dev/null || head -1 "$HARNESS/logs/cost.csv")
usd=$(cat "$F/cost" 2>/dev/null || echo 0.30)
B="$(dirname "$OUT")/cost.csv"
[ -f "$B" ] || printf '%s\n' "$hdr" > "$B"
printf '%s\n' "$hdr" | awk -F, -v p="$PROJECT" -v s="$STAGE" -v u="$usd" '{
  for (i=1;i<=NF;i++) { v=""
    if ($i=="project") v=p; else if ($i=="stage") v=s; else if ($i=="input_toks") v=1000
    else if ($i=="cache_read") v=200; else if ($i=="cache_write") v=30; else if ($i=="cost_usd") v=u
    else if ($i=="output_toks") v=777
    printf "%s%s", v, (i<NF?",":"\n") } }' >> "$B"
if [ -f "$F/live-row" ] && [ "$key" = review.cromford-ab-stage ]; then
  printf '%s\n' "$(head -1 "$HARNESS/logs/cost.csv")" | awk -F, '{
    for (i=1;i<=NF;i++) { v=""
      if ($i=="project") v="cromford"; else if ($i=="stage") v="review"
      else if ($i=="input_toks") v=99999; else if ($i=="cost_usd") v="9.99"
      printf "%s%s", v, (i<NF?",":"\n") } }' >> "$HARNESS/logs/cost.csv"
fi
exit "$rc"
EOF
  chmod +x "$H/bin/agent-call.sh"
  cat > "$H/bin/lib/stage-rules.sh" <<'EOF'
sr_resolve() {
  local f="$SAB_FAKE/sr.$1.$2" a
  if [ -f "$f" ]; then read -r SR_KIND SR_ON SR_REASON < "$f"
  elif [ "$2" = cromford-ab-stage ]; then SR_KIND=stage; SR_ON=1; SR_REASON=""
  else SR_KIND=full; SR_ON=0; SR_REASON=no-row; fi
  SR_REASON="${SR_REASON:-}"
  printf '%s %s\n' "$1" "$2" >> "$SAB_FAKE/sr.log"
}
EOF
  cat > "$H/bin/lib/lane-model.sh" <<'EOF'
lane_role_model() {
  [ -f "$SAB_FAKE/no-model" ] && return 75
  printf 'model-%s%s\n' "$1" "$(cat "$SAB_FAKE/model-suffix" 2>/dev/null)"
}
EOF
  cat > "$H/bin/lib/gh-rest.sh" <<'EOF'
gh_rest_comment() {
  printf '%s %s\n' "$1" "$2" >> "$SAB_FAKE/posts.log"
  cp "$3" "$SAB_FAKE/post-body"
  return "$(cat "$SAB_FAKE/post-rc" 2>/dev/null || echo 0)"
}
EOF
  cat > "$H/bin/alert-line.sh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$HARNESS/logs/ALERTS.log"
exit 0
EOF
  chmod +x "$H/bin/alert-line.sh"
  # c0 is `main`; c1..c4 sit on a side branch, so a build's review head has a
  # non-empty diff from main (the merge-base fallback of the diff base).
  git init -q -b work "$R/cromford"
  local i
  for i in 0 1 2 3 4; do
    printf '%s\n' "$i" > "$R/cromford/f.txt"
    git -C "$R/cromford" add f.txt
    git -C "$R/cromford" -c user.name=t -c user.email=t@t commit -qm "c$i"
    eval "SHA$i=\$(git -C \"\$R/cromford\" rev-parse HEAD)"
    [ "$i" = 0 ] && git -C "$R/cromford" branch main
  done
}
# mkb <name> <stamp> <review-sha> [collision-base] — one recorded build dir.
mkb() {
  local d="$H/builds/cromford-$1-$2"
  mkdir -p "$d"
  printf 'Plan ticket %s. Write the plan to %s/plan.md. Read %s/ticket-body.md.\n' "$1" "$d" "$d" > "$d/plan-run.txt.prompt"
  printf 'Review ticket %s. Read %s/plan.md and append findings to %s/review.md.\n' "$1" "$d" "$d" > "$d/review-run.txt.prompt"
  printf '%s\n' "$3" > "$d/review-head"
  [ -n "${4:-}" ] && printf '%s\n' "$4" > "$d/collision-base"
  printf 'OLD PLAN\n' > "$d/plan.md"; printf 'OLD SPEC\n' > "$d/spec.md"
  printf 'OLD REVIEW\nVERDICT: BLOCK\n' > "$d/review-run.txt"; printf 'x\n' > "$d/review-run.txt.json"
  printf 'OLD\n' > "$d/review.md"; printf 'x\n' > "$d/lead-review.md"; printf 'x\n' > "$d/RESULT"
  printf 'x\n' > "$d/plan-run.txt"; printf 'body\n' > "$d/ticket-body.md"; printf 'x\n' > "$d/COMMENTED"
  printf 'VERDICT: BLOCK\n' > "$d/security-review.md"; printf 'VERDICT: BLOCK\n' > "$d/refute-review.md"
  printf 'x\n' > "$d/pipeline.log"; printf 'KIND: infra\n' > "$d/kind.txt"; printf 'SIZE: M\n' > "$d/size-gate.txt"
  printf '%s' "$d"
}
# run [args…] — the shipped script, as cron runs it, inside world W.
run() {
  env HARNESS="$H" REPOS_ROOT="$R" SAB_FAKE="$F" STAGE_RULES_AB_N="${N:-1}" \
    ${EXTRA[@]+"${EXTRA[@]}"} bash "$SCRIPT" "$@" > "$W/out" 2> "$W/err"
  RC=$?; OUT=$(cat "$W/out")
}
calls() { [ -f "$F/calls.log" ] && wc -l < "$F/calls.log" | tr -d ' ' || echo 0; }
alerts() { [ -f "$H/logs/ALERTS.log" ] && wc -l < "$H/logs/ALERTS.log" | tr -d ' ' || echo 0; }
posts() { [ -f "$F/posts.log" ] && wc -l < "$F/posts.log" | tr -d ' ' || echo 0; }
ST() { printf '%s' "$H/state/stage-rules-ab"; }
ledger_n() { find "$(ST)" -maxdepth 1 -name '*.json' 2>/dev/null | wc -l | tr -d ' '; }
# row <stage> <label> -> the ledger file of that call (from the fake's log)
row() { local fp; fp=$(awk -F'\t' -v s="$1" -v p="$2" '$1==s && $2==p {f=$4} END{print f}' "$F/calls.log" 2>/dev/null); printf '%s/%s.json' "$(ST)" "$fp"; }
[ -f "$SCRIPT" ] || { echo "FAIL: $SCRIPT does not exist"; exit 1; }

# ── S1: sample order, N cut, skips, plan sha source ──────────────────────────
EXTRA=(); fx s1; N=2
B_OLD=$(mkb BH-1 202611010000 "$SHA1")
B_MID=$(mkb BH-2 202611020000 "$SHA2" "$SHA1")
B_NEW=$(mkb BH-3 202611030000 "$SHA3")
B_NOP=$(mkb BH-4 202611040000 "$SHA4"); rm -f "$B_NOP/review-run.txt.prompt"
B_BAD=$(mkb BH-5 202611050000 "0123456789012345678901234567890123456789")
run --dry-run
[ "$RC" = 0 ] && ok || bad "S1 dry run rc=$RC err=$(cat "$W/err")"
grep -q 'sample: cromford-BH-3-202611030000 ' <<<"$OUT" && grep -q 'sample: cromford-BH-2-202611020000 ' <<<"$OUT" \
  && ok || bad "S1 the 2 newest usable builds are not the sample: $OUT"
grep -q 'BH-1-' <<<"$OUT" && bad "S1 the third-newest usable build is in an N=2 sample" || ok
grep -q 'BH-4-\|BH-5-' <<<"$OUT" && bad "S1 a build with no review prompt or an unresolved sha is in the sample" || ok
grep -q "sample: cromford-BH-2-202611020000 review_sha=${SHA2:0:12} plan_sha=${SHA1:0:12} plan_sha_src=collision-base" <<<"$OUT" \
  && ok || bad "S1 collision-base is not the plan sha of BH-2: $OUT"
grep -q "sample: cromford-BH-3-202611030000 review_sha=${SHA3:0:12} plan_sha=${SHA3:0:12} plan_sha_src=review-head" <<<"$OUT" \
  && ok || bad "S1 review-head is not the fallback plan sha of BH-3: $OUT"

# ── S2: sanitized inputs; the prompt names the sanitized dir ─────────────────
EXTRA=(); fx s2; N=1
B=$(mkb BH-7 202611010000 "$SHA2" "$SHA1")
run
[ "$RC" = 0 ] && ok || bad "S2 rc=$RC err=$(cat "$W/err")"
C="$(ST)/cases/cromford-BH-7-202611010000"
[ -d "$C/review" ] && [ -d "$C/plan" ] && ok || bad "S2 no sanitized plan/ and review/ input dirs under $C"
[ -e "$C/review/review-run.txt" ] && bad "S2 the review input dir still holds review-run.txt" || ok
[ -e "$C/plan/plan-run.txt" ] || [ -e "$C/review/plan-run.txt" ] && bad "S2 a sanitized input dir still holds plan-run.txt (the recorded plan answer)" || ok
[ -e "$C/review/review.md" ] || [ -e "$C/review/lead-review.md" ] || [ -e "$C/review/RESULT" ] || [ -e "$C/review/COMMENTED" ] \
  && bad "S2 an old answer file (review.md, lead-review.md, RESULT, COMMENTED) survived in review/" || ok
[ -e "$C/plan/plan.md" ] || [ -e "$C/plan/spec.md" ] && bad "S2 the plan input dir still holds plan.md or spec.md" || ok
[ -f "$C/plan/ticket-body.md" ] && [ -f "$C/review/plan.md" ] && ok || bad "S2 an input file the call needs was deleted"
P_PLAN=$(cat "$F/prompt.plan.cromford-ab-full" 2>/dev/null)
P_REV=$(cat "$F/prompt.review.cromford-ab-stage" 2>/dev/null)
grep -qF "$C/plan/plan.md" <<<"$P_PLAN" && ! grep -qF "$B" <<<"$P_PLAN" && ok || bad "S2 plan prompt not rewritten: $P_PLAN"
grep -qF "$C/review/review.md" <<<"$P_REV" && ! grep -qF "$B/" <<<"$P_REV" && ok || bad "S2 review prompt not rewritten: $P_REV"
cmp -s "$F/prompt.review.cromford-ab-full" "$F/prompt.review.cromford-ab-stage" && ok || bad "S2 the two arms got different review prompts"
[ -e "$C/review/security-review.md" ] || [ -e "$C/review/refute-review.md" ] || [ -e "$C/review/pipeline.log" ] \
  && bad "S2 another lens answer or the stage log (security-review.md, refute-review.md, pipeline.log) survived in review/" || ok
[ -e "$C/plan/kind.txt" ] || [ -e "$C/plan/size-gate.txt" ] && bad "S2 the plan input still holds the KIND or SIZE answer (kind.txt, size-gate.txt)" || ok
git -C "$R/cromford" diff "$SHA1...$SHA2" > "$W/want.patch"
[ -s "$W/want.patch" ] && cmp -s "$W/want.patch" "$C/review/replay-diff.patch" && ok \
  || bad "S2 review/replay-diff.patch is not git diff <collision-base>...<review head>"
[ -e "$C/plan/replay-diff.patch" ] && bad "S2 the plan input got the review diff" || ok
grep -qF "$C/review/replay-diff.patch" "$F/append.review.cromford-ab-full" 2>/dev/null \
  && cmp -s "$F/append.review.cromford-ab-full" "$F/append.review.cromford-ab-stage" && ok \
  || bad "S2 the review append does not name the diff file, or differs between arms: $(cat "$F/append.review.cromford-ab-full" 2>/dev/null)"
grep -qF 'replay-diff.patch' "$F/append.plan.cromford-ab-full" 2>/dev/null && bad "S2 the plan append names the review diff" || ok
grep -q "/wt/" <<<"$(awk -F'\t' '$1=="plan"{print $5}' "$F/calls.log")" && ok || bad "S2 the plan call did not run in a replay worktree"
[ -z "$(ls -A "$(ST)/wt" 2>/dev/null)" ] && ok || bad "S2 a replay worktree was left behind: $(ls "$(ST)/wt")"
grep -qx 'Read,Grep,Glob|' <<<"$(awk -F'\t' '{print $8"|"$9}' "$F/calls.log" | sort -u)" && ok \
  || bad "S2 calls did not carry AGENT_CALL_TOOLS=Read,Grep,Glob with no AGENT_CALL_GUARD_STAGE override (the guard must key on plan/review): $(awk -F'\t' '{print $8"|"$9}' "$F/calls.log" | sort -u)"
awk -F'\t' '{print $1" "$2" "$3}' "$F/calls.log" | sort > "$W/c"
printf '%s\n' "plan cromford-ab-full model-build.plan" "plan cromford-ab-stage model-build.plan" \
  "review cromford-ab-full model-build.review" "review cromford-ab-stage model-build.review" | sort > "$W/e"
cmp -s "$W/c" "$W/e" && ok || bad "S2 the 4 calls are not plan+review x full+stage on one model per stage: $(cat "$W/c")"

# ── S3: a build whose review head has no diff from its base is not sampled ──
# BH-1's review head is main itself (merge-base fallback = the head); BH-2's
# collision-base equals its review head; BH-6's head is an empty commit on top
# of main (a different base, an empty diff). All three are skipped; BH-3 is the
# sample.
EXTRA=(); fx s3; N=1
EMPTY=$(git -C "$R/cromford" -c user.name=t -c user.email=t@t commit-tree -p "$SHA0" -m empty "$SHA0^{tree}")
mkb BH-1 202611010000 "$SHA0" >/dev/null
mkb BH-2 202611020000 "$SHA2" "$SHA2" >/dev/null
mkb BH-6 202611060000 "$EMPTY" >/dev/null
mkb BH-3 202611005000 "$SHA3" >/dev/null
run --dry-run
grep -q 'sample: cromford-BH-3-' <<<"$OUT" && ! grep -q 'sample: cromford-BH-[126]-' <<<"$OUT" \
  && ok || bad "S3 a build with no diff from its base was sampled, or the usable one was not: $OUT"

# ── P1/P2/P3: preflight ──────────────────────────────────────────────────────
EXTRA=(); fx p1; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
rm -f "$H/bin/lib/stage-rules.sh"
run
[ "$RC" = 0 ] && [ "$(calls)" = 0 ] && [ "$(alerts)" = 0 ] && ok \
  || bad "P1 no resolver lib: rc=$RC calls=$(calls) alerts=$(alerts) (want 0 0 0)"
grep -q 'no-resolver' "$H/logs/stage-rules-ab.log" 2>/dev/null && ok || bad "P1 no 'no-resolver' log line"

EXTRA=(); fx p2; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
echo "full 0 no-row" > "$F/sr.review.cromford-ab-stage"
run
[ "$RC" = 0 ] && [ "$(calls)" = 0 ] && [ "$(alerts)" = 1 ] && ok \
  || bad "P2 stage arm answers full: rc=$RC calls=$(calls) alerts=$(alerts) (want 0 0 1)"
grep -q 'arm-switch:review:stage:no-row' "$H/logs/ALERTS.log" 2>/dev/null && ok || bad "P2 the ALERTS line does not name arm-switch:review:stage:no-row: $(cat "$H/logs/ALERTS.log" 2>/dev/null)"
run
[ "$(calls)" = 0 ] && [ "$(alerts)" = 1 ] && ok || bad "P2 second run: calls=$(calls) alerts=$(alerts) (want 0 1)"

EXTRA=(); fx p3; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
printf '{"values":{"rules.stage_render.cromford.enabled":"0"}}\n' > "$H/state/settings-cache.json"
cp "$H/state/settings-cache.json" "$W/cache-before"
run
[ "$RC" = 0 ] && [ "$(calls)" = 4 ] && ok || bad "P3 good resolver: rc=$RC calls=$(calls) (want 0 4)"
cmp -s "$W/cache-before" "$H/state/settings-cache.json" && ok || bad "P3 the live cromford knob in the settings cache changed"
grep -q 'cromford ' "$F/sr.log" && bad "P3 the preflight resolved the live cromford project" || ok

# ── P4: the REAL C1 resolver and the REAL seed row ───────────────────────────
# The fake resolver is replaced by bin/lib/stage-rules.sh (C1) and its closure,
# with bin/render-rules.sh and rules/topics. The box settings cache holds the
# rules.stage_render.* rows that worker/jobs/schema.d/ seeds, so this case
# proves the seed fragment turns the stage arm on and leaves the full arm off.
# The clock is pinned and the cache is fresh, so no settings refresh is tried.
seed_rows() { # the rules.stage_render.* rows of the composed jobs schema, as a JSON object
  jobs_schema_render >/dev/null || return 1
  python3 -I -c 'import json, sqlite3, sys
db = sqlite3.connect(":memory:"); db.executescript(open(sys.argv[1]).read())
print(json.dumps(dict(db.execute("SELECT key, value FROM settings WHERE key LIKE ?", ("rules.stage_render.%",)).fetchall())))' \
    "$DIR/worker/jobs/schema.sql"
}
real_c1() { # real_c1 <values json> — install C1 into world W and write the settings cache
  rm -f "$H/bin/lib/stage-rules.sh"
  scratch_install_closure bin/lib/stage-rules.sh "$H" >/dev/null || bad "P4 setup: stage-rules.sh closure"
  scratch_install_closure bin/render-rules.sh "$H" >/dev/null || bad "P4 setup: render-rules.sh closure"
  mkdir -p "$H/rules" "$H/flags" "$W/home/.claude"; cp -R "$DIR/rules/topics" "$H/rules/topics"
  jq -nc --argjson v "$1" --argjson fa 1764400000 '{fetched_at:$fa,values:$v,seeded:{}}' > "$H/state/settings-cache.json"
}
SEED=$(seed_rows) || SEED=""
[ "$(jq -r '.["rules.stage_render.cromford-ab-stage.enabled"] // empty' <<<"$SEED" 2>/dev/null)" = 1 ] && ok \
  || bad "P4 the jobs schema does not seed rules.stage_render.cromford-ab-stage.enabled = 1: $SEED"
jq -e 'has("rules.stage_render.cromford-ab-full.enabled") or has("rules.stage_render.cromford.enabled")' <<<"${SEED:-{\}}" >/dev/null 2>&1 \
  && bad "P4 the jobs schema seeds a full-arm or live cromford .enabled row: $SEED" || ok
EXTRA=(LANE_GATE_NOW=1764400000 HOME="$W/home"); fx p4; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
real_c1 "${SEED:-{\}}"
run
[ "$RC" = 0 ] && [ "$(calls)" = 4 ] && [ "$(alerts)" = 0 ] && ok \
  || bad "P4 real C1 + seed row: rc=$RC calls=$(calls) alerts=$(alerts) (want 0 4 0) log=$(tail -3 "$H/logs/stage-rules-ab.log" 2>/dev/null) err=$(head -c 400 "$W/err")"
ls "$H/state/stage-rules/"plan-*.md "$H/state/stage-rules/"review-*.md >/dev/null 2>&1 && ok \
  || bad "P4 the real resolver did not render the plan and review stage files"
EXTRA=(LANE_GATE_NOW=1764400000 HOME="$W/home"); fx p4b; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
real_c1 "$(jq -c 'del(.["rules.stage_render.cromford-ab-stage.enabled"])' <<<"${SEED:-{\}}" 2>/dev/null || echo '{}')"
run
[ "$RC" = 0 ] && [ "$(calls)" = 0 ] && [ "$(alerts)" = 1 ] && grep -q 'arm-switch:plan:stage:no-row' "$H/logs/ALERTS.log" 2>/dev/null && ok \
  || bad "P4 real C1 with no seed row: rc=$RC calls=$(calls) alerts=$(alerts) (want 0 0 1, arm-switch:plan:stage:no-row) $(cat "$H/logs/ALERTS.log" 2>/dev/null)"

# ── A1: the arm check on $OUT.rules ──────────────────────────────────────────
EXTRA=(); fx a1; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
echo "full off" > "$F/rules.plan.cromford-ab-stage"
run
[ "$(jq -r .outcome "$(row plan cromford-ab-stage)" 2>/dev/null)" = arm-mismatch ] && ok \
  || bad "A1 a stage arm with \$OUT.rules 'full off' is not arm-mismatch: $(cat "$(row plan cromford-ab-stage)" 2>/dev/null)"
grep -q '^Decision: INCOMPLETE' "$(ST)/report.md" 2>/dev/null && [ "$(posts)" = 0 ] && ok || bad "A1 an arm mismatch did not give INCOMPLETE with 0 posts"
n1=$(calls); run
[ "$(calls)" = "$n1" ] && ok || bad "A1 an arm-mismatch row was called again ($n1 -> $(calls))"
EXTRA=(); fx a1b; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
echo "stage review abc123def456 /x" > "$F/rules.review.cromford-ab-full"
echo "full off" > "$F/rules.review.cromford-ab-stage.unused"
run
[ "$(jq -r .outcome "$(row review cromford-ab-full)" 2>/dev/null)" = arm-mismatch ] && ok \
  || bad "A1 a full arm with a 'stage …' rules line is not arm-mismatch"
[ "$(jq -r .outcome "$(row plan cromford-ab-stage)" 2>/dev/null)" = ok ] && ok \
  || bad "A1 a stage arm with 'stage plan abcdef123456 /x/plan.md' is not ok"
[ "$(jq -r .rules_line "$(row plan cromford-ab-stage)" 2>/dev/null)" = "stage plan abcdef123456 /x/plan.md" ] && ok \
  || bad "A1 the ledger does not keep the rules line"

# ── L1-L6: ledger ────────────────────────────────────────────────────────────
EXTRA=(); fx l1; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
run
grep -qx 'running 1' <<<"$(awk -F'\t' '{print $7}' "$F/calls.log" | sort -u)" && [ "$(awk -F'\t' '{print $7}' "$F/calls.log" | sort -u | wc -l)" = 1 ] \
  && ok || bad "L1 during the call the ledger row is not 'running 1': $(awk -F'\t' '{print $7}' "$F/calls.log" | sort -u)"
[ "$(ledger_n)" = 4 ] && ok || bad "L2 want 4 ledger files, got $(ledger_n)"
f=$(row review cromford-ab-stage)
jq -e '.outcome=="ok" and .attempts==1 and .arm=="stage" and .stage=="review" and .model=="model-build.review" and (.fp|length)==64 and (.sha|length)==40 and .case=="cromford-BH-1-202611010000"' "$f" >/dev/null \
  && ok || bad "L2 ledger row fields: $(cat "$f")"
FP1=$(jq -r .fp "$f")
run
[ "$(calls)" = 4 ] && ok || bad "L2 second run made new calls: $(calls) (want 4 total)"

EXTRA=(); fx l3; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
echo 74 > "$F/rc.review.cromford-ab-stage"
run
f=$(row review cromford-ab-stage)
jq -e '.outcome=="refused" and .attempts==0 and .cost==0' "$f" >/dev/null && ok || bad "L3 rc 74: $(cat "$f")"
rm -f "$F/rc.review.cromford-ab-stage"; run
[ "$(jq -r .outcome "$f")" = ok ] && ok || bad "L3 a refused row is not retried on the next run"

# L3b (refute finding 1): a rung billed \$0.30, then agent-call exited 76. The
# row is failed (attempt kept, cost summed), not refused.
EXTRA=(STAGE_RULES_AB_MAX_ATTEMPTS=2); fx l3b; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
echo 76 > "$F/rc.review.cromford-ab-stage"; : > "$F/billed.review.cromford-ab-stage"
run
f=$(row review cromford-ab-stage)
jq -e '.outcome=="failed" and .attempts==1 and .cost==0.3 and .rc==76' "$f" >/dev/null && ok \
  || bad "L3b rc 76 after a billed rung: $(cat "$f")"
run; run
[ "$(awk -F'\t' '$1=="review" && $2=="cromford-ab-stage"' "$F/calls.log" | wc -l)" = 2 ] && ok \
  || bad "L3b billed rc 76 is not capped by MAX_ATTEMPTS=2: $(awk -F'\t' '$1=="review" && $2=="cromford-ab-stage"' "$F/calls.log" | wc -l) calls"
jq -e '.attempts==2 and .cost>0.59' "$f" >/dev/null && ok || bad "L3b the second billed rc 76 did not join the cost: $(cat "$f")"
# L3c (refute finding 1): the budget sees billed rc 76 spend and stops.
EXTRA=(STAGE_RULES_AB_MAX_USD=0.5 STAGE_RULES_AB_MAX_ATTEMPTS=9); fx l3c; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
for k in plan.cromford-ab-full plan.cromford-ab-stage review.cromford-ab-full review.cromford-ab-stage; do
  echo 76 > "$F/rc.$k"; : > "$F/billed.$k"
done
run; run; run
[ "$(calls)" = 2 ] && ok || bad "L3c billed rc 76 calls past a \$0.50 budget: $(calls) calls (want 2)"
# L3d (refute finding 3): a run died inside a billed call (row running, its
# cost.csv left). The retry adds that cost to the row before it deletes the dir.
EXTRA=(STAGE_RULES_AB_MAX_ATTEMPTS=2); fx l3d; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
run
f=$(row plan cromford-ab-full)
jq '.outcome="running" | .cost=0 | .tokens_in=0' "$f" > "$f.t" && mv "$f.t" "$f"
rm -f "$(ST)/report-posted"
run
jq -e '.outcome=="ok" and .attempts==2 and .cost==0.6 and .tokens_in==2460' "$f" >/dev/null && ok \
  || bad "L3d a dead call's cost.csv was not added before the retry: $(cat "$f")"
# G1 (refute finding 2): the lane's day cap is not unlimited by default.
# The registry default stays 0 (the bh-2533 ratchet); the cap is a seeded settings row.
grep -Eq "\('lane\.stage-rules-ab\.llm_usd_cap_day','60'," "$DIR"/worker/jobs/schema.d/*-bh-10909-*.sql && ok \
  || bad "G1 schema.d seeds no lane.stage-rules-ab.llm_usd_cap_day = 60 settings row"
grep -q 'AGENT_CALL_GUARD_STAGE=' "$SCRIPT" && bad "G1 the replay sets AGENT_CALL_GUARD_STAGE (a stage the call guard does not enforce)" || ok

EXTRA=(); fx l4; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
: > "$F/answer.plan.cromford-ab-full"
run; run
f=$(row plan cromford-ab-full)
jq -e '.outcome=="empty" and .attempts==1' "$f" >/dev/null && ok || bad "L4 empty answer: $(cat "$f")"
[ "$(awk -F'\t' '$1=="plan" && $2=="cromford-ab-full"' "$F/calls.log" | wc -l)" = 1 ] && ok || bad "L4 an empty answer was retried"

EXTRA=(STAGE_RULES_AB_MAX_ATTEMPTS=2); fx l5; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
echo 1 > "$F/rc.review.cromford-ab-full"
run; run; run
[ "$(awk -F'\t' '$1=="review" && $2=="cromford-ab-full"' "$F/calls.log" | wc -l)" = 2 ] && ok \
  || bad "L5 rc 1 with MAX_ATTEMPTS=2: want 2 calls, got $(awk -F'\t' '$1=="review" && $2=="cromford-ab-full"' "$F/calls.log" | wc -l)"
jq -e '.outcome=="failed" and .attempts==2 and .cost>0.59' "$(row review cromford-ab-full)" >/dev/null && ok \
  || bad "L5 failed row: $(cat "$(row review cromford-ab-full)")"
[ "$(posts)" = 0 ] && ok || bad "L5 a case with a failed row was posted"

EXTRA=(); fx l6; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
run; FPA=$(jq -r .fp "$(row review cromford-ab-stage)")
rm -rf "$(ST)" "$F/calls.log"; run
FPB=$(jq -r .fp "$(row review cromford-ab-stage)")
[ -n "$FPA" ] && [ "$FPA" = "$FPB" ] && ok || bad "L6 the fp is not stable across runs ($FPA vs $FPB)"
echo -x > "$F/model-suffix"; rm -rf "$(ST)" "$F/calls.log"; run
FPC=$(jq -r .fp "$(row review cromford-ab-stage)")
[ "$FPC" != "$FPA" ] && ok || bad "L6 a different model gave the same fp"

# ── C1/C2: per-call cost sink ────────────────────────────────────────────────
EXTRA=(); fx c1; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
: > "$F/live-row"
run
f=$(row review cromford-ab-stage)
jq -e '.cost==0.3 and .tokens_in==1230' "$f" >/dev/null && ok || bad "C1 the stage review row took a live cost row: $(cat "$f")"
grep -q '9\.99\|99999' "$(ST)/report.md" 2>/dev/null && bad "C1 the live build row reached the report" || ok
grep -q '^Cost: full \$0\.60, stage \$0\.60' "$(ST)/report.md" && ok || bad "C1 report cost line: $(grep '^Cost' "$(ST)/report.md")"
EXTRA=(); fx c2; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
echo "cost_usd,stage,cache_write,note,input_toks,project,cache_read" > "$F/cost-header"; echo 0.45 > "$F/cost"
run
jq -e '.cost==0.45 and .tokens_in==1230' "$(row plan cromford-ab-full)" >/dev/null && ok \
  || bad "C2 a reordered header is not summed by name: $(cat "$(row plan cromford-ab-full)")"
echo "stage,input_toks" > "$F/cost-header"; rm -rf "$(ST)" "$F/calls.log"; run
jq -e '.cost==0' "$(row plan cromford-ab-full)" >/dev/null && grep -q 'cost-unreadable' "$H/logs/stage-rules-ab.log" \
  && ok || bad "C2 a cost.csv with no cost_usd column is not cost 0 + one cost-unreadable line"

# ── B1: budget knob ──────────────────────────────────────────────────────────
EXTRA=(STAGE_RULES_AB_MAX_USD=0.5); fx b1; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
run
[ "$(calls)" = 2 ] && ok || bad "B1 MAX_USD=0.5 at \$0.30 a call: want 2 calls, got $(calls)"
grep -q '^Decision: INCOMPLETE' "$(ST)/report.md" 2>/dev/null && ok || bad "B1 decision is not INCOMPLETE"
[ "$(posts)" = 0 ] && [ "$(alerts)" = 1 ] && grep -q 'stage_rules_ab_max_usd' "$H/logs/ALERTS.log" && ok \
  || bad "B1 posts=$(posts) alerts=$(alerts) (want 0 1, the line naming the knob row)"
run
[ "$(calls)" = 2 ] && [ "$(alerts)" = 1 ] && ok || bad "B1 second run: calls=$(calls) alerts=$(alerts) (want 2 1)"
EXTRA=(STAGE_RULES_AB_MAX_USD=0); fx b2; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
run
[ "$(calls)" = 0 ] && ok || bad "B1 MAX_USD=0 made $(calls) calls"

# ── D1: the decision table (the script's own functions) ──────────────────────
D="$T/d1"; mkdir -p "$D"
# shellcheck disable=SC1090
( . "$SCRIPT" ) >/dev/null 2>&1 && ok || bad "D1 sourcing the script ran its body or failed"
ALW="$DIR/catalog/review-always-block.tsv"
# pairs <name> <n-agree> <n-disagree> [full extra text] [stage extra text] [n-empty]
pairs() {
  local p="$D/$1.tsv" i k=0
  : > "$p"
  for i in $(seq 1 "$2"); do k=$((k+1))
    printf 'x\nVERDICT: APPROVE\n%s\n' "${4:-}" > "$D/$1-$k-f"; printf 'VERDICT: APPROVE\n%s\n' "${5:-}" > "$D/$1-$k-s"
    printf '%s\t%s\n' "$D/$1-$k-f" "$D/$1-$k-s" >> "$p"; done
  for i in $(seq 1 "$3"); do k=$((k+1))
    printf 'VERDICT: BLOCK\n' > "$D/$1-$k-f"; printf 'VERDICT: APPROVE\n' > "$D/$1-$k-s"
    printf '%s\t%s\n' "$D/$1-$k-f" "$D/$1-$k-s" >> "$p"; done
  for i in $(seq 1 "${6:-0}"); do k=$((k+1))
    printf 'no verdict\n' > "$D/$1-$k-f"; printf 'none here\n' > "$D/$1-$k-s"
    printf '%s\t%s\n' "$D/$1-$k-f" "$D/$1-$k-s" >> "$p"; done
}
# dec <name> <complete> [budget] [mismatch] [n] -> the decision
dec() {
  ( . "$SCRIPT"
    eval "$(sab_tally "$D/$1.tsv" "$ALW")"
    sab_decide "${5:-20}" "$2" "$AGREE" "$MISSED" "${3:-0}" "${4:-0}" 90 )
}
tally() { ( . "$SCRIPT"; sab_tally "$D/$1.tsv" "$ALW" ); }
pairs k20 20 0;                                  [ "$(dec k20 20)" = KEEP ] && ok || bad "D1 20/20 no miss is not KEEP: $(dec k20 20)"
pairs k18 18 2;                                  [ "$(dec k18 20)" = KEEP ] && ok || bad "D1 18/20 (exactly 90%) is not KEEP"
pairs kx 20 0 "" "[BLOCK money] stage found it"; [ "$(dec kx 20)" = KEEP ] && ok || bad "D1 a class only stage found is not KEEP"
pairs ks 20 0 "[BLOCK style] a non-always class"; [ "$(dec ks 20)" = KEEP ] && ok || bad "D1 a non-always class full found is a miss"
pairs d17 17 3;                                  [ "$(dec d17 20)" = DROP ] && ok || bad "D1 17/20 (85%) is not DROP"
pairs dm 20 0 "[BLOCK money] double charge";     [ "$(dec dm 20)" = DROP ] && ok || bad "D1 a missed [BLOCK money] at 100% is not DROP"
grep -q 'MISSED="money"' <<<"$(tally dm)" && ok || bad "D1 the missed class is not named: $(tally dm)"
pairs de 17 0 "" "" 3;                           [ "$(dec de 20)" = DROP ] && ok || bad "D1 two empty verdicts counted as agreement"
grep -q 'AGREE=17' <<<"$(tally de)" && ok || bad "D1 empty/empty verdicts: $(tally de)"
[ "$(dec k20 19)" = INCOMPLETE ] && ok || bad "D1 19 of 20 complete is not INCOMPLETE"
[ "$(dec k20 20 0 1)" = INCOMPLETE ] && ok || bad "D1 an arm-mismatch is not INCOMPLETE"
[ "$(dec k20 20 1)" = INCOMPLETE ] && ok || bad "D1 a budget stop is not INCOMPLETE"
pairs k19 19 0; [ "$(dec k19 19 0 0 20)" = INCOMPLETE ] && ok || bad "D1 a sample of 19 with N=20 is not INCOMPLETE"
v() { ( . "$SCRIPT"; printf '%b' "$1" > "$D/v"; sab_verdict "$D/v" ); }
b() { ( . "$SCRIPT"; printf '%b' "$1" > "$D/v"; sab_blocks "$D/v" ); }
[ "$(v 'VERDICT: BLOCK\nmore\nVERDICT: APPROVE\n')" = APPROVE ] && ok || bad "D1 the last VERDICT line does not win"
[ -z "$(v 'verdict: approve\n')" ] && ok || bad "D1 lowercase 'verdict: approve' read as a verdict"
[ "$(v 'VERDICT: APPROVE\nVERDICT-REVIEW: BLOCK\n')" = APPROVE ] && ok || bad "D1 'VERDICT-REVIEW:' read as a VERDICT line"
[ "$(v '  VERDICT:  NEEDS_HUMAN\n')" = NEEDS_HUMAN ] && ok || bad "D1 an indented VERDICT line is not read"
[ "$(b '[BLOCK  money] two spaces\n[NOTE] a note\n')" = "" ] && ok || bad "D1 '[BLOCK  money]' or '[NOTE]' read as a class: $(b '[BLOCK  money]\n[NOTE]\n')"
[ "$(b 'VERDICT: APPROVE\nlater [BLOCK wrong-data] x and [BLOCK money]\n[BLOCK money]\n')" = "money wrong-data" ] && ok \
  || bad "D1 tags after a success line: $(b 'VERDICT: APPROVE\nlater [BLOCK wrong-data] x and [BLOCK money]\n')"

# ── R1/D2: a KEEP run posts once; the report lines ───────────────────────────
EXTRA=(); fx r1; N=2
mkb BH-1 202611010000 "$SHA1" >/dev/null; mkb BH-2 202611020000 "$SHA2" >/dev/null
printf 'SIZE: M\nKIND: infra\nok\n[BLOCK money] found\nVERDICT: BLOCK\n' > "$F/answer.review.cromford-ab-full"
printf 'SIZE: M\nKIND: infra\n[BLOCK money] found too\nVERDICT: BLOCK\n' > "$F/answer.review.cromford-ab-stage"
run
[ "$RC" = 0 ] && [ "$(calls)" = 8 ] && [ "$(posts)" = 1 ] && ok || bad "R1 KEEP run: rc=$RC calls=$(calls) posts=$(posts) (want 0 8 1) err=$(cat "$W/err")"
grep -qx 'example-org/cromford 9048' "$F/posts.log" 2>/dev/null && ok || bad "R1 the post did not go to issue 9048: $(cat "$F/posts.log" 2>/dev/null)"
[ -s "$(ST)/report-posted" ] && ok || bad "R1 no report-posted marker"
REP="$(ST)/report.md"
for l in '^Decision: KEEP$' '^Verdict agreement: 2/2 \(100%\)' '^Missed always-BLOCK classes: none' '^Input tokens: ' '^Cost: ' \
         '^BLOCK classes, full arm: money' '^BLOCK classes, stage arm: money' '^Plan SIZE agreement: 2/2' '^Plan KIND agreement: 2/2' '^Models: '; do
  grep -qE "$l" "$REP" 2>/dev/null && ok || bad "D2 report.md has no line matching /$l/"
done
cmp -s "$REP" "$F/post-body" && ok || bad "D2 the posted body is not report.md"
grep -q 'cromford-BH-2-202611020000' "$REP" && ok || bad "D2 the report has no row per case"
run
[ "$(calls)" = 8 ] && [ "$(posts)" = 1 ] && ok || bad "R1 second run: calls=$(calls) posts=$(posts) (want 8 1)"

EXTRA=(); fx r2; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
echo 1 > "$F/post-rc"
run
[ "$RC" = 1 ] && [ ! -e "$(ST)/report-posted" ] && [ -s "$(ST)/report.md" ] && ok \
  || bad "R2 a failed post: rc=$RC marker=$([ -e "$(ST)/report-posted" ] && echo yes || echo no) (want 1 no)"
rm -f "$F/post-rc"; run
[ "$RC" = 0 ] && [ "$(posts)" = 2 ] && [ -s "$(ST)/report-posted" ] && [ "$(calls)" = 4 ] && ok \
  || bad "R2 the retry: rc=$RC posts=$(posts) calls=$(calls) (want 0 2 4)"

EXTRA=(); fx r3; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
echo "full off" > "$F/rules.review.cromford-ab-stage"
run
[ "$(posts)" = 0 ] && ok || bad "R3 an INCOMPLETE run posted"

# ── DROP posts too ───────────────────────────────────────────────────────────
EXTRA=(); fx r4; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
printf 'VERDICT: BLOCK\n[BLOCK money]\n' > "$F/answer.review.cromford-ab-full"
run
grep -q '^Decision: DROP' "$(ST)/report.md" && [ "$(posts)" = 1 ] && ok || bad "R4 a DROP run: posts=$(posts) $(grep Decision "$(ST)/report.md")"
grep -q '^Missed always-BLOCK classes: money' "$(ST)/report.md" && ok || bad "R4 the missed class is not in the report"

# ── Y1: dry run ──────────────────────────────────────────────────────────────
EXTRA=(); fx y1; N=2
mkb BH-1 202611010000 "$SHA1" >/dev/null; mkb BH-2 202611020000 "$SHA2" >/dev/null
run --dry-run
[ "$RC" = 0 ] && [ "$(calls)" = 0 ] && [ "$(ledger_n)" = 0 ] && ok || bad "Y1 dry run: rc=$RC calls=$(calls) ledger=$(ledger_n)"
grep -qx 'planned calls: 8' <<<"$OUT" && ok || bad "Y1 no 'planned calls: 8': $OUT"
grep -q '^preflight: ok' <<<"$OUT" && grep -q '^models: plan=model-build.plan review=model-build.review' <<<"$OUT" && ok \
  || bad "Y1 no preflight/models lines: $OUT"
[ ! -e "$(ST)/sample.tsv" ] && [ ! -d "$(ST)/cases" ] && ok || bad "Y1 a dry run wrote the sample or case copies"

# ── X1: exit codes ───────────────────────────────────────────────────────────
EXTRA=(); fx x1; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
mkdir -p "$H/locks"; exec 8>"$H/locks/stage-rules-ab.lock"; flock -n 8
run
[ "$RC" = 0 ] && [ "$(calls)" = 0 ] && ok || bad "X1 lock held: rc=$RC calls=$(calls) (want 0 0)"
exec 8>&-
run --n abc
[ "$RC" = 2 ] && [ "$(calls)" = 0 ] && ok || bad "X1 --n abc: rc=$RC (want 2)"
: > "$F/no-model"; run
[ "$RC" = 75 ] && [ "$(calls)" = 0 ] && ok || bad "X1 no model route: rc=$RC calls=$(calls) (want 75 0)"
rm -f "$F/no-model"
EXTRA=(); fx x2; N=1
run
[ "$RC" = 1 ] && [ "$(calls)" = 0 ] && [ "$(alerts)" = 1 ] && ok || bad "X1 no sample at all: rc=$RC calls=$(calls) alerts=$(alerts) (want 1 0 1)"
EXTRA=(); fx x3; N=3; mkb BH-1 202611010000 "$SHA1" >/dev/null
run
[ "$RC" = 0 ] && [ "$(calls)" = 0 ] && [ "$(alerts)" = 1 ] && [ "$(posts)" = 0 ] && ok \
  || bad "X1 short sample (1 of 3): rc=$RC calls=$(calls) alerts=$(alerts) posts=$(posts) (want 0 0 1 0)"
run
[ "$(alerts)" = 1 ] && ok || bad "X1 short sample alerted twice"
# frozen sample: a newer build after a full sample does not change the cases
EXTRA=(STAGE_RULES_AB_MAX_ATTEMPTS=1); fx x4; N=1; mkb BH-1 202611010000 "$SHA1" >/dev/null
echo 1 > "$F/rc.plan.cromford-ab-full"
run; mkb BH-9 202611090000 "$SHA2" >/dev/null; run
grep -q 'BH-9' <<<"$(awk -F'\t' '{print $6}' "$F/calls.log")" && bad "X1 a newer build entered a frozen sample" || ok

# ── K1: knob defaults ────────────────────────────────────────────────────────
FRAG="$DIR/catalog/lanes.d/stage-rules-ab.json"
if [ -f "$FRAG" ]; then
  jq -r '.knobs[]|select(.env|startswith("STAGE_RULES_AB_"))|"\(.env)=\(.default)"' "$FRAG" | sort > "$T/k-frag"
  grep -oE '\$\{STAGE_RULES_AB_[A-Z_]+:-[^}]*\}' "$SCRIPT" | sed -E 's/^\$\{([A-Z_]+):-(.*)\}$/\1=\2/' | sort -u > "$T/k-code"
  cmp -s "$T/k-frag" "$T/k-code" && ok || bad "K1 registry defaults differ from script fallbacks: $(diff "$T/k-frag" "$T/k-code" | tr '\n' ' ')"
  grep -qx 'STAGE_RULES_AB_N=20' "$T/k-frag" && grep -qx 'STAGE_RULES_AB_MAX_USD=60' "$T/k-frag" \
    && grep -qx 'STAGE_RULES_AB_MIN_AGREE=90' "$T/k-frag" && grep -qx 'STAGE_RULES_AB_REPORT_ISSUE=9048' "$T/k-frag" \
    && ok || bad "K1 a default is not the plan's: $(tr '\n' ' ' < "$T/k-frag")"
  jq -e '.boxes==["small"] and .stats.cost_project_filter=="cromford-ab-stage" and (.stats.cost_stage|sort)==["plan","review"]' "$FRAG" >/dev/null \
    && ok || bad "K1 the lane is not small-only with cost_stage [plan,review] and the stage-label filter"
else
  bad "K1 $FRAG does not exist"
fi

echo "stage-rules-ab: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
