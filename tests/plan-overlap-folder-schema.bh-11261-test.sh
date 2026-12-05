#!/bin/bash
# tests/plan-overlap-folder-schema.bh-11261-test.sh — BH-11261 (BH-9925.4): a
# project's schema path leaves the additive shared-files list (BH-9922) when
# its schema is a folder.
#
# THE RULE (bin/lib/additive-overlap.sh ao_folder_schema). An entry
# `<dir>/<name>.prisma` is skipped when the main checkout "$AO_REPO_DIR" has no
# file at that path AND `<dir>/<name>/` holds a *.prisma file. Every other case
# keeps the entry (the BH-9922 behavior).
#
# The REAL scripts run in scratch dirs. No network: the jobs client is a stub,
# and a fake gh and a fake curl on PATH record any call (B0 asserts 0).
#   L1-L10  ao_entry on the decision table of the plan
#   L11     ao_paths output (folder repo; knob off)
#   P1-P3   bin/plan-overlap.sh: a folder-schema repo defers a pair on one
#           area file and on the old path; a single-file repo keeps additive-only
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
FX="$DIR/tests/fixtures/bh-9922-project-3"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "jq missing — skipping"; exit 0; }
LIB="$DIR/bin/lib/additive-overlap.sh"
SCH=prisma/schema.prisma

# The budget seam: a gh or curl that is ever run is a real vendor call.
mkdir -p "$T/stub"
printf '#!/bin/bash\necho "gh $*" >> "%s/vendor-calls"\nexit 99\n' "$T" > "$T/stub/gh"
printf '#!/bin/bash\necho "curl $*" >> "%s/vendor-calls"\nexit 99\n' "$T" > "$T/stub/curl"
chmod +x "$T/stub/gh" "$T/stub/curl"
: > "$T/vendor-calls"
mkdir -p "$T/lh"

# repo <name> <relpath>... — a fresh scratch repo; a path that ends / is a dir,
# any other path is a file with one model in it.
repo() {
  local r="$T/repos/$1" p; shift
  scratch_rm "$r"; mkdir -p "$r"
  for p in "$@"; do
    case "$p" in
      */) mkdir -p "$r/$p" ;;
      *)  mkdir -p "$(dirname "$r/$p")"; printf 'model M%s {\n  id Int @id\n}\n' "$RANDOM" > "$r/$p" ;;
    esac
  done
  echo "$r"
}
# entry <repo> <path> [env...] -> "<out>|rc=<rc>" (knob unset unless env sets it)
entry() {
  local r="$1" p="$2"; shift 2
  env -u PLAN_OVERLAP_ADDITIVE_FILES HARNESS="$T/lh" LANE_GATE_DISABLE=1 AO_REPO_DIR="$r" PATH="$T/stub:$PATH" "$@" \
    bash -c '. "$1" || exit 90; ao_entry "$2"; echo "|rc=$?"' _ "$LIB" "$p" | tr -d '\n'
}

# ============================== L. the lib ==============================
# L1 no single file, a flat folder -> dropped (THE BUG: today it matches)
r=$(repo l1 prisma/schema/a.prisma)
out=$(entry "$r" "$SCH"); [ "$out" = "|rc=1" ] && ok || bad "L1: a folder schema must drop $SCH, got [$out]"
# L2 a nested area folder -> dropped
r=$(repo l2 prisma/schema/finance/a.prisma)
out=$(entry "$r" "$SCH"); [ "$out" = "|rc=1" ] && ok || bad "L2: a nested folder schema must drop $SCH, got [$out]"
# L3 a project list that names db/schema.prisma -> dropped for db/schema/
r=$(repo l3 db/schema/x.prisma)
out=$(entry "$r" db/schema.prisma PLAN_OVERLAP_ADDITIVE_FILES="db/schema.prisma docs/API.md")
[ "$out" = "|rc=1" ] && ok || bad "L3: a folder schema must drop db/schema.prisma, got [$out]"
out=$(entry "$r" docs/API.md PLAN_OVERLAP_ADDITIVE_FILES="db/schema.prisma docs/API.md")
[ "$out" = "docs/API.md|rc=0" ] && ok || bad "L3: docs/API.md stays on that list, got [$out]"
# L4 mid-split: the file AND the folder -> kept
r=$(repo l4 "$SCH" prisma/schema/a.prisma)
out=$(entry "$r" "$SCH"); [ "$out" = "$SCH|rc=0" ] && ok || bad "L4: mid-split keeps $SCH, got [$out]"
# L5 today's single file (the project-3 fixture) -> kept
r=$(repo l5 prisma/); cp "$FX/schema.prisma" "$r/$SCH"
out=$(entry "$r" "$SCH"); [ "$out" = "$SCH|rc=0" ] && ok || bad "L5: a single-file schema keeps $SCH, got [$out]"
# L6 the folder holds no .prisma file -> kept
r=$(repo l6 prisma/schema/); printf 'notes\n' > "$r/prisma/schema/README.md"
out=$(entry "$r" "$SCH"); [ "$out" = "$SCH|rc=0" ] && ok || bad "L6: a folder with no .prisma keeps $SCH, got [$out]"
# L7 no checkout: AO_REPO_DIR unset, or a path that does not exist -> kept
out=$(env -u PLAN_OVERLAP_ADDITIVE_FILES -u AO_REPO_DIR HARNESS="$T/lh" LANE_GATE_DISABLE=1 PATH="$T/stub:$PATH" \
  bash -c '. "$1" || exit 90; ao_entry "$2"; echo "|rc=$?"' _ "$LIB" "$SCH" | tr -d '\n')
[ "$out" = "$SCH|rc=0" ] && ok || bad "L7: AO_REPO_DIR unset keeps $SCH, got [$out]"
out=$(entry "$T/repos/nowhere" "$SCH"); [ "$out" = "$SCH|rc=0" ] && ok || bad "L7: a missing checkout keeps $SCH, got [$out]"
# L8 a near-miss folder (prisma/schemas/) -> kept
r=$(repo l8 prisma/schemas/a.prisma)
out=$(entry "$r" "$SCH"); [ "$out" = "$SCH|rc=0" ] && ok || bad "L8: prisma/schemas/ is not the schema folder, got [$out]"
# L9 a non-.prisma entry is never dropped
r=$(repo l9 docs/DATABASE/x.prisma)
out=$(entry "$r" docs/DATABASE.md); [ "$out" = "docs/DATABASE.md|rc=0" ] && ok || bad "L9: docs/DATABASE.md stays, got [$out]"
# L9b a non-.prisma entry whose own path is a dir of .prisma files -> kept
r=$(repo l9b docs/DATABASE.md/x.prisma)
out=$(entry "$r" docs/DATABASE.md); [ "$out" = "docs/DATABASE.md|rc=0" ] && ok || bad "L9b: only a .prisma entry is dropped, got [$out]"
# L10 prisma/schema is a regular file, not a dir -> kept
r=$(repo l10 prisma/schema)
out=$(entry "$r" "$SCH"); [ "$out" = "$SCH|rc=0" ] && ok || bad "L10: a file named prisma/schema keeps $SCH, got [$out]"

# L11 ao_paths: the folder repo drops only the schema; knob off prints nothing
r=$(repo l11 prisma/schema/a.prisma)
out=$(env -u PLAN_OVERLAP_ADDITIVE_FILES HARNESS="$T/lh" LANE_GATE_DISABLE=1 AO_REPO_DIR="$r" PATH="$T/stub:$PATH" \
  bash -c '. "$1" || exit 90; ao_paths' _ "$LIB")
! grep -qxF "$SCH" <<<"$out" && grep -qxF docs/API.md <<<"$out" && grep -qxF changelog.d/ <<<"$out" && ok \
  || bad "L11: ao_paths on a folder repo must drop $SCH and keep docs/API.md, got [$out]"
out=$(env HARNESS="$T/lh" LANE_GATE_DISABLE=1 AO_REPO_DIR="$r" PLAN_OVERLAP_ADDITIVE_FILES=off PATH="$T/stub:$PATH" \
  bash -c '. "$1" || exit 90; ao_paths; echo "rc=$?"' _ "$LIB")
[ "$out" = rc=0 ] && ok || bad "L11: knob off must print an empty list, got [$out]"
# L11b the cache is filled before AO_REPO_DIR is set: the drop still applies
out=$(env -u PLAN_OVERLAP_ADDITIVE_FILES -u AO_REPO_DIR HARNESS="$T/lh" LANE_GATE_DISABLE=1 PATH="$T/stub:$PATH" \
  bash -c '. "$1" || exit 90; ao_paths >/dev/null; AO_REPO_DIR="$2"; ao_entry "$3"; echo "|rc=$?"' _ "$LIB" "$r" "$SCH" | tr -d '\n')
[ "$out" = "|rc=1" ] && ok || bad "L11b: a cache filled before AO_REPO_DIR must still drop $SCH, got [$out]"

# ============================== P. plan-overlap.sh ==============================
W="$T/W"
cat > "$T/jobs-client.stub.sh" <<SH
JOBS_BOX=box-test
[ -r "\$HARNESS/bin/lib/jobs/jobs.sh" ] && . "\$HARNESS/bin/lib/jobs/jobs.sh"
_jobs_req() {
  case "\$1 \$2" in
    "GET /api/file-claims?project=project-3") echo '{"claims":[],"truncated":false}' ;;
    "GET /api/conflict-hotspots?project=project-3&limit="*) echo '{"project":"project-3","run":null,"hotspots":[],"total":0,"truncated":false}' ;;
    "PUT /api/jobs/"*"/artifacts") echo '{"ok":true}' ;;
    *) return 1 ;;
  esac
}
SH
scratch_rm "$W"
mkdir -p "$W/bin/lib" "$W/env" "$W/flags" "$W/logs" "$W/builds" "$W/state/claims/project-3"
cp "$T/jobs-client.stub.sh" "$W/bin/jobs-client.sh"
for L in bin/plan-overlap.sh bin/touch-files.sh bin/planned-files.sh bin/lib/jobs/jobs.sh; do
  scratch_install_closure "$L" "$W" >/dev/null || bad "setup: closure of $L"
done
printf 'project-3  example-org/project-3   ob  -  0 local -\n' > "$W/fleet.conf"
bdir() { echo "$W/builds/project-3-$1-20261201180000"; }
build() { # build <KEY> <plan.md> — a live build dir whose plan declares its files
  local K="$1" D; D=$(bdir "$K")
  scratch_rm "$D"; mkdir -p "$D"
  cp "$2" "$D/plan.md"
  printf '{"key":"%s"}\n' "$K" > "$D/ticket-meta.json"
  bash "$W/bin/planned-files.sh" "$D" >/dev/null 2>&1
  env HARNESS="$W" bash "$W/bin/touch-files.sh" "$D" project-3 >/dev/null 2>&1
}
reset() { scratch_rm "$W/builds"; scratch_rm "$W/state"; scratch_rm "$W/logs"; mkdir -p "$W/builds" "$W/state/claims/project-3" "$W/logs"; }
po() { # po <KEY> <repo> -> RC OUT
  OUT=$(env -u PLAN_OVERLAP_ADDITIVE_FILES LANE_GATE_DISABLE=1 PATH="$T/stub:$PATH" HARNESS="$W" PLAN_OVERLAP_REPO="$2" \
        bash "$W/bin/plan-overlap.sh" project-3 "$(bdir "$1")" 2>"$T/err.txt")
  RC=$?
}
mkplan() { # mkplan <out> <file> <sentence>
  printf '# Plan\n\n## Files to touch\n\n- `%s` — %s\n\n## Tasks\n\n%s\n' "$2" "$3" "$3" > "$1"
}
hlog() { cat "$W/logs/plan-hotspot.log" 2>/dev/null; }

# The folder-schema repo: no prisma/schema.prisma, area files under prisma/schema/.
FR=$(repo pfold prisma/schema/finance.prisma prisma/schema/events.prisma)
printf 'model Invoice {\n  id Int @id\n}\nmodel Payment {\n  id Int @id\n}\n' > "$FR/prisma/schema/finance.prisma"
git -C "$FR" init -q && git -C "$FR" add -A && git -C "$FR" -c user.email=t@t -c user.name=t commit -q -m fixture || bad "fixture folder repo"

# P1 two plans on one area file, different models -> an ordinary collision
AF=prisma/schema/finance.prisma
reset
mkplan "$T/p1a.md" "$AF" "add a field to model Invoice."
mkplan "$T/p1b.md" "$AF" "add a field to model Payment."
build TK-1 "$T/p1a.md"; build TK-2 "$T/p1b.md"
po TK-1 "$FR"
[ "$RC" = 1 ] && [ "$OUT" = "OVERLAP_DEFER TK-1 vs TK-2 files=[$AF,$AF]" ] && ok \
  || bad "P1: a pair on one area file must defer, rc=$RC out=[$OUT] err=[$(cat "$T/err.txt")]"
! grep -q additive-only <<<"$(hlog)" && ok || bad "P1: no additive-only line for an area file, log=[$(hlog)]"
# P2 two plans that still name the old single file in a folder repo -> collision
reset
mkplan "$T/p2a.md" "$SCH" "add a field to model Invoice."
mkplan "$T/p2b.md" "$SCH" "add a field to model Payment."
build TK-1 "$T/p2a.md"; build TK-2 "$T/p2b.md"
po TK-1 "$FR"
[ "$RC" = 1 ] && [ "$OUT" = "OVERLAP_DEFER TK-1 vs TK-2 files=[$SCH,$SCH]" ] && ok \
  || bad "P2: the dropped entry must stay a collision, rc=$RC out=[$OUT]"
! grep -q additive-only <<<"$(hlog)" && ok || bad "P2: no additive-only line, log=[$(hlog)]"
# P3 control: a single-file repo keeps today's additive-only verdict
SR=$(repo psingle prisma/); cp "$FX/schema.prisma" "$SR/$SCH"
git -C "$SR" init -q && git -C "$SR" add -A && git -C "$SR" -c user.email=t@t -c user.name=t commit -q -m fixture || bad "fixture single repo"
reset; build TK-815 "$FX/plan-TK-815.md"; build TK-826 "$FX/plan-TK-826.md"
po TK-815 "$SR"
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok || bad "P3: a single-file schema keeps the BH-9922 build, rc=$RC out=[$OUT]"
hlog | grep -q "PLAN_HOTSPOT TK-815 choice=build vs TK-826 additive-only files=\[$SCH,$SCH\]" && ok \
  || bad "P3: logs/plan-hotspot.log must say additive-only, got [$(hlog)]"

# B0 the budget: no real vendor call in the whole suite
[ ! -s "$T/vendor-calls" ] && ok || bad "B0: the suite made real vendor calls: $(head -3 "$T/vendor-calls")"

echo "plan-overlap-folder-schema.bh-11261: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && echo PASS
[ "$FAIL" -eq 0 ]
