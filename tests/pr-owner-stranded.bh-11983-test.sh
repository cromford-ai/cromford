#!/bin/bash
# tests/pr-owner-stranded.bh-11983-test.sh — BH-11983: po_enroll
# (bin/lib/pr-owner/enroll.sh) re-checks a conductor row in HEAD_MOVED or
# WAIT_REVIEW that is stranded on a head the PR no longer has, and never
# overwrites a row that is already on the PR's head or that a conductor moved
# after the sweep read it.
#
# Every case runs bin/pr-owner-sweep.sh whole, against a stub gh and a
# file-backed jobs worker behind a curl shim. No network, no secret, and the
# sweep's clock is pinned. The stubs follow tests/pr-owner-enroll.bh-3929-test.sh.
# hub-load: po_enroll is only reachable through the real sweep, which loads jobs-client.sh and fleet-conf.sh; lane-alert.sh and merge-conductor.sh are stubs.
#   HARNESS_TEST_SANDBOX=1 bash tests/pr-owner-stranded.bh-11983-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq      >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v python3 >/dev/null || { echo "python3 missing — skipping"; exit 0; }

NOW=1790000000                      # 2026-09-21T14:13:20Z, pinned
OLD=2026-09-01T00:00:00Z            # every PR moved long before the grace window
A=example-org/demo-os;  PA=demo-os
sha() { printf "$1%.0s" $(seq 40); }
HA=$(sha a); HB=$(sha d)   # head A: the row's old head; head B: the PR's new one

H="$T/h"; W="$H/w"
mkdir -p "$H/bin" "$H/logs" "$H/locks" "$H/flags" "$H/state" "$H/env" "$H/fx" "$W" "$T/fakebin"
export HARNESS="$H"
ln -sf "$DIR/bin/fleet-conf.sh" "$H/bin/fleet-conf.sh"
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr"; chmod +x "$T/fakebin/restpr"
printf '%s %s https://demo.example - 2 box-demo\n' "$PA" "$A" > "$H/fleet.conf"
export FLEET_CONF="$H/fleet.conf"
printf 'HARNESS_SECRET=fixture-secret\nJOBS_URL=https://jobs.test\n' > "$H/env/global.env"
export GH_TOKEN=tok-fixture-1 GH_BUDGET_TTL_S=0 GH_ETAG=0 PR_OWNER_NOW="$NOW"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HARNESS/alerts.log"\nexit "$(cat "$HARNESS/w/alert-rc" 2>/dev/null || echo 0)"\n' > "$H/bin/lane-alert.sh"
printf '#!/bin/bash\necho "MC_ONLY_PR=${MC_ONLY_PR:-}" >> "$HARNESS/spawns.log"\n' > "$H/bin/merge-conductor.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "${FAKE_BOX:-local}"\n' > "$H/bin/box-for.sh"
chmod +x "$H/bin/lane-alert.sh" "$H/bin/merge-conductor.sh" "$H/bin/box-for.sh"
# The stubs above are written FIRST: the closure install never overwrites (D46).
for s in bin/pr-owner-sweep.sh bin/jobs-client.sh bin/alert-line.sh; do
  scratch_install_closure "$s" "$H" >/dev/null || { echo "closure install failed: $s"; exit 1; }
done
[ -f "$H/bin/lib/jobs/queue.sh" ] || { echo "fixture: bin/lib/jobs/*.sh missing beside the installed jobs-client.sh"; exit 1; }
scratch_install_closure bin/lib/hub-box.sh "$H" >/dev/null || exit 1; export BOX_NAME=box-hub HUB_BOX_NAME=box-hub

# ---- the gh stub: CLI lists from fixtures, REST answers with status lines ----
cat > "$T/fakebin/gh" <<'SH'
#!/bin/bash
FX="$HARNESS/fx"
printf '%s\n' "$*" >> "$HARNESS/gh-calls.log"
case "$*" in
  "api rate_limit"*) echo '{"resources":{"core":{"remaining":4000,"limit":5000,"reset":2000000000},"graphql":{"remaining":4000,"limit":5000,"reset":2000000000}}}'; exit 0 ;;
  *"pr merge"*) printf 'GH %s\n' "$*" >> "$HARNESS/writes.log"; exit 1 ;;
  *"pr list -R "*"--state open"*) s=$(sed -nE 's/.*-R ([^ ]+).*/\1/p' <<<"$*"); cat "$FX/${s//\//_}.open.json" 2>/dev/null || echo '[]'; exit 0 ;;
  *"pr list"*) echo '[]'; exit 0 ;;
  "api repos/"*) echo 1234; exit 0 ;;
  *"api -i -X POST repos/"*|*"api -i -X PATCH repos/"*)
    printf 'GH %s\n' "$*" >> "$HARNESS/writes.log"
    case "$*" in *"-X PATCH repos/"*"/pulls/"*) n=$(sed -nE 's#.*/pulls/([0-9]+).*#\1#p' <<<"$*"); touch "$FX/closed-$n" ;; esac
    restpr --raw 200 '{}'; exit 0 ;;
  *"api -i -X GET repos/"*"/actions/runs?head_sha="*)
    h=$(sed -nE 's/.*head_sha=([0-9a-f]+).*/\1/p' <<<"$*")
    [ -f "$FX/runs-$h.status" ] && { restpr --raw "$(cat "$FX/runs-$h.status")" '{"message":"x"}'; exit 0; }
    restpr --runs - < "$FX/runs-$h" 2>/dev/null || restpr --runs; exit 0 ;;
  *"api -i -X GET repos/"*"/pulls/"*)
    n=$(sed -nE 's#.*/pulls/([0-9]+).*#\1#p' <<<"$*")
    # H8: the conductor moves the row between the sweep's row read and its lock.
    [ -f "$FX/pull-hook" ] && . "$FX/pull-hook"
    if [ -f "$FX/pull-$n.status" ]; then restpr --raw "$(cat "$FX/pull-$n.status")" '{"message":"API rate limit exceeded"}'; exit 0; fi
    if [ -f "$FX/closed-$n" ]; then restpr --raw 200 '{"state":"closed","merged_at":null}'; exit 0; fi
    restpr --raw 200 "$(cat "$FX/pull-$n.json")"; exit 0 ;;
esac
exit 1
SH
chmod +x "$T/fakebin/gh"

# ---- the jobs worker: one file per row, every write logged in order ---------
cat > "$T/fakebin/curl" <<'SH'
#!/bin/bash
W="$HARNESS/w"; URL="${!#}"; M=GET; BODY=""
while [ $# -gt 0 ]; do case "$1" in -X) M="$2"; shift 2 ;; --data-binary) BODY="$2"; shift 2 ;; *) shift ;; esac; done
case "$BODY" in @*) BODY=$(cat "${BODY#@}") ;; esac
P="${URL#https://jobs.test}"
ans() { printf '%s\n%s\n' "$2" "$1"; exit 0; }
if [ "$M" != GET ]; then
  printf 'JOBS %s %s %s\n' "$M" "${P%%\?*}" "$BODY" >> "$HARNESS/writes.log"
  case "$P" in
    /api/settings) [ -f "$W/settings-down" ] && ans 500 '{"error":"down"}'
      k=$(jq -r .key <<<"$BODY"); mkdir -p "$W/settings"; jq -r .value <<<"$BODY" > "$W/settings/$k"; ans 200 '{"ok":true}' ;;
    /api/pr-attempts) [ -f "$W/attempt-put-fail" ] && ans 500 '{"error":"down"}'
      mkdir -p "$W/attempts"; touch "$W/attempts/$(jq -r '"\(.repo|gsub("/";"_"))-\(.number)-\(.kind)-\(.sha)"' <<<"$BODY")"; ans 200 '{"ok":true}' ;;
    /api/pr-owners*) ans 200 '{"ok":true,"as_of":"2026-09-21T14:13:20Z"}' ;;
  esac
  ans 200 '{"ok":true}'
fi
printf 'JOBS GET %s\n' "$P" >> "$HARNESS/reads.log"
dec() { printf '%b' "${1//%/\\x}"; }
case "$P" in
  /api/settings/*) [ -f "$W/settings-down" ] && ans 500 '{"error":"down"}'
    k="${P#/api/settings/}"; [ -f "$W/settings/$k" ] || ans 404 '{"error":"no such setting"}'
    ans 200 "$(jq -nc --arg k "$k" --arg v "$(cat "$W/settings/$k")" '{setting:{key:$k,value:$v}}')" ;;
  /api/pr-attempts\?*) q=$(dec "${P#*\?}")
    r=$(sed -nE 's/.*repo=([^&]+).*/\1/p' <<<"$q"); n=$(sed -nE 's/.*number=([0-9]+).*/\1/p' <<<"$q")
    k=$(sed -nE 's/.*kind=([^&]+).*/\1/p' <<<"$q"); s=$(sed -nE 's/.*sha=([0-9a-f]+).*/\1/p' <<<"$q")
    [ -f "$W/attempts-down" ] && ans 500 '{"error":"down"}'
    [ -f "$W/attempts/${r//\//_}-$n-$k-$s" ] && ans 200 '{"rows":[{}]}'; ans 404 '{"error":"no rows"}' ;;
  /api/pr-state\?*) q=$(dec "${P#*\?}"); r=$(sed -nE 's/.*repo=([^&]+).*/\1/p' <<<"$q")
    [ -n "$r" ] || ans 404 '{"error":"no rows"}'
    [ -f "$W/prstate-down-${r//\//_}" ] && ans 500 '{"error":"down"}'
    [ -s "$W/prstate-${r//\//_}.json" ] && ans 200 "$(cat "$W/prstate-${r//\//_}.json")"; ans 404 '{"error":"no rows"}' ;;
  /api/verdict\?*) [ -f "$W/verdict-down" ] && ans 500 '{"error":"down"}'
    n=$(sed -nE 's/.*pull%2F([0-9]+).*/\1/p' <<<"$P")
    [ -f "$W/verdict-$n.json" ] && ans 200 "$(cat "$W/verdict-$n.json")"; ans 404 '{"error":"no verdict"}' ;;
  /api/verdicts\?*) ans 200 '{"standing":null}' ;;
  /api/jobs*) ans 200 '{"jobs":[]}' ;;
  /api/queue*) ans 200 '{"queue":[]}' ;;
esac
ans 404 '{"error":"no rows"}'
SH
chmod +x "$T/fakebin/curl"
export PATH="$T/fakebin:$PATH"

# ---- fixtures ---------------------------------------------------------------
# pr_open <slug> <num> <author> <branch> [draft] — appends to the open list
pr_open() {
  local f="$H/fx/${1//\//_}.open.json"; [ -s "$f" ] || echo '[]' > "$f"
  jq --argjson n "$2" --arg a "$3" --arg b "$4" --arg s "$1" --arg h "$5" --argjson d "${6:-false}" --arg t "$OLD" \
    '. + [{number:$n,title:"scratch tool",headRefName:$b,headRefOid:$h,author:{login:$a},labels:[],body:"",
           mergeable:"MERGEABLE",updatedAt:$t,createdAt:$t,url:("https://github.com/"+$s+"/pull/"+($n|tostring)),isDraft:$d}]' \
    "$f" > "$f.t" && mv "$f.t" "$f"
}
# pr_rest <slug> <num> <head> <mergeable_state> [draft] — the REST pull object
pr_rest() {
  jq -nc --arg s "$1" --argjson n "$2" --arg h "$3" --arg ms "$4" --argjson d "${5:-false}" \
    '{number:$n,state:"open",merged_at:null,html_url:("https://github.com/"+$s+"/pull/"+($n|tostring)),draft:$d,
      mergeable_state:$ms,mergeable:true,labels:[],updated_at:"2026-09-01T00:00:00Z",
      head:{sha:$h,ref:"feature/x",repo:{full_name:$s}},base:{ref:"main",repo:{full_name:$s}}}' > "$H/fx/pull-$2.json"
}
approve() { # approve <num> <sha>
  jq -nc --arg s "$2" '{verdict:"APPROVE",artifacts:[{artifact_kind:"verdict",detail:({reviewed_sha:$s,settled:true}|tojson)}]}' > "$W/verdict-$1.json"
}
green() { printf 'completed|success\n' > "$H/fx/runs-$1"; }
KEY="$A#41"; ROWS="$H/state/merge-conductor/pr-state.tsv"
OLD_S=$(date -u -d "$OLD" +%s)
reset() {
  scratch_rm "$H/fx"; scratch_rm "$W"; scratch_rm "$H/logs"; scratch_rm "$H/state"; scratch_rm "$H/locks"
  mkdir -p "$H/fx" "$W" "$H/logs" "$H/state/merge-conductor" "$H/locks"
  rm -f "$H/writes.log" "$H/gh-calls.log" "$H/alerts.log" "$H/spawns.log"
  touch "$H/flags/pr-state-rows"
}
# pr <list head> <rest head> [branch] — the open PR #41, clean, CI green on both heads
pr() { pr_open "$A" 41 operator "${3:-feature/x}" "$1"; pr_rest "$A" 41 "$2" clean; green "$HA"; green "$HB"; }
# row <state> <head> [since-epoch] — the conductor's row, in its file and in D1
row() {
  local s="${3:-$OLD_S}"
  printf '%s\t%s\t%s\t%s\t%s\t-\theld\thttps://x\n' "$KEY" "$1" "$s" "$2" "$2" > "$ROWS"
  jq -nc --arg r "$A" --arg s "$1" --arg h "$2" --arg t "$(date -u -d "@$s" +%Y-%m-%dT%H:%M:%SZ)" \
    '{rows:[{id:7,repo:$r,number:41,state:$s,reason:"held",head:$h,since:$t}]}' > "$W/prstate-${A//\//_}.json"
}
# CI's shape: the sweep's child never sees HARNESS_TEST_SANDBOX.
sweep() { env -u HARNESS_TEST_SANDBOX "$H/bin/pr-owner-sweep.sh" "$PA" >/dev/null 2>&1; }
tsvrow() { awk -F'\t' -v k="$KEY" '$1==k' "$ROWS" 2>/dev/null; }
waitspawn() { wait_for 5 test -s "$H/spawns.log"; }   # the keyed conductor is a detached child of the sweep
# The sweep logs its one spawn before it exits, so its absence is a fact with no
# wait. H1 and H2 assert that the line is there when a spawn happens.
nospawn() { [ ! -s "$H/spawns.log" ] && ! grep -q 'keyed conductor run spawned' <<<"$(LOG)"; }
attempts() { grep 'JOBS PUT /api/pr-attempts' "$H/writes.log" 2>/dev/null; }
rowputs()  { grep 'JOBS [A-Z]* /api/\(ledger\|pr-state\|pr-attempts\|events\)' "$H/writes.log" 2>/dev/null | grep -v '"kind":"pr_health"'; }
LOG() { cat "$H/logs/pr-owner-sweep.log" 2>/dev/null; }
swept() { grep -q ' tick totals: ' <<<"$(LOG)" && ok || bad "$1: the sweep did not complete: $(LOG | tail -3)"; }
# untouched <case> <row before> — no conductor write of any kind, and no spawn
untouched() {
  swept "$1"
  [ -z "$(rowputs)" ] && ok || bad "$1: nothing may be written: $(rowputs)"
  [ "$(tsvrow)" = "$2" ] && ok || bad "$1: the row must not change: want [$2] got [$(tsvrow)]"
  nospawn && ok || bad "$1: nothing may spawn: $(cat "$H/spawns.log" 2>/dev/null)"
}

# ============================================================================
# H1, H2. stranded on head A, head B approved, green and clean: READY on head B
# ============================================================================
for c in "H1 HEAD_MOVED" "H2 WAIT_REVIEW"; do
  read -r n st <<<"$c"
  reset; pr "$HB" "$HB"; approve 41 "$HB"; row "$st" "$HA"
  sweep; swept "$n"
  [ "$(tsvrow | cut -f2,4,5)" = "READY	$HB	$HB" ] && ok || bad "$n: a stranded $st must be READY on head B: $(tsvrow)"
  [ "$(attempts | grep '"kind":"enrolled"' | grep -c "\"sha\":\"$HB\"")" = 1 ] && ok || bad "$n: one enrolled attempt row on head B: $(attempts)"
  [ "$(LOG | grep -c "keyed conductor run spawned: $KEY\$")" = 1 ] && ok || bad "$n: the sweep must log its spawn: $(LOG | tail -3)"
  waitspawn
  [ "$(cat "$H/spawns.log" 2>/dev/null)" = "MC_ONLY_PR=$KEY" ] && ok || bad "$n: exactly one keyed spawn: $(cat "$H/spawns.log" 2>/dev/null)"
done

# ============================================================================
# H3. the push has no verdict yet on head B: WAIT_CI on head B and nothing else
# ============================================================================
for st in WAIT_LEAD HEAD_MOVED WAIT_REVIEW; do
  reset; pr "$HB" "$HB"; approve 41 "$HA"; row "$st" "$HA"
  sweep; swept "H3 $st"
  [ "$(tsvrow | cut -f2,4,5)" = "WAIT_CI	$HB	-" ] && ok || bad "H3: a stranded $st with no verdict on head B must be WAIT_CI on head B, reviewed -: $(tsvrow)"
  [ -z "$(attempts)" ] && ok || bad "H3 $st: no attempt row: $(attempts)"
  nospawn && ok || bad "H3 $st: no spawn: $(cat "$H/spawns.log" 2>/dev/null)"
done

# ============================================================================
# H4 to H6, H9. rows the re-check must not take
# ============================================================================
for st in HEAD_MOVED WAIT_REVIEW; do # H4: on the PR's own head
  reset; pr "$HB" "$HB"; approve 41 "$HB"; row "$st" "$HB"; R=$(tsvrow)
  sweep; untouched "H4 $st" "$R"
done
reset; pr "$HB" "$HB"; approve 41 "$HB"; row HEAD_MOVED "$HA" $((NOW - 60)); R=$(tsvrow)
sweep; untouched "H5 inside the grace window" "$R"
reset; pr "$HB" "$HB" ticket/TK-41; approve 41 "$HB"; row HEAD_MOVED "$HA"; R=$(tsvrow)
sweep; untouched "H6 a ticket/* branch" "$R"
for st in BLOCKED_HUMAN REBASING; do # H9: a hand-off
  reset; pr "$HB" "$HB"; approve 41 "$HB"; row "$st" "$HA"; R=$(tsvrow)
  sweep; untouched "H9 $st" "$R"
done

# ============================================================================
# H7. a stale open list: it says head A, the PR and the row are on head B.
#     HEAD_MOVED has an APPROVE on head B, so a decline that came only under the
#     lock would already have written the attempt row.
# ============================================================================
for st in HEAD_MOVED WAIT_LEAD; do
  reset; pr "$HA" "$HB"; row "$st" "$HB"; R=$(tsvrow)
  [ "$st" = HEAD_MOVED ] && approve 41 "$HB"
  sweep; untouched "H7 $st" "$R"
  grep -q 'pulls/41' "$H/gh-calls.log" && ok || bad "H7 $st: the head must be read again, or this case proves nothing"
  grep -q "row-moved" <<<"$(LOG)" && bad "H7 $st: the row did not move, the list was old: $(LOG | tail -4)" || ok
done

# ============================================================================
# H8. a conductor moves the row to head B after the sweep read it, before the
#     sweep's lock. READY path (B approved) and WAIT_CI path (no verdict on B).
#     The hook records the row it found, which proves the order.
# ============================================================================
for path in READY WAIT_CI; do
  reset; pr "$HB" "$HB"; row HEAD_MOVED "$HA"
  [ "$path" = READY ] && approve 41 "$HB"
  M=$(printf '%s\tHEAD_MOVED\t%s\t%s\t-\t-\tmoved\thttps://x' "$KEY" "$NOW" "$HB")
  printf '%s\n' "$M" > "$H/fx/moved.tsv"
  printf 'cut -f2,4 "%s" > "$FX/hook-saw"; cp "$FX/moved.tsv" "%s"\n' "$ROWS" "$ROWS" > "$H/fx/pull-hook"
  sweep; swept "H8 $path"
  [ "$(cat "$H/fx/hook-saw" 2>/dev/null)" = "HEAD_MOVED	$HA" ] && ok || bad "H8 $path: the hook must see the row on head A: $(cat "$H/fx/hook-saw" 2>/dev/null)"
  [ "$(tsvrow)" = "$M" ] && ok || bad "H8 $path: the row a conductor just moved must stay: $(tsvrow)"
  grep -q "enroll-deferred $KEY row-moved" <<<"$(LOG)" && ok || bad "H8 $path: row-moved is logged: $(LOG | tail -4)"
  grep -q "enrolled $KEY" <<<"$(LOG)" && bad "H8 $path: nothing was enrolled: $(LOG | tail -4)" || ok
  [ -z "$(grep 'PUT /api/ledger' <<<"$(rowputs)")" ] && ok || bad "H8 $path: no conductor ledger row: $(rowputs)"
  nospawn && ok || bad "H8 $path: nothing may spawn: $(cat "$H/spawns.log" 2>/dev/null)"
done
# H8b: a hand-off that lands in the same window, still on head A, stays too
reset; pr "$HB" "$HB"; row HEAD_MOVED "$HA"
M=$(printf '%s\tREBASING\t%s\t%s\t-\t-\trebase\thttps://x' "$KEY" "$NOW" "$HA")
printf '%s\n' "$M" > "$H/fx/moved.tsv"
printf 'cp "$FX/moved.tsv" "%s"\n' "$ROWS" > "$H/fx/pull-hook"
sweep; untouched "H8b REBASING" "$M"
grep -q "enroll-deferred $KEY row-moved" <<<"$(LOG)" && ok || bad "H8b: row-moved is logged: $(LOG | tail -4)"

# ============================================================================
# W1. the header of enroll.sh and 10-hooks.md hold no line over 80 columns,
#     except a line that is one Markdown link.
# ============================================================================
W1=$(python3 - "$DIR/bin/lib/pr-owner/enroll.sh" "$DIR/docs/PR-OWNERSHIP.d/10-hooks.md" <<'PY'
import re, sys
enroll, hooks = (open(p, encoding="utf-8").read().splitlines() for p in sys.argv[1:3])
head = []
for l in enroll:
    if l.startswith("_po_log()"): break
    head.append(l)
else:
    print("no _po_log() line: the header end was not found")
if len(head) < 20 or len(hooks) < 100: print("a file is shorter than expected")
for name, lines in (("enroll.sh", head), ("10-hooks.md", hooks)):
    for i, l in enumerate(lines, 1):
        if len(l) > 80 and not re.fullmatch(r"\[[^\]]*\]\([^)]*\)\.?", l): print(f"{name}:{i} ({len(l)})")
PY
)
[ -z "$W1" ] && ok || bad "W1: lines over 80 columns: $W1"

echo "pr-owner-stranded.bh-11983: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
