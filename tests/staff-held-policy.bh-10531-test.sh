#!/bin/bash
# tests/staff-held-policy.bh-10531-test.sh — BH-10531 item 2 (BH-10555 T2): a
# HELD staff filing re-checks the policy before it files. bin/staff.sh is driven
# for real (the SHIPPED tick) in a scratch harness.
#
# A held filing is a `file a ticket` decision GitHub refused. Before this
# change a later tick filed it from the saved row with the saved mode, even
# when the soul's NEVER list or the roster level had changed since. Now the
# held loop runs, in this order:
#   1. contract_allows (BH-9187) FIRST: a contract stop keeps the file held,
#      with no digest line and no decide call.
#   2. a held row with no action: digest `refuse`, `finish ... digested`, the
#      held file removed.
#   3. no level or cap on the roster row, or a decide that fails: one log line,
#      the file stays held (HELD+1).
#   4. staff-core.mjs decide on the CURRENT level, cap and NEVER: refuse =
#      digest `refuse`, digested, held file removed; allow = file, mode auto;
#      ask = file, mode ask.
#
#   P1  NEVER now lists `file a ticket`: 0 GitHub calls, 1 digest
#       verdict=refuse, outcome digested, held file removed, 0 model calls
#   P2  the level is now automation (decide refuses): same as P1
#   P3  allowed (level autonomy): 1 POST, outcome filed, mode auto (the saved
#       mode was ask), held file removed
#   P4  ask (level augmentation): 1 POST, mode ask
#   P5  contract stop (level observe) with NEVER listing the action: held,
#       0 GitHub calls, 0 digest lines, the contract log line
#   P6  missing action: 0 GitHub calls, 1 digest verdict=refuse, digested,
#       held file removed
#   P7  unreadable policy (no autonomy on the roster row): held, 0 GitHub
#       calls, 0 digest lines, one `policy unreadable` log line, held=1
#   P8  decide fails (staff-core.mjs decide exits 2): held, 0 GitHub calls
#   P9  the staff model call reaches agent-call with AGENT_CALL_NO_TOOLS=1
#       (env dump of the stub agent-call, not a source grep)
#
# The worker, gh and the model are stubs in the STAFF_FIXTURE file (sourced by
# bin/staff.sh after its libs, sandbox only). curl and gh on PATH log and fail.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/staff-held-policy.bh-10531-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "staff-held-policy: jq is required"; exit 1; }
command -v node >/dev/null 2>&1 || { echo "staff-held-policy: node is required"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
lines() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }

# ═════ the scratch harness ════════════════════════════════════════════════════
H="$T/h"; FXT="$T/fx"
mkdir -p "$H/catalog/prompts" "$H/prompts" "$H/env" "$T/fakebin"
for s in bin/staff.sh bin/jobs-client.sh; do
  scratch_install_closure "$s" "$H" >/dev/null || bad "scratch_install_closure $s failed"
done
cp "$DIR/bin/staff-core.mjs" "$H/bin/"
cp -r "$DIR/agent-core" "$H/agent-core"
cp -r "$DIR/catalog/lanes.d" "$H/catalog/"
[ -d "$DIR/catalog/switches.d" ] && cp -r "$DIR/catalog/switches.d" "$H/catalog/"
cp "$DIR/catalog/prompts/staff-tick.md" "$H/catalog/prompts/" 2>/dev/null
mkdir -p "$H/prompts/staff"
SOUL_SRC="$DIR/prompts/staff/inspector-soul.md"
[ -r "$SOUL_SRC" ] || bad "missing $SOUL_SRC"
: > "$H/env/global.env"
# The stub model answers `file a ticket` for every item, and dumps the env
# flag the no-tools contract rides on (P9).
cat > "$H/bin/agent-call.sh" <<'SH'
#!/bin/bash
printf '%s|%s|NO_TOOLS=%s\n' "$1" "${STAFF_AGENT:-}" "${AGENT_CALL_NO_TOOLS:-unset}" >> "$FXT/ac.log"
pf="${6#@}"
printf '{"type":"result","subtype":"success","total_cost_usd":0.1}' > "$5.json"
sed -n '/^## Items$/,$p' "$pf" | sed 1d \
  | jq -c '{decisions: [.[] | {fingerprint, action: "file a ticket", title: "Fixture held title", body: "Seen at the fixture source."}]}' > "$5"
exit 0
SH
cat > "$H/bin/lane-alert.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$FXT/beats.log"
exit 0
SH
chmod +x "$H/bin/agent-call.sh" "$H/bin/lane-alert.sh"
for b in curl gh; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/net.log"\nexit 7\n' "$b" "$T" > "$T/fakebin/$b"
  chmod +x "$T/fakebin/$b"
done
mkdir -p "$H/bin/staff"
printf '#!/bin/bash\ncat "$FXT/items.jsonl" 2>/dev/null\n' > "$H/bin/staff/inspector-collect.sh"
chmod +x "$H/bin/staff/inspector-collect.sh"
# P8: staff-core.mjs with a decide that fails, the soul mode unchanged.
cp "$DIR/bin/staff-core.mjs" "$H/bin/staff-core-real.mjs"
cat > "$T/staff-core-nodecide.mjs" <<'JS'
if (process.argv[2] === 'decide') { process.stderr.write('fixture: decide is broken\n'); process.exit(2); }
await import('./staff-core-real.mjs');
JS

# The fixture. The roster row's autonomy and cap come from $FXT/autonomy and
# $FXT/cap (`none` = the key is absent). The level row is $FXT/level.
cat > "$T/fx.sh" <<'SH'
fx_fp() { printf '%s' "$1" | sha256sum | cut -c1-64; }
_jobs_req() {
  printf '%s %s\n' "$1" "$2" >> "$FXT/req.log"
  case "$1 $2" in
    "GET /api/staff/agent?name="*)
      jq -cn --arg n "${2#*name=}" --arg l "$(cat "$FXT/autonomy")" --arg c "$(cat "$FXT/cap")" '
        {agent: ({name: $n, role: "x", status: "active", soul: ("prompts/staff/" + $n + "-soul.md"), lanes: []}
          + (if $l == "none" then {} else {autonomy: $l} end) + (if $c == "none" then {} else {cap: $c} end))}'
      return 0 ;;
    "GET /api/settings/staff.inspector.level")
      [ -f "$FXT/level" ] || return 2
      jq -cn --arg v "$(cat "$FXT/level")" '{setting: {key: "staff.inspector.level", value: $v}}'; return 0 ;;
    "GET /api/settings/"*) return 2 ;;
  esac
  return 1
}
_jobs_req_file() {
  printf '%s %s\n' "$1" "$2" >> "$FXT/req.log"
  local id fp st
  case "$2" in
    /api/staff/findings/claim)
      id=$(jq -r .item.id "$3"); fp=$(fx_fp "$id"); mkdir -p "$FXT/claims"
      if [ -f "$FXT/claims/$fp" ]; then
        st=$(cat "$FXT/claims/$fp")
        printf '{"claimed":false,"error":"already_claimed","fingerprint":"%s","finding":{"id":1,"agent":"inspector","status":"%s"}}' "$fp" "$st"
        return 9
      fi
      echo claimed > "$FXT/claims/$fp"
      printf '{"claimed":true,"fingerprint":"%s","finding":{"id":1,"agent":"inspector","status":"claimed"}}' "$fp"; return 0 ;;
    /api/staff/findings/record)
      jq -r .outcome "$3" > "$FXT/claims/$(jq -r .fingerprint "$3")"
      printf '{"ok":true}'; return 0 ;;
    /api/staff/chat/take) printf '{"notes":[],"failed":[]}'; return 0 ;;
  esac
  return 1
}
flag_active() { [ -e "$HARNESS/flags/$1" ]; }
gh_rest() {
  local m=$1 p=$2; shift 2
  printf '%s %s\n' "$m" "$p" >> "$FXT/gh.log"
  staff_gh_route "$FXT/open-issues.json" https://github.com/example-org/cromford/issues/7 "$m" "$p" "$@" && return "$STAFF_GH_RC"
  GH_REST_STATUS=$(cat "$FXT/create.status" 2>/dev/null || echo 201)
  case "$GH_REST_STATUS" in 2*) ;; *) return 75 ;; esac
  printf '{"number":7,"html_url":"https://github.com/example-org/cromford/issues/7"}\n'
}
gh_rest_issue_list() { printf 'LIST %s %s %s\n' "$1" "$2" "${3:-}" >> "$FXT/gh.log"; GH_REST_STATUS=200; echo '[]'; }
lane_role_model() { printf 'stub-model\n'; }
SH
# TEST-CHANGE (BH-11450, same as the other staff suites): staff files through
# the filer seam (search/issues, the marker read, the POST, the read-back).
# tests/lib/staff-gh-search.bh-11450.sh answers the reads; the POST answer
# above and every assertion below are unchanged.
printf '. %q || return 1\n' "$DIR/tests/lib/staff-gh-search.bh-11450.sh" >> "$T/fx.sh"

item() { jq -cn --arg id "$1" '{item: {id: $id}, title: ("Fixture held finding " + $id),
  source: {kind: "fixture", url: ("https://example.com/fx/" + $id), labels: []}, observedAt: "2026-11-28T00:00:00Z"}'; }
fp() { printf '%s' "$1" | sha256sum | cut -c1-64; }
SD="$H/state/staff/inspector"
reset() {
  local d
  for d in "$H/state" "$H/logs" "$H/flags" "$H/locks" "$FXT" "$T/net.log"; do scratch_rm "$d" || exit 1; done
  mkdir -p "$FXT/claims" "$H/flags" "$H/logs" "$SD/acted"
  : > "$FXT/req.log"; : > "$FXT/gh.log"; : > "$FXT/beats.log"; : > "$FXT/ac.log"
  echo augmentation > "$FXT/autonomy"; echo autonomy > "$FXT/cap"
  cp "$SOUL_SRC" "$H/prompts/staff/inspector-soul.md"
  cp "$DIR/bin/staff-core.mjs" "$H/bin/staff-core.mjs"
}
tick() {
  env HARNESS="$H" FXT="$FXT" STAFF_FIXTURE="$T/fx.sh" HARNESS_TEST_SANDBOX=1 \
    LANE_GATE_DISABLE=1 STAFF_TIMED=1 JOBS_URL= PATH="$T/fakebin:$PATH" \
    bash "$H/bin/staff.sh" tick inspector >"$T/tick.txt" 2>&1
}
posts() { grep -c '^POST repos/' "$FXT/gh.log"; }
ghcalls() { lines "$FXT/gh.log"; }
digests() { local n; n=$(grep -c "verdict=$1 " "$H/logs/staff-digest.log" 2>/dev/null); echo "${n:-0}"; }
acted() { jq -r "$2" "$SD/acted/$(fp "$1").json" 2>/dev/null; }
held_f() { printf '%s/held/%s.json' "$SD" "$(fp "$1")"; }
# never_files: the soul's NEVER list now names the action the held row carries.
never_files() { sed -i 's/^NEVER:$/NEVER:\n- file a ticket/' "$H/prompts/staff/inspector-soul.md"; }

# hold <id>: a tick at level file whose GitHub create answers 502 leaves a held
# file with the saved mode `ask` (level augmentation). Then the logs are reset
# so the next tick is measured alone.
hold() {
  reset; echo file > "$FXT/level"; item "$1" > "$FXT/items.jsonl"
  echo 502 > "$FXT/create.status"
  tick
  if [ -s "$(held_f "$1")" ]; then ok; else bad "setup $1: the refused filing was not held ($(tail -3 "$H/logs/staff.log" 2>/dev/null))"; fi
  eq "setup $1 saved mode" "$(jq -r .mode "$(held_f "$1")" 2>/dev/null)" ask
  rm -f "$FXT/create.status"; : > "$FXT/gh.log"; : > "$FXT/ac.log"; : > "$H/logs/staff-digest.log"; : > "$H/logs/staff.log"
}
# gone_digested <tag> <id>: refused on the re-check.
gone_digested() {
  eq "$1 GitHub calls" "$(ghcalls)" 0
  eq "$1 model calls" "$(lines "$FXT/ac.log")" 0
  eq "$1 digest verdict=refuse" "$(digests refuse)" 1
  eq "$1 digest lines" "$(lines "$H/logs/staff-digest.log")" 1
  eq "$1 outcome" "$(acted "$2" .outcome)" digested
  [ -e "$(held_f "$2")" ] && bad "$1: the held file is still there" || ok
}
# stays_held <tag> <id> <log text>
stays_held() {
  eq "$1 GitHub calls" "$(ghcalls)" 0
  eq "$1 model calls" "$(lines "$FXT/ac.log")" 0
  eq "$1 digest lines" "$(lines "$H/logs/staff-digest.log")" 0
  [ -s "$(held_f "$2")" ] && ok || bad "$1: the held file is gone"
  [ -e "$SD/acted/$(fp "$2").json" ] && bad "$1: an acted file was written" || ok
  grep -qF "$3" "$H/logs/staff.log" && ok || bad "$1: no '$3' in the log: $(tail -3 "$H/logs/staff.log")"
  grep -q 'held=1 ' "$H/logs/staff.log" && ok || bad "$1: the summary does not count the held filing"
}

# ═════ P1: NEVER now lists the action ═════════════════════════════════════════
hold p1; never_files; tick
gone_digested P1 p1
grep -q 'verdict=refuse action="file a ticket"' "$H/logs/staff-digest.log" && ok \
  || bad "P1: the digest line does not name the action: $(cat "$H/logs/staff-digest.log")"

# ═════ P2: the level is now automation (decide refuses) ═══════════════════════
hold p2; echo automation > "$FXT/autonomy"; tick
gone_digested P2 p2

# ═════ P3: allow files, mode auto ═════════════════════════════════════════════
hold p3; echo autonomy > "$FXT/autonomy"; tick
eq "P3 GitHub POSTs" "$(posts)" 1
eq "P3 model calls" "$(lines "$FXT/ac.log")" 0
eq "P3 outcome" "$(acted p3 .outcome)" filed
eq "P3 mode" "$(acted p3 .mode)" auto
[ -e "$(held_f p3)" ] && bad "P3: the held file is still there after the filing" || ok

# ═════ P4: ask files, mode ask ════════════════════════════════════════════════
hold p4; tick
eq "P4 GitHub POSTs" "$(posts)" 1
eq "P4 outcome" "$(acted p4 .outcome)" filed
eq "P4 mode" "$(acted p4 .mode)" ask

# ═════ P5: the contract stop comes FIRST ══════════════════════════════════════
# NEVER lists the action too: a decide before the contract would digest it.
hold p5; echo observe > "$FXT/level"; never_files; tick
stays_held P5 p5 "held filing $(fp p5 | cut -c1-12) waits: contract level"

# ═════ P6: a held row with no action ══════════════════════════════════════════
hold p6
jq -c 'del(.row.action)' "$(held_f p6)" > "$T/p6.json" && mv "$T/p6.json" "$(held_f p6)"
tick
gone_digested P6 p6

# ═════ P7: the roster row has no level: the policy is unreadable ══════════════
hold p7; echo none > "$FXT/autonomy"; tick
stays_held P7 p7 "held filing $(fp p7 | cut -c1-12) waits: policy unreadable"
eq "P7 unreadable lines" "$(grep -c 'policy unreadable' "$H/logs/staff.log")" 1

# ═════ P8: decide fails ═══════════════════════════════════════════════════════
hold p8; cp "$T/staff-core-nodecide.mjs" "$H/bin/staff-core.mjs"; tick
stays_held P8 p8 "held filing $(fp p8 | cut -c1-12) waits: policy unreadable"

# ═════ P9: the model call is a no-tools call ══════════════════════════════════
reset; echo file > "$FXT/level"; item p9 > "$FXT/items.jsonl"; tick
eq "P9 model calls" "$(lines "$FXT/ac.log")" 1
eq "P9 agent-call env" "$(cut -d'|' -f3 "$FXT/ac.log")" "NO_TOOLS=1"

[ -s "$T/net.log" ] && bad "a stub reached curl or gh: $(cat "$T/net.log")"
echo "staff-held-policy.bh-10531: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
