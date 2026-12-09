#!/bin/bash
# tests/plan-shared-files.bh-11476-test.sh — BH-11476 (item 2 of BH-10004): a
# plan that names one of the project's hot files must give the reason under
# `## Shared files`, or use the folder.
#
# What is pinned:
#   P1  psf_hot_join adds the stored hot files (kind file) to the hotlist,
#       sorted unique, and keeps the lines already there; joined:<n>;
#   P2  empty JOBS_URL: no request; a 502; zero file rows: hotlist unchanged;
#   P3  an answer that is not an object, or has no .hot_files array: unread;
#   P4  PLAN_SHARED_HOT_FILES_TOP: 0 off, abc/501 off + BADKNOB, 7 = limit=7;
#   P5  the round trip through the real bin/plan-gate.sh;
#   P6  a name with a space, a .. segment, a leading / or a newline is dropped;
#   F1  the 1580 block, cut from the committed render, joins and logs, and sits
#       after the PLAN checkpoint and before the plan gate;
#   K1  each knob JSON default equals its code fallback;
#   P7-P13 the 1650 repair block, cut from the committed render, with the real
#       PG_RUN line and the real gate; CC and STAMP are stubs.
# No network: curl is a stub on PATH. No LLM: CC is a stub. (BH-7563)
# Run from anywhere: tests/plan-shared-files.bh-11476-test.sh (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "jq missing — skipping"; exit 0; }

LIB="$DIR/bin/lib/plan-shared-files.sh"
RENDER="$DIR/bin/lib/rb/plan.sh"
GATE="$DIR/bin/plan-gate.sh"
KD="$DIR/catalog/lanes.d/_lib.plan-hotspot.knobs.d"
[ -r "$LIB" ] && bash -n "$LIB" && ok || bad "bin/lib/plan-shared-files.sh is missing or does not parse"

# ---- the curl stub: one argv line per call; answers resp.body + "\n" + resp.code
mkdir -p "$T/bin" "$T/h"
cat > "$T/bin/curl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/curl.log"
cat "$T/resp.body"; printf '\n%s' "\$(cat "$T/resp.code")"
EOF
chmod +x "$T/bin/curl"
answer() { printf '%s' "$1" > "$T/resp.body"; printf '%s' "${2:-200}" > "$T/resp.code"; }

# join <hotlist> [env...] — psf_hot_join in its own bash; prints PSF_STATE to $T/state,
# stderr to $T/err.
join() {
  local hot="$1"; shift
  : > "$T/curl.log"
  env PATH="$T/bin:$PATH" HARNESS="$T/h" HARNESS_SECRET=fixture-secret \
      JOBS_URL=http://jobs.fixture.invalid JOBS_RETRIES=0 "$@" \
      bash -c '. "$1" || exit 9; psf_hot_join demo-os "$2"; rc=$?; printf "%s" "$PSF_STATE" > "$3"; exit $rc' \
      _ "$LIB" "$hot" "$T/state" 2>"$T/err"
  RC=$?
  STATE=$(cat "$T/state" 2>/dev/null)
}
nreq() { grep -c '/api/' "$T/curl.log" 2>/dev/null; }

ROWS='{"project":"demo-os","run":{"status":"ok"},"hot_files":[
 {"kind":"file","name":"docs/API.md","changed_prs":9},
 {"kind":"function","name":"bin/fn-only.sh","changed_prs":8},
 {"kind":"file","name":"bin/lib/rb/plan.sh","changed_prs":7},
 {"kind":"file","name":"catalog/a.json","changed_prs":5}],
 "total":4,"limit":50,"truncated":false}'

# ---- P1 -------------------------------------------------------------------
C="$T/p1"; mkdir -p "$C"; printf 'worker/jobs/schema.sql\ndocs/API.md\n' > "$C/hot.txt"
answer "$ROWS"
join "$C/hot.txt"
[ "$RC" = 0 ] && ok || bad "P1 rc must be 0, got $RC"
[ "$STATE" = "joined:3" ] && ok || bad "P1 state must be joined:3, got [$STATE] err=[$(cat "$T/err")]"
EXP=$(printf 'bin/lib/rb/plan.sh\ncatalog/a.json\ndocs/API.md\nworker/jobs/schema.sql\n')
[ "$(cat "$C/hot.txt")" = "$EXP" ] && ok || bad "P1 hotlist must be the sorted union, got [$(cat "$C/hot.txt")]"
grep -q 'bin/fn-only.sh' "$C/hot.txt" && bad "P1 a function row must never enter the hotlist" || ok
[ "$(nreq)" = 1 ] && ok || bad "P1 one request expected, got $(nreq)"
grep -q '/api/hot-files?project=demo-os&limit=50' "$T/curl.log" && ok || bad "P1 request must carry project= and limit=50: $(cat "$T/curl.log")"
# A missing hotlist is created from the answer alone.
C="$T/p1b"; mkdir -p "$C"
join "$C/hot.txt"
[ "$STATE" = "joined:3" ] && [ "$(grep -c . "$C/hot.txt")" = 3 ] && ok || bad "P1b an absent hotlist must be created with 3 lines, state=[$STATE]"
# A second join adds nothing.
join "$C/hot.txt"
[ "$(grep -c . "$C/hot.txt")" = 3 ] && ok || bad "P1c a second join must not add lines"

# ---- P2 -------------------------------------------------------------------
C="$T/p2"; mkdir -p "$C"; printf 'keep/me.txt\n' > "$C/hot.txt"; cp "$C/hot.txt" "$C/orig"
join "$C/hot.txt" JOBS_URL=
case "$STATE" in unread:*) ok ;; *) bad "P2 empty JOBS_URL must be unread, got [$STATE]" ;; esac
[ "$(nreq)" = 0 ] && ok || bad "P2 empty JOBS_URL must make no request"
cmp -s "$C/hot.txt" "$C/orig" && ok || bad "P2 empty JOBS_URL must leave the hotlist unchanged"
answer '{"error":"bad gateway"}' 502
join "$C/hot.txt"
case "$STATE" in unread:*) ok ;; *) bad "P2 a 502 must be unread, got [$STATE]" ;; esac
[ "$RC" = 0 ] && ok || bad "P2 a 502 must still be rc 0 (fail-open), got $RC"
cmp -s "$C/hot.txt" "$C/orig" && ok || bad "P2 a 502 must leave the hotlist unchanged"
answer '{"project":"demo-os","run":null,"hot_files":[{"kind":"function","name":"a:b"}],"total":1}'
join "$C/hot.txt"
[ "$STATE" = none ] && ok || bad "P2 zero file rows must be none, got [$STATE]"
cmp -s "$C/hot.txt" "$C/orig" && ok || bad "P2 zero file rows must leave the hotlist unchanged"

# ---- P3 -------------------------------------------------------------------
for body in '[1,2]' '{"project":"demo-os","hotspots":[]}' 'not json' '{"hot_files":"x"}'; do
  answer "$body"
  join "$C/hot.txt"
  case "$STATE" in unread:*) ok ;; *) bad "P3 answer [$body] must be unread, got [$STATE]" ;; esac
  cmp -s "$C/hot.txt" "$C/orig" && ok || bad "P3 answer [$body] must leave the hotlist unchanged"
done

# ---- P4 -------------------------------------------------------------------
answer "$ROWS"
C="$T/p4"; mkdir -p "$C"
join "$C/hot.txt" PLAN_SHARED_HOT_FILES_TOP=0
[ "$STATE" = off ] && [ "$(nreq)" = 0 ] && [ ! -e "$C/hot.txt" ] && ok || bad "P4 knob 0 must be off with no request, state=[$STATE] req=$(nreq)"
for v in abc 501; do
  join "$C/hot.txt" PLAN_SHARED_HOT_FILES_TOP=$v
  [ "$STATE" = off ] && [ "$(nreq)" = 0 ] && ok || bad "P4 knob $v must be off with no request, state=[$STATE]"
  grep -q "PLAN_SHARED_BADKNOB PLAN_SHARED_HOT_FILES_TOP=$v" "$T/err" && ok || bad "P4 knob $v must write one BADKNOB line, err=[$(cat "$T/err")]"
done
join "$C/hot.txt" PLAN_SHARED_HOT_FILES_TOP=7
grep -q 'limit=7' "$T/curl.log" && [ "$STATE" = "joined:3" ] && ok || bad "P4 knob 7 must ask limit=7: $(cat "$T/curl.log") state=[$STATE]"

# ---- P5 round trip through the real gate --------------------------------------
C="$T/p5"; mkdir -p "$C"
plan() { # plan <file> [shared-section-text]
  {
    printf '# Plan: X-1 — fixture\n\n## Scope\n\nChange the API docs.\n\n## Tasks\n\n'
    printf '### T1 — edit the docs\n\nEdit docs/API.md to add the route.\n\n'
    printf 'VALIDATE: `bash tests/x-test.sh`\nSATISFIES: ticket "document the route"\n\n'
    printf '## Acceptance tests\n\n- A1 the route is in the docs.\n\n## QA screens\n\nNo UI.\n\n'
    printf '## Entry points\n\nno user-facing entry point\n\n## Tables looked at\n\n- none: this plan adds no table\n\n'
    [ -n "${2:-}" ] && printf '## Shared files\n\n%s\n\n' "$2"
    printf '## Size\n\nFILES: 1\nLINES: 10\n\nKIND: feature\nSIZE: S\n'
  } > "$1"
}
plan "$C/plan.md"
answer "$ROWS"
join "$C/hot.txt"
PLAN_GATE_HOTSPOTS="$C/hot.txt" "$GATE" "$C/plan.md" > "$C/gate.txt" 2>&1
grep -qx '  SHARED_UNLISTED: docs/API.md' "$C/gate.txt" && grep -qx 'PLAN_SHARED: unlisted' "$C/gate.txt" \
  && ok || bad "P5 the real gate must report docs/API.md unlisted after the join: $(cat "$C/gate.txt")"
plan "$C/plan.md" '- `docs/API.md`: the route table is one generated page; the folder does not exist yet.'
PLAN_GATE_HOTSPOTS="$C/hot.txt" "$GATE" "$C/plan.md" > "$C/gate.txt" 2>&1
grep -qx 'PLAN_SHARED: ok' "$C/gate.txt" && ok || bad "P5 a listed reason must read ok: $(cat "$C/gate.txt")"

# ---- P6 hostile names -------------------------------------------------------
answer '{"project":"demo-os","hot_files":[
 {"kind":"file","name":"has space.md"},{"kind":"file","name":"a/../etc/passwd"},
 {"kind":"file","name":"/etc/passwd"},{"kind":"file","name":"two\nlines.md"},
 {"kind":"file","name":"x;rm -rf ~"},"not-an-object",{"kind":"file","name":"ok/one.md"}]}'
C="$T/p6"; mkdir -p "$C"
join "$C/hot.txt"
[ "$STATE" = "joined:1" ] && [ "$(cat "$C/hot.txt")" = "ok/one.md" ] && ok \
  || bad "P6 only ok/one.md may enter the hotlist, state=[$STATE] got [$(cat "$C/hot.txt" 2>/dev/null)]"

# ---- K1 knob defaults = code fallbacks ----------------------------------------
. "$LIB"
for pair in "PLAN_SHARED_HOT_FILES_TOP:$PSF_TOP_DEFAULT" "PLAN_SHARED_REPAIR:$PSF_REPAIR_DEFAULT" "PLAN_SHARED_REPAIR_S:$PSF_REPAIR_S_DEFAULT"; do
  k=${pair%%:*}; v=${pair#*:}
  d=$(jq -r '.default' "$KD/$k.json" 2>/dev/null)
  [ "$d" = "$v" ] && ok || bad "K1 $k.json default [$d] must equal the code fallback [$v]"
  [ "$(jq -r '.read_in' "$KD/$k.json")" = bin/lib/plan-shared-files.sh ] && ok || bad "K1 $k.json read_in must be the lib"
done

# ---- cut a block from the committed render ------------------------------------
cut_block() { awk -v b="# >>> $1" -v e="# <<< $1" '$0 == b {f=1} f {print} f && $0 == e {exit}' "$RENDER"; }
cut_block 'hotlist join of the stored hot files (BH-11476)' > "$T/join.sh"
cut_block 'shared files repair (BH-11476)' > "$T/repair.sh"
[ -s "$T/join.sh" ] && tail -1 "$T/join.sh" | grep -q '^# <<< hotlist join' && ok || bad "F1 the 1580 block is not in $RENDER"
[ -s "$T/repair.sh" ] && tail -1 "$T/repair.sh" | grep -q '^# <<< shared files' && ok || bad "P7 the 1650 block is not in $RENDER"

# F1 position: after the PLAN checkpoint end, before the first PG_RUN call;
# the repair after the first PG_RUN call and before the malformed terminal.
L_CK=$(grep -n 'end PLAN checkpoint' "$RENDER" | head -1 | cut -d: -f1)
L_J=$(grep -nxF '# >>> hotlist join of the stored hot files (BH-11476)' "$RENDER" | cut -d: -f1)
L_PG=$(grep -nxF 'PG_RUN; PG_RC=$?' "$RENDER" | head -1 | cut -d: -f1)
L_R=$(grep -nxF '# >>> shared files repair (BH-11476)' "$RENDER" | cut -d: -f1)
L_PM=$(grep -n '^PM_TERMINAL() {' "$RENDER" | cut -d: -f1)
[ -n "$L_CK" ] && [ -n "$L_J" ] && [ -n "$L_PG" ] && [ "$L_CK" -lt "$L_J" ] && [ "$L_J" -lt "$L_PG" ] \
  && ok || bad "F1 the join must sit after the checkpoint ($L_CK) and before PG_RUN ($L_PG), at [$L_J]"
[ -n "$L_R" ] && [ -n "$L_PM" ] && [ "$L_PG" -lt "$L_R" ] && [ "$L_R" -lt "$L_PM" ] \
  && ok || bad "P7 the repair must sit after the gate ($L_PG) and before PM_TERMINAL ($L_PM), at [$L_R]"

# F1 run: the shipped block joins and logs.
C="$T/f1"; mkdir -p "$C"; answer "$ROWS"; : > "$T/curl.log"
env PATH="$T/bin:$PATH" HARNESS="$DIR" HARNESS_SECRET=fixture-secret JOBS_URL=http://jobs.fixture.invalid JOBS_RETRIES=0 \
  BUILD="$C" PROJECT=demo-os KEY=X-1 bash -c 'lib_env_apply() { :; }; STAMP() { echo T0; }; . "$1"' _ "$T/join.sh"
grep -qx 'T0 \[demo-os/X-1\] plan gate: hot files joined:3' "$C/pipeline.log" && ok || bad "F1 the block must log joined:3: $(cat "$C/pipeline.log" 2>/dev/null)"
[ "$(grep -c . "$C/hotspots.txt" 2>/dev/null)" = 3 ] && ok || bad "F1 the block must write \$BUILD/hotspots.txt"

# ---- P7-P13 the repair block ---------------------------------------------------
# repair <dir> [env...] — runs the cut 1650 block with the real PG_RUN line and
# the real gate. $dir/plan.md and $dir/hotspots.txt are the fixture;
# $dir/plan-gate.txt is made by the real gate first unless GATE_TXT is set.
PGLINE=$(grep -m1 '^PG_RUN() {' "$RENDER")
[ -n "$PGLINE" ] && ok || bad "P7 no PG_RUN line in the render"
repair() {
  local d="$1"; shift
  [ -n "${GATE_TXT:-}" ] || PLAN_GATE_HOTSPOTS="$d/hotspots.txt" "$GATE" "$d/plan.md" > "$d/plan-gate.txt" 2>&1
  cp "$d/plan.md" "$d/plan.before"
  env HARNESS="$DIR" BUILD="$d" PROJECT=demo-os KEY=X-1 PLAN_MODEL=fixture-model JOBS_URL= PGLINE="$PGLINE" "$@" \
    bash -c '
      lib_env_apply() { :; }
      STAMP() { echo T0; }
      CC() { printf "%s\t%s\t%s\t%s\n" "$1" "$2" "$3" "$4" >> "$BUILD/cc.log"; printf "%s" "$5" > "$BUILD/cc.prompt"
        case "${CC_MODE:-fix}" in
          fix) printf "\n## Shared files\n\n- \`docs/API.md\`: the route table is one generated page.\n" >> "$BUILD/plan.md"; return 0 ;;
          fail) return 5 ;;
          untrace) sed -i "/^SATISFIES:/d" "$BUILD/plan.md"; return 0 ;;
        esac; }
      eval "$PGLINE"
      PG_RC=${PG_RC0:-0}
      . "$1"; brc=$?
      printf "brc=%s PG_RC=%s PG_TASKS=%s PG_UNTRACED=%s PG_VERDICT=%s\n" "$brc" "$PG_RC" "${PG_TASKS:-}" "${PG_UNTRACED:-}" "${PG_VERDICT:-}" > "$BUILD/out"
    ' _ "$T/repair.sh"
}
fixture() { # fixture <dir> [shared-text]
  scratch_rm "$1" || return 1; mkdir -p "$1"; plan "$1/plan.md" "${2:-}"; printf 'docs/API.md\n' > "$1/hotspots.txt"
}
ncc() { if [ -f "$1/cc.log" ]; then grep -c . "$1/cc.log"; else echo 0; fi; }

# P7 an unlisted plan: one call, marker, re-run reads ok.
C="$T/p7"; fixture "$C"; repair "$C"
[ "$(ncc "$C")" = 1 ] && ok || bad "P7 one CC call expected, got $(ncc "$C")"
cut -f1,4 "$C/cc.log" | grep -qx "plan	$C/shared-repair-run.txt" && ok || bad "P7 the call must be stage plan on shared-repair-run.txt: $(cat "$C/cc.log")"
[ -e "$C/.shared-repair" ] && ok || bad "P7 the marker must be written"
grep -qx 'PLAN_SHARED: ok' "$C/plan-gate.txt" && ok || bad "P7 the gate must be re-run and read ok: $(cat "$C/plan-gate.txt")"
grep -qx 'T0 \[demo-os/X-1\] plan gate: shared files repair -> ok (docs/API.md)' "$C/pipeline.log" && ok || bad "P7 log line: $(cat "$C/pipeline.log")"
grep -qx 'brc=0 PG_RC=0 PG_TASKS=1 PG_UNTRACED=0 PG_VERDICT=ok' "$C/out" && ok || bad "P7 PG_* must come from the re-run: $(cat "$C/out")"

# P8 a second pass with the marker: no call.
rm -f "$C/cc.log"; fixture "$T/p8"; C="$T/p8"; : > "$C/.shared-repair"; repair "$C"
[ "$(ncc "$C")" = 0 ] && ok || bad "P8 the marker must stop a second call"
grep -q 'shared files repair -> skipped (already ran in this build)' "$C/pipeline.log" && ok || bad "P8 log: $(cat "$C/pipeline.log")"

# P9 the call fails: plan unchanged, rc logged, block rc 0, PG_RC 0.
C="$T/p9"; fixture "$C"; repair "$C" CC_MODE=fail
cmp -s "$C/plan.md" "$C/plan.before" && ok || bad "P9 a failed call must leave plan.md unchanged"
grep -qx 'T0 \[demo-os/X-1\] plan gate: shared files repair -> unlisted (docs/API.md); the repair call failed (rc 5)' "$C/pipeline.log" \
  && ok || bad "P9 log: $(cat "$C/pipeline.log")"
grep -q '^brc=0 PG_RC=0 ' "$C/out" && ok || bad "P9 block rc and PG_RC must be 0: $(cat "$C/out")"
[ -e "$C/.shared-repair" ] && ok || bad "P9 the marker stays after a failed call"
# P9b a repair that breaks the trace: PG_RC 2 for the terminal.
C="$T/p9b"; fixture "$C"; repair "$C" CC_MODE=untrace
grep -q '^brc=0 PG_RC=2 ' "$C/out" && ok || bad "P9b an untraced repair must give PG_RC=2: $(cat "$C/out")"
grep -q 'the repaired plan is untraced (plan gate rc 2)' "$C/pipeline.log" && ok || bad "P9b log: $(cat "$C/pipeline.log")"

# P10 PG_RC 2 already: no shared repair.
C="$T/p10"; fixture "$C"; repair "$C" PG_RC0=2
[ "$(ncc "$C")" = 0 ] && [ ! -e "$C/.shared-repair" ] && ok || bad "P10 PG_RC 2 must make no call"

# P11 knob off: no call, no marker; a bad value: on + BADKNOB.
C="$T/p11"; fixture "$C"; repair "$C" PLAN_SHARED_REPAIR=0
[ "$(ncc "$C")" = 0 ] && [ ! -e "$C/.shared-repair" ] && ok || bad "P11 PLAN_SHARED_REPAIR=0 must make no call and no marker"
grep -q 'shared files repair -> off (docs/API.md)' "$C/pipeline.log" && ok || bad "P11 log: $(cat "$C/pipeline.log")"
C="$T/p11b"; fixture "$C"; repair "$C" PLAN_SHARED_REPAIR=maybe
[ "$(ncc "$C")" = 1 ] && ok || bad "P11b a bad value must read as on"
grep -q 'PLAN_SHARED_BADKNOB PLAN_SHARED_REPAIR=maybe' "$C/pipeline.log" && ok || bad "P11b BADKNOB line: $(cat "$C/pipeline.log")"

# P12 the plan already lists the reason: no call, no marker.
C="$T/p12"; fixture "$C" '- `docs/API.md`: one generated page, no folder yet.'; repair "$C"
grep -qx 'PLAN_SHARED: ok' "$C/plan-gate.txt" && [ "$(ncc "$C")" = 0 ] && [ ! -e "$C/.shared-repair" ] \
  && ok || bad "P12 an ok plan must make no call"
# No PLAN_SHARED line (off) and unread: no call.
for g in off unread; do
  C="$T/p12$g"; fixture "$C"
  if [ "$g" = off ]; then printf 'PLAN_TASKS: 1\nPLAN_TRACE: ok\n' > "$C/plan-gate.txt"
  else printf 'PLAN_SHARED: unread\nPLAN_TRACE: ok\n' > "$C/plan-gate.txt"; fi
  GATE_TXT=1 repair "$C"
  [ "$(ncc "$C")" = 0 ] && [ ! -e "$C/.shared-repair" ] && ok || bad "P12 a gate with shared state $g must make no call"
done

# P13 the prompt and the time limit.
C="$T/p13"; fixture "$C"; repair "$C"
for s in '`docs/API.md`' '## Shared files' 'new file in the folder' 'VALIDATE:' 'SATISFIES:' '## Acceptance tests' '## Size' 'KIND, SLICE and SIZE' "$C/plan.md"; do
  grep -qF -- "$s" "$C/cc.prompt" && ok || bad "P13 the prompt must name [$s]"
done
# cc.log fields: stage, model, secs, outfile
[ "$(awk -F'\t' 'NR==1{print $2}' "$C/cc.log")" = fixture-model ] && ok || bad "P13 the call must use PLAN_MODEL: $(cat "$C/cc.log")"
secs() { awk -F'\t' 'NR==1{print $3}' "$1/cc.log"; }
[ "$(secs "$C")" = 600 ] && ok || bad "P13 default limit must be 600, got $(secs "$C")"
for pair in 900:900 abc:600 30:600 5000:600; do
  v=${pair%%:*}; w=${pair#*:}
  C="$T/p13-$v"; fixture "$C"; repair "$C" PLAN_SHARED_REPAIR_S=$v
  [ "$(secs "$C")" = "$w" ] && ok || bad "P13 PLAN_SHARED_REPAIR_S=$v must give $w, got $(secs "$C")"
  if [ "$v" != 900 ]; then
    grep -q "PLAN_SHARED_BADKNOB PLAN_SHARED_REPAIR_S=$v" "$C/pipeline.log" && ok || bad "P13 $v must write BADKNOB"
  fi
done

echo "plan-shared-files.bh-11476: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
