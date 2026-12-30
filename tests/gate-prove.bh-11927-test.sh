#!/bin/bash
# tests/gate-prove.bh-11927-test.sh — the nightly proof of a gate (BH-11938,
# slice 0 of BH-11927): the registry, the ledger wrapper, bin/gate-prove.sh, the
# hub lane and the gate-after hooks.
#
#   R1,R2      bin/lib/gate-registry.sh: the shipped row; each invalid shape is
#              rc 2 with no row on stdout
#   L1,L2      bin/lib/gate-ledger.sh: every page, or rc 2 with no row
#   P1-P5,P9,P10  the real bin/gate-prove.sh, from the registry row to the
#              stored gate_proof row and the alert
#   P6         the rendered hub crontab holds the lane line; no other box does
#   P7         no new script calls a model or sets a total time limit
#   P8         bin/lib/gate-after.sh, and the real `prepush gate` span of
#              bin/lib/rb/pr.sh with a recording hook
#
# Each case has its own harness dir, ledger file and temp dir under $T/<case>.
# The jobs client and alert-line.sh are fakes that write one order log, and a
# fake curl records any network call (P9 asserts there was none).
# hub-load: writes a stub of the jobs client into a scratch harness; no real hub script runs
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/gate-prove.bh-11927-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
# is <label> <want> <got>
is() { [ "$2" = "$3" ] && ok || bad "$1: want [$2] got [$3]"; }
GATE=rls-on-create-table
chmod 711 "$T"   # P10 runs an example as nobody, who must reach the temp dir

# P6's renders take 5 to 14 s each, so they run beside the other cases, 3 at a time.
mkdir -p "$T/cron"
for b in "$DIR"/cron/boxes/*.d; do b=${b##*/}; case "$b" in _*) ;; *) echo "${b%.d}" ;; esac; done \
  | xargs -P 3 -I{} bash -c 'bash "$1/bin/render-cron.sh" "$2" > "$3/$2"' _ "$DIR" {} "$T/cron" 2>"$T/cron.err" &
P6PID=$!

# ── the scratch harness ─────────────────────────────────────────────────────
H0="$T/h0"; mkdir -p "$H0/bin" "$H0/env" "$H0/catalog/gates.d" "$H0/guardrails" "$T/fakebin"
: > "$H0/env/global.env"
cat > "$H0/bin/jobs-client.sh" <<'SH'
#!/bin/bash
# fake jobs client: rows in $GPF/rows.jsonl, 2 rows a page, the worker's order
# (updated_at DESC, key DESC) and its before + before_key cursor.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
echo "$*" >> "$GPF/calls"
touch "$GPF/rows.jsonl"
case "$1" in
  ledger-put)
    [ -e "$GPF/put.fail" ] && exit 1
    echo "put $2 $3 $4" >> "$GPF/order"
    n=$(grep -c '^ledger-put' "$GPF/calls")
    jq -c --arg k "$2" --arg v "$3" 'select((.kind == $k and .key == $v) | not)' "$GPF/rows.jsonl" > "$GPF/rows.new"
    jq -nc --arg k "$2" --arg v "$3" --arg s "$4" --arg d "${5:-}" --arg t "$(printf '2026-12-28T00:00:%02dZ' "$n")" \
      '{kind:$k,key:$v,status:$s,job_id:null,actor:"box-fixture",detail:$d,created_at:$t,updated_at:$t}' >> "$GPF/rows.new"
    mv "$GPF/rows.new" "$GPF/rows.jsonl" ;;
  ledger-page)
    echo page >> "$GPF/pages"; p=$(grep -c . "$GPF/pages")
    [ -e "$GPF/page.fail" ] && exit 1
    [ -e "$GPF/page2.fail" ] && [ "$p" = 2 ] && exit 1
    [ -e "$GPF/page2.junk" ] && [ "$p" = 2 ] && { echo '<html>502</html>'; exit 0; }
    [ -e "$GPF/page2.shape" ] && [ "$p" = 2 ] && { echo '{"error":"overloaded"}'; exit 0; }
    b="${4:-}"; bk="${5:-}"; [ -e "$GPF/page.stuck" ] && b=""
    jq -sc --arg k "$2" --arg b "$b" --arg bk "$bk" '
      [.[] | select(.kind == $k)] | sort_by([.updated_at, .key]) | reverse
      | map(select($b == "" or .updated_at < $b or (.updated_at == $b and .key < $bk)))
      | {ledgers: .[0:2], as_of: "2026-12-28T00:01:00Z"}' "$GPF/rows.jsonl" ;;
  *) echo "fake jobs client: unknown verb $1" >&2; exit 99 ;;
esac
SH
cat > "$H0/bin/alert-line.sh" <<'SH'
#!/bin/bash
echo "alert $*" >> "$GPF/order"
SH
printf '#!/bin/bash\necho "curl $*" >> "$GPF/net"\nexit 7\n' > "$T/fakebin/curl"
chmod +x "$H0/bin/jobs-client.sh" "$H0/bin/alert-line.sh" "$T/fakebin/curl"
CL=$(cd "$DIR" && scratch_install_closure bin/gate-prove.sh "$H0" 2>&1) || bad "setup: closure of bin/gate-prove.sh: $CL"
CL=$(cd "$DIR" && scratch_install_closure bin/lib/gate-after.sh "$H0" 2>&1) || bad "setup: closure of bin/lib/gate-after.sh: $CL"
cp -R "$DIR/guardrails/lib" "$DIR/guardrails/$GATE" "$H0/guardrails/"
cp "$DIR/catalog/gates.d/guardrails.json" "$H0/catalog/gates.d/" 2>/dev/null

# mk <case> — a fresh harness, ledger dir and temp dir.
mk() { mkdir -p "$T/$1/f" "$T/$1/tmp"; chmod 711 "$T/$1" "$T/$1/tmp"; cp -Rp "$H0" "$T/$1/h"; }
# gp <case> [args] — one run of the real prover. Sets RC and OUT.
# NOROOT=1 (default): no live harness is near, so the examples run as the caller.
gp() {
  local d="$T/$1" root="$T/no-such-root"; shift
  [ -n "${BESIDE_LIVE:-}" ] && root="$d"
  OUT=$(env HARNESS="$d/h" GPF="$d/f" TMPDIR="$d/tmp" PATH="${XPATH:+$XPATH:}$T/fakebin:$PATH" \
    HARNESS_ROOT_OVERRIDE="$root" PR_LABELS="skip-guardrail:$GATE" bash "$d/h/bin/gate-prove.sh" "$@" 2>"$d/err"); RC=$?
}
order()  { cat "$T/$1/f/order" 2>/dev/null; }
alerts() { order "$1" | grep -c '^alert ' || :; }
# left <case> — what a run left of its own scratch dirs.
left()   { find "$T/$1/tmp" -maxdepth 1 -name 'gate-prove.*'; }
row()    { jq -r --arg k "$2" "select(.key == \$k) | $3" "$T/$1/f/rows.jsonl" 2>/dev/null; }
has()    { grep -qF -- "$1" <<<"$OUT" && ok || bad "$2: no [$1] in: $OUT $(cat "${3:-/dev/null}")"; }
# stub <case> <good-rc> <bad-rc> [expect] — the registry holds one gate, `stub`,
# whose check exits with the number in its example file.
stub() {
  local h="$T/$1/h"; mkdir -p "$h/guardrails/stub"
  echo 'exit "$(cat "$1")"' > "$h/guardrails/stub/check.sh"
  echo "$2" > "$h/guardrails/stub/good"; echo "$3" > "$h/guardrails/stub/bad"
  jq -n --argjson e "${4:-1}" '[{id:"stub",source:"guardrails",class:"quality",mode:"enforce",
    good:"guardrails/stub/good",bad:"guardrails/stub/bad",expect_bad_rc:$e}]' > "$h/catalog/gates.d/guardrails.json"
}

# ── R1, R2: the registry ────────────────────────────────────────────────────
# reg <root> <fn> [args] — a registry function over <root>/catalog/gates.d.
reg() { local r="$1"; shift; ( set -u; GR_ROOT="$r"; . "$DIR/bin/lib/gate-registry.sh" && "$@" ) 2>"$T/reg.err"; }
O=$(reg "$DIR" gr_rows); is "R1 rc" 0 $?
is "R1 the shipped row" \
  "guardrails security enforce guardrails/$GATE/fixtures/clean.sql guardrails/$GATE/fixtures/violation.sql 1 bash guardrails/$GATE/check.sh {example}" \
  "$(jq -r --arg i "$GATE" 'select(.id == $i) | "\(.source) \(.class) \(.mode) \(.good) \(.bad) \(.expect_bad_rc) \(.cmd)"' <<<"$O")"
is "R1 one JSON object per line" "$(grep -c . <<<"$O")" "$(grep -c '^{.*}$' <<<"$O")"
is "R1 gr_mode" enforce "$(reg "$DIR" gr_mode "$GATE")"
reg "$DIR" gr_mode no-such-gate >/dev/null; is "R1 gr_mode of an unknown id" 1 $?

R="$T/reg"; mkdir -p "$R/catalog/gates.d" "$R/x"; : > "$R/x/good"; : > "$R/x/bad"
V='{"id":"ok-1","source":"guardrails","class":"money","mode":"watch","watch_since":"2026-12-01","enforce_reason":"r","good":"x/good","bad":"x/bad"}'
printf '[%s]' "$V" > "$R/catalog/gates.d/a.json"
is "R2 the valid row alone" ok-1 "$(reg "$R" gr_rows | jq -r .id)"
is "R2 gr_mode watch" watch "$(reg "$R" gr_mode ok-1)"
echo '[]' > "$R/catalog/gates.d/b.json"
is "R2 an empty array is a valid file" ok-1 "$(reg "$R" gr_rows | jq -r .id)"
# inv <label> <file text> — the file beside the valid one: rc 2, no stdout, a reason.
inv() {
  local o rc
  printf '%s' "$2" > "$R/catalog/gates.d/b.json"
  o=$(reg "$R" gr_rows); rc=$?
  [ "$rc" = 2 ] && [ -z "$o" ] && [ -s "$T/reg.err" ] && ok || bad "R2 $1: rc $rc stdout [$o] stderr [$(cat "$T/reg.err")]"
}
# edit <jq filter> — the valid row, renamed, with one change, as a file.
edit() { jq -c "[.id = \"b-1\" | $1]" <<<"$V"; }
is "R2 control: the edited row with no change is valid" "ok-1 b-1" \
  "$(edit . > "$R/catalog/gates.d/b.json"; reg "$R" gr_rows | jq -r .id | paste -sd' ' -)"
inv "not JSON" '[{'
inv "an empty file" ''
inv "an object" "$V"
inv "two documents" '[] []'
inv "a row that is not an object" '["x"]'
inv "an unknown field" "$(edit '.extra = 1')"
inv "a missing field" "$(edit 'del(.class)')"
inv "a bad id" "$(edit '.id = "B 1"')"
inv "an id with a last newline" "$(edit '.id = "b-1\n"')"
inv "a bad source" "$(edit '.source = "ci"')"
inv "a bad class" "$(edit '.class = "other"')"
inv "a bad mode" "$(edit '.mode = "off"')"
inv "a duplicate id" "[$V]"
inv "watch with no date" "$(edit 'del(.watch_since)')"
inv "watch with a day that does not exist" "$(edit '.watch_since = "2026-02-31"')"
inv "watch_since with enforce" "$(edit '.mode = "enforce"')"
inv "expect_bad_rc 0" "$(edit '.expect_bad_rc = 0')"
inv "expect_bad_rc 124" "$(edit '.expect_bad_rc = 124')"
inv "expect_bad_rc 1.5" "$(edit '.expect_bad_rc = 1.5')"
inv "expect_bad_rc text" "$(edit '.expect_bad_rc = "1"')"
inv "an absolute path" "$(edit '.good = "/etc/passwd"')"
inv "a path with .." "$(edit '.bad = "x/../x/bad"')"
inv "a path with a space" "$(edit '.bad = "x/b ad"')"
inv "a path that does not exist" "$(edit '.bad = "x/none"')"
inv "a cmd with no {example}" "$(edit '.cmd = "bash x.sh"')"
inv "source checks with no cmd" "$(edit '.source = "checks"')"
edit '.source = "rules-pack"' > "$R/catalog/gates.d/b.json"
is "R2 rules-pack needs no cmd" "ok-1 b-1" "$(reg "$R" gr_rows | jq -r .id | paste -sd' ' -)"
O=$(reg "$T/x-none" gr_rows); is "R2 no registry file" "2 " "$? $O"
O=$( ( unset HARNESS H GR_ROOT; . "$DIR/bin/lib/gate-registry.sh"; gr_rows ) 2>/dev/null ); is "R2 no root" "2 " "$? $O"

# ── L1, L2: the ledger wrapper ──────────────────────────────────────────────
# gl <case> <fn> [args] — a ledger function against the case's fake client.
gl() { local d="$T/$1"; shift; ( set -u; export GPF="$d/f" HARNESS="$d/h"; . "$DIR/bin/lib/gate-ledger.sh" && "$@" ) 2>/dev/null; }
# seed5 <case> — 5 rows; b and c share a second across the edge of page 1.
seed5() {
  local x
  mk "$1"
  for x in a:05 c:04 b:04 d:02 e:01; do
    jq -nc --arg k "${x%%:*}" --arg t "2026-12-28T00:00:${x#*:}Z" '{kind:"gate_proof",key:$k,status:"proven",detail:"{}",updated_at:$t}'
  done > "$T/$1/f/rows.jsonl"
}
seed5 l1; O=$(gl l1 gl_rows gate_proof); is "L1 rc" 0 $?
is "L1 all 5 rows" "a c b d e" "$(jq -r .key <<<"$O" | paste -sd' ' -)"
is "L1 the fields" "proven {} 2026-12-28T00:00:05Z" "$(jq -r 'select(.key == "a") | "\(.status) \(.detail) \(.updated_at)"' <<<"$O")"
O=$(gl l1 gl_rows no_such_kind); is "L1 an empty kind is rc 0 with no row" "0 " "$? $O"
mk l1b; gl l1b gl_put gate_proof g proven '{"x":1}'; is "L1 gl_put rc" 0 $?
is "L1 gl_put stores the detail" '{"x":1}' "$(row l1b g .detail)"
: > "$T/l1b/f/put.fail"; gl l1b gl_put gate_proof g proven '{}'; is "L1 gl_put failed" 1 $?
for m in page.fail page2.fail page2.junk page2.shape page.stuck; do
  seed5 "l2-$m"; : > "$T/l2-$m/f/$m"
  O=$(gl "l2-$m" gl_rows gate_proof); is "L2 $m" "2 " "$? $O"
done
O=$( ( unset HARNESS; . "$DIR/bin/lib/gate-ledger.sh"; gl_rows gate_proof ) 2>/dev/null ); is "L2 no root" "2 " "$? $O"

# ── P1: the real check and its real fixtures ────────────────────────────────
mk p1; gp p1; is "P1 rc" 0 "$RC"
has "gate-prove $GATE proven good_rc=0 bad_rc=1" "P1 the log line" "$T/p1/err"
has "previous=none row=stored alert=none" "P1 the end of the log line"
is "P1 the log file holds the line" "$OUT" "$(cat "$T/p1/h/logs/gate-prove.log" 2>/dev/null)"
is "P1 the stored row" "proven 0 1 false number" \
  "$(row p1 "$GATE" '(.detail | fromjson) as $d | "\(.status) \($d.good_rc) \($d.bad_rc) \($d.alert_open) \($d.secs | type)"')"
is "P1 alerts" 0 "$(alerts p1)"
is "P1 the scratch dir is gone" "" "$(left p1)"

# ── P2, P3: a blind gate, a second night, the repair ────────────────────────
mk p2; CHK="$T/p2/h/guardrails/$GATE/check.sh"; cp -p "$CHK" "$T/p2/real.sh"; echo 'exit 0' > "$CHK"
gp p2; is "P2 rc" 1 "$RC"
is "P2 the stored row" "not-proven 0 0 true" \
  "$(row p2 "$GATE" '(.detail | fromjson) as $d | "\(.status) \($d.good_rc) \($d.bad_rc) \($d.alert_open)"')"
is "P2 one alert" 1 "$(alerts p2)"
is "P2 the write comes before the alert" "put gate_proof $GATE not-proven" "$(order p2 | head -n 1)"
A1=$(order p2 | sed -n 2p)
[[ $A1 == "alert --severity warn --id gate-proof-$GATE "* ]] && ok || bad "P2 the alert arguments: $A1"
gp p2; is "P3 the second night: same id, 2 alerts" "2 1" \
  "$(alerts p2) $(order p2 | grep '^alert' | awk '{print $2, $3, $4, $5}' | sort -u | grep -c .)"
has "previous=not-proven row=stored alert=warn" "P3 the second night"
cp -p "$T/p2/real.sh" "$CHK"; gp p2; is "P3 repaired rc" 0 "$RC"
is "P3 repaired: write, then resolved with the same id" "put gate_proof $GATE proven|alert --severity resolved --id gate-proof-$GATE" \
  "$(order p2 | tail -n 2 | awk '{print $1, $2, $3, $4 ($5 == "" ? "" : " " $5)}' | paste -sd'|' - | sed 's/ $//')"
gp p2; is "P3 a further night: no new alert" 3 "$(alerts p2)"

# ── P3b: the open alert survives a could-not-run night ──────────────────────
mk p3b; stub p3b 0 0; gp p3b
stub p3b 0 127; gp p3b; is "P3b could-not-run keeps alert_open" "could-not-run true" "$(row p3b stub '"\(.status) \(.detail | fromjson | .alert_open)"')"
is "P3b could-not-run sends nothing" 1 "$(alerts p3b)"
stub p3b 0 1; gp p3b; has "previous=could-not-run row=stored alert=resolved" "P3b the repair resolves"
is "P3b the repair clears alert_open" false "$(row p3b stub '.detail | fromjson | .alert_open')"
stub p3b 0 127; gp p3b; stub p3b 0 1; gp p3b; has "previous=could-not-run row=stored alert=none" "P3b no open alert, no resolved"
# a lost detail on a could-not-run row: the alert may be open, so it is resolved
sed -i 's/"status":"proven"/"status":"could-not-run"/; s/"detail":"[^}]*}"/"detail":null/' "$T/p3b/f/rows.jsonl"
gp p3b; has "previous=could-not-run row=stored alert=resolved" "P3b an unreadable detail"
for v in "0 1 proven" "0 127 could-not-run"; do
  read -r g b w <<<"$v"
  mk "p3u-$w"; stub "p3u-$w" "$g" "$b"; : > "$T/p3u-$w/f/page.fail"; gp "p3u-$w"
  has "stub $w good_rc=$g bad_rc=$b" "P3b unreadable previous row"; has "previous=unknown row=not-stored alert=none" "P3b unreadable previous row, $w"
  is "P3b unreadable previous row, $w: nothing written, exit 1" "1 " "$RC $(order "p3u-$w")"
done
mk p3n; stub p3n 0 0; : > "$T/p3n/f/page.fail"; gp p3n
has "previous=unknown row=stored alert=warn" "P3b a blind gate with an unreadable previous row still warns"

# ── P4: could not run ───────────────────────────────────────────────────────
mk p4; stub p4 0 1; rm "$T/p4/h/guardrails/stub/check.sh"; gp p4
has "stub could-not-run good_rc=127 bad_rc=127" "P4 a missing check"
is "P4 rc, lines, alerts" "1 1 0" "$RC $(grep -c . <<<"$OUT") $(alerts p4)"
is "P4 the row" could-not-run "$(row p4 stub .status)"
mk p4r; stub p4r 0 1; F="$T/p4r/h/catalog/gates.d/guardrails.json"
jq '.[0].source = "rules-pack"' "$F" > "$F.new" && mv "$F.new" "$F"; gp p4r
has "stub could-not-run good_rc=127 bad_rc=127" "P4 the rules-pack placeholder"; is "P4 rules-pack alerts" 0 "$(alerts p4r)"
# an example outside the copied tree is not a check that passed
mk p4x; stub p4x 0 1; mkdir -p "$T/p4x/h/elsewhere"; echo 0 > "$T/p4x/h/elsewhere/bad"
F="$T/p4x/h/catalog/gates.d/guardrails.json"; jq '.[0].bad = "elsewhere/bad" | .[0].cmd = "exit 0; {example}"' "$F" > "$F.new" && mv "$F.new" "$F"
gp p4x; has "stub could-not-run good_rc=0 bad_rc=-" "P4 an example that is not in the copy"; is "P4 not-in-copy alerts" 0 "$(alerts p4x)"
mk p4s; stub p4s 0 1; echo 'tail -f /dev/null' > "$T/p4s/h/guardrails/stub/check.sh"
HARNESS_SGP_ROWS="suite_stall_s=2 suite_stall_cpu_s=0" gp p4s
has "stub could-not-run good_rc=124 bad_rc=124" "P4 a check that hangs is stopped"; is "P4 stall alerts" 0 "$(alerts p4s)"

# ── P4b: the row is not stored ──────────────────────────────────────────────
mk p4b; stub p4b 0 0; : > "$T/p4b/f/put.fail"; gp p4b
has "stub not-proven good_rc=0 bad_rc=0" "P4b"; has "row=not-stored alert=none" "P4b"
is "P4b rc and alerts" "1 0" "$RC $(alerts p4b)"
mk p4c; stub p4c 0 0; rm "$T/p4c/h/bin/alert-line.sh"; gp p4c; has "row=stored alert=warn-not-sent" "P4b no alert-line.sh"

# ── P5: the decision table ──────────────────────────────────────────────────
N=0
while read -r g b e w; do
  N=$((N+1)); mk "p5-$N"; stub "p5-$N" "$g" "$b" "$e"; gp "p5-$N"
  is "P5 good=$g bad=$b expect=$e" "$w" "$(row "p5-$N" stub .status)"
  is "P5 good=$g bad=$b expect=$e: alerts" "$([ "$w" = not-proven ] && echo 1 || echo 0)" "$(alerts "p5-$N")"
done <<'TBL'
0 1 1 proven
0 3 3 proven
0 0 1 not-proven
1 1 1 not-proven
1 0 1 not-proven
3 3 3 not-proven
0 2 1 could-not-run
0 1 3 could-not-run
124 1 1 could-not-run
125 0 1 could-not-run
127 127 1 could-not-run
0 137 1 could-not-run
1 127 1 could-not-run
TBL
is "P5 rows run" 13 "$N"

# ── P6: the cron render ─────────────────────────────────────────────────────
L='23 4 * * * /root/harness/bin/hub-lease.sh check && /root/harness/bin/gate-prove.sh >/dev/null 2>&1'
wait "$P6PID"; is "P6 every box renders" 0 $?
is "P6 the hub crontab has the line once" 1 "$(grep -cxF -- "$L" "$T/cron/hub")"
for b in "$T"/cron/*; do
  [ "${b##*/}" = hub ] && continue
  if [ -s "$b" ] && ! grep -q 'gate-prove' "$b"; then ok; else bad "P6 box ${b##*/} is empty or has the lane"; fi
done

# ── P7: no model call, no total time limit ──────────────────────────────────
for f in bin/gate-prove.sh bin/lib/gate-registry.sh bin/lib/gate-ledger.sh bin/lib/gate-prove.d/rules-pack.sh \
         bin/lib/gate-after.sh bin/lib/gate-after.d/10-proof.sh bin/lib/gate-after.d/20-stops.sh; do
  [ -s "$DIR/$f" ] || { bad "P7 $f is missing"; continue; }
  C=$(grep -v '^[[:space:]]*#' "$DIR/$f")
  grep -qE 'agent-call|(^|[^a-z_])g?timeout ' <<<"$C" && bad "P7 $f" || ok
done

# ── P8: the hooks ───────────────────────────────────────────────────────────
# ga <case> <phase> [phase..] — ga_fire in a `set -u` shell; prints red|cnr.
ga() {
  local d="$T/$1"; shift; mkdir -p "$d/build"
  env HARNESS="$d/h" BUILD="$d/build" PROJECT=cromford KEY=BH-1 bash -c '
    set -uo pipefail; STAMP() { echo TS; }
    _PPG_RED="red-a"; _PPG_CNR="cnr-a"
    . "$HARNESS/bin/lib/gate-after.sh" || exit 9
    for p in "$@"; do ga_fire "$p" || echo "rc $?"; done
    printf "%s|%s\n" "$_PPG_RED" "$_PPG_CNR"' _ "$@" 2>"$d/err"
}
mk g1; is "P8 the placeholders change nothing" "red-a|cnr-a" "$(ga g1 run done)"
is "P8 the placeholders log nothing" "" "$(cat "$T/g1/build/pipeline.log" 2>/dev/null)"
for f in 10-proof:ga_proof 20-stops:ga_stops; do
  is "P8 ${f%%:*}.sh defines ${f#*:}" function "$( . "$DIR/bin/lib/gate-after.d/${f%%:*}.sh" 2>/dev/null; type -t "${f#*:}")"
done
mk g2; HD="$T/g2/h/bin/lib/gate-after.d"
echo 'ga_add() { _PPG_CNR="$_PPG_CNR, $1-add"; echo noise; }' > "$HD/30-add.sh"
echo 'ga_exit() { _PPG_CNR="$_PPG_CNR, exit"; exit 3; }' > "$HD/40-exit.sh"
echo 'ga_quit() { _PPG_CNR="$_PPG_CNR, quit"; exit 0; }' > "$HD/45-quit.sh"
echo 'ga_unset() { echo "$no_such_name_fixture"; }' > "$HD/50-unset.sh"
echo 'ga_red() { _PPG_RED=""; }' > "$HD/60-red.sh"
echo 'ga_wipe() { _PPG_CNR=""; }' > "$HD/70-wipe.sh"
echo ': no function' > "$HD/80-nofn.sh"
echo 'ga_two() { _PPG_CNR="$_PPG_CNR, two"; }' > "$HD/90-two.sh"
is "P8 phase done takes what a good hook appends, and nothing else" "red-a|cnr-a, done-add, two" "$(ga g2 done)"
PL=$(cat "$T/g2/build/pipeline.log")
is "P8 one line for each failed hook" "exit quit unset wipe nofn" \
  "$(sed -n 's/^TS \[cromford\/BH-1\] GATE-AFTER done hook \([a-z]*\) .*/\1/p' <<<"$PL" | paste -sd' ' -)"
is "P8 no other line" 5 "$(grep -c . <<<"$PL")"
is "P8 phase run takes nothing" "red-a|cnr-a" "$(ga g2 run)"
mk g3; rm -r "$T/g3/h/bin/lib/gate-after.d"
is "P8 a missing dir changes nothing" "red-a|cnr-a" "$(ga g3 done)"
is "P8 a missing dir logs one line" 1 "$(grep -c 'GATE-AFTER done' "$T/g3/build/pipeline.log")"

# The real span: red, one fix round, green. The hook writes into pipeline.log,
# so the order of the calls and of the gate's own log line is in one file.
awk '/^# >>> prepush gate/{f=1} f{print} /^# <<< prepush gate/{exit}' "$DIR/bin/lib/rb/pr.sh" > "$T/span.sh"
[ -s "$T/span.sh" ] && ok || bad "P8 no prepush gate span in bin/lib/rb/pr.sh"
mk g4; mkdir -p "$T/g4/co/bin" "$T/g4/build"
echo 'ga_rec() { echo "HOOK $1 $(cut -f2 "$_PPG/summary.tsv")" >> "$BUILD/pipeline.log"; _PPG_CNR="${_PPG_CNR-}rec"; }' > "$T/g4/h/bin/lib/gate-after.d/30-rec.sh"
cat > "$T/g4/co/bin/prepush-gate.sh" <<'SH'
#!/bin/bash
while [ $# -gt 0 ]; do [ "$1" = --out ] && O=$2; shift; done
mkdir -p "$O"
if [ -e "$BUILD/fixed" ]; then printf 'rules-pack\tgreen\t0\t3\t-\n'; else printf 'rules-pack\tred\t1\t3\tgrep-q\n'; fi > "$O/summary.tsv"
SH
chmod +x "$T/g4/co/bin/prepush-gate.sh"
# span <harness root or ''> — runs the span; the fix call makes the gate green.
span() {
  ( cd "$T/g4/co" && env -u HARNESS ${1:+HARNESS="$1"} BUILD="$T/g4/build" PROJECT=cromford KEY=BH-1 BASE=origin/main BRANCH=b bash -c '
      set -uo pipefail
      STAMP() { echo TS; }; RESULT() { :; }; escalate_block() { :; }
      CC() { : > "$BUILD/fixed"; }; PREPR_SECTION=""
      . "$0"; echo PUSH_REACHED' "$T/span.sh" 2>&1 )
}
O=$(span "$T/g4/h"); grep -q PUSH_REACHED <<<"$O" && ok || bad "P8 the span did not reach the push: $O"
is "P8 the span: run once per gate run, then done, then the log line with the appended word" \
  "HOOK run red|HOOK run green|HOOK done green|red=[] could-not-run=[rec]" \
  "$(sed -n 's/^\(HOOK .*\)/\1/p; s/.*PREPUSH-GATE \(red=\[.*\)/\1/p' "$T/g4/build/pipeline.log" | paste -sd'|' -)"
rm -f "$T/g4/build/pipeline.log" "$T/g4/build/fixed" "$T/g4/h/bin/lib/gate-after.sh"
O=$(span "$T/g4/h"); grep -q PUSH_REACHED <<<"$O" && ! grep -q 'HOOK\|GATE-AFTER' "$T/g4/build/pipeline.log" && ok || bad "P8 the span with no lib: $O"
rm -f "$T/g4/build/fixed"; O=$(span ''); grep -q PUSH_REACHED <<<"$O" && ! grep -q 'ga_fire\|unbound' <<<"$O" && ok || bad "P8 the span with no HARNESS: $O"

# ── P9: the arguments, the switch, the lock ─────────────────────────────────
mk p9; gp p9 --dry-run --only "$GATE"; is "P9 --dry-run rc" 0 "$RC"
has "proven good_rc=0 bad_rc=1" "P9 --dry-run"; has "previous=not-read row=dry-run alert=none" "P9 --dry-run"
is "P9 --dry-run: no jobs call, no alert, no network" "" "$(cat "$T/p9/f/calls" "$T/p9/f/order" "$T/p9/f/net" 2>/dev/null)"
gp p9 --only no-such-gate; is "P9 --only with an unknown id" "2 " "$RC $OUT"
gp p9 --bogus; is "P9 an unknown argument" "2 " "$RC $OUT"
gp p9 --only; is "P9 --only with no id" "2 " "$RC $OUT"
echo '[]' > "$T/p9/h/catalog/gates.d/guardrails.json"; gp p9; is "P9 no gate at all is not a pass" "2 " "$RC $OUT"
echo '{' > "$T/p9/h/catalog/gates.d/guardrails.json"; gp p9; is "P9 an invalid registry" "2 " "$RC $OUT"
grep -q 'guardrails.json' "$T/p9/h/logs/gate-prove.log" && ok || bad "P9 the reason is in the log"
is "P9 nothing written on a usage or registry error" "" "$(order p9)"
mk p9f; mkdir -p "$T/p9f/h/flags"; : > "$T/p9f/h/flags/lane-off-gate-prove"
echo 'touch "$GPF/ran"' > "$T/p9f/h/guardrails/$GATE/check.sh"; gp p9f
is "P9 the off flag: exit 0, no run, no write" "0  " "$RC $OUT $(order p9f)"
mk p9l; mkdir -p "$T/p9l/h/locks" "$T/p9l/h/logs"
exec 8>"$T/p9l/h/locks/gate-prove.lock"; flock -n 8; gp p9l; exec 8>&-
is "P9 a held lock: exit 0, one line, no write" "0 1 " "$RC $(grep -c 'holds the lock' "$T/p9l/h/logs/gate-prove.log") $(order p9l)"
# a process that an example leaves behind does not hold the lock. The example
# runs under env -i, so the stub holds the path of wf-hold, not $WF_HOLD.
mk p9b; stub p9b 0 1; echo "'$WF_HOLD' 20 >/dev/null 2>&1 & exit \"\$(cat \"\$1\")\"" > "$T/p9b/h/guardrails/stub/check.sh"
gp p9b; gp p9b; has "stub proven" "P9 the lock is free after the run"
mk p9t; chmod 755 "$T/p9t"; rmdir "$T/p9t/tmp"; stub p9t 0 1; gp p9t
has "stub could-not-run good_rc=- bad_rc=-" "P9 no temp dir"; is "P9 no temp dir: alerts" 0 "$(alerts p9t)"

# ── P10: nobody beside a live harness ───────────────────────────────────────
mk p10; stub p10 0 1; mkdir -m 777 "$T/p10/seen"; chmod 777 "$T/p10/seen"
echo "id -u >> '$T/p10/seen/uid'; pwd >> '$T/p10/seen/pwd'; exit \"\$(cat \"\$1\")\"" > "$T/p10/h/guardrails/stub/check.sh"
mkdir -p "$T/noset"; printf '#!/bin/bash\nexit 1\n' > "$T/noset/setpriv"; chmod +x "$T/noset/setpriv"
if [ "$(id -u)" -eq 0 ]; then
  BESIDE_LIVE=1 gp p10; has "stub proven good_rc=0 bad_rc=1" "P10" "$T/p10/err"
  is "P10 both examples ran as nobody" "$(id -u nobody)" "$(sort -u "$T/p10/seen/uid")"
  [[ $(sort -u "$T/p10/seen/pwd") == "$T/p10/tmp/"* ]] && ok || bad "P10 the examples ran in the copy: $(cat "$T/p10/seen/pwd")"
  is "P10 the scratch dir is gone" "" "$(left p10)"
  rm "$T/p10/seen/uid"; BESIDE_LIVE=1 XPATH="$T/noset" gp p10
  has "stub could-not-run good_rc=- bad_rc=-" "P10 setpriv fails"
  [ ! -e "$T/p10/seen/uid" ] && ok || bad "P10 the examples ran as uid $(cat "$T/p10/seen/uid") with no setpriv"
else
  echo "SKIP: P10 the uid cases need root"
fi

echo "gate-prove.bh-11927: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
