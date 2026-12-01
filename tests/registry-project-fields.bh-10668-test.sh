#!/bin/bash
# tests/registry-project-fields.bh-10668-test.sh — BH-10668 (slice C0): the
# seven per-project registry fields (board_base_env, board_token_env,
# ticket_key_prefix, board_ui_path, requester_side, self_actor, short_name),
# their `# @project-field <project> <field> <value...>` line, the reader
# (bin/fleet-conf.sh), the writer (bin/registry.sh set-project-field), the seed
# fill (bin/registry-seed.sh --fill-fields, bin/registry-fields-sync.sh), the
# renders (bin/lib/registry.sh _rg_render, bin/registry-export.sh), the loader
# (bin/load-project.sh --field, --dry-run) and bin/prod-url.sh with no literal
# fallback.
#
#   A1a-c  prod-url.sh: the registry value for a fixture project; rc 1 with the
#          project and `prod` named; no `case` literal answers for project-3
#   F1-F7  fleet-conf.sh <p> <field>, --projects-with-field, near misses, db
#          mode, --project-fields equals the worker's PROJECT_FIELD_SPECS
#   A4     fleet-conf.sh --require: rc 1, project and field named
#   W1-W4  registry.sh set-project-field against the REAL worker over SQLite
#   S1-S6  the committed seed, the fill and its sync wrapper
#   R1-R4  emit -> registry.json -> render -> reader; export template rules;
#          the snapshot import.json keeps the fields
#   L1-L3  load-project.sh --field (db and file mode) and --dry-run
#
# The registry API is the REAL harness-jobs worker over SQLite
# (tests/lib/registry-fixture.bh-5650.sh). gh, ssh and the network verbs of git
# are stubs. 0 vendor calls. Run from anywhere (exit 0 = pass).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
"$DIR/bin/llm-sites-build.sh" --compose --repo "$DIR" >/dev/null || { echo "FAIL: cannot compose catalog/llm-sites.json"; exit 1; }
. "$DIR/tests/lib/registry-fixture.bh-5650.sh" || exit 1
. "$DIR/tests/lib/registry-cache.bh-5651.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2' want '$3'"; fi; }
has() { if grep -qF -- "$2" <<<"$3"; then ok; else bad "$1: '$2' not in: $(head -c 300 <<<"$3")"; fi; }

FC="$DIR/bin/fleet-conf.sh"
FIELDS="board_base_env board_token_env ticket_key_prefix board_ui_path requester_side self_actor short_name"

# ── the fixture registry list (file mode) ──────────────────────────────────
cat > "$T/fx.conf" <<'CONF'
# fixture fleet.conf for BH-10668
fixture-proj-zz example-org/fixture-proj-zz https://zz.fixture.test /api/board 1 box-fixture
fixture-proj-yy example-org/fixture-proj-yy https://yy.fixture.test /api/board 2 box-fixture
fixture-proj-xx example-org/fixture-proj-xx - - 3 box-fixture
# @project-field fixture-proj-zz board_base_env FIXZZ_API_BASE
# @project-field fixture-proj-zz board_token_env FIXZZ_INTERNAL_API_TOKEN
# @project-field fixture-proj-zz self_actor Fixture Zz Harness
# @project-field fixture-proj-yy board_base_env FIXYY_API_BASE
# @project-field fixture-proj-yy board_token_env FIXYY_INTERNAL_API_TOKEN
## @project-field fixture-proj-xx board_token_env NEAR_MISS_ONE
# @project-field fixture-proj-xx-x board_token_env NEAR_MISS_TWO
# @project-field fixture-proj-xx board_token_env_x NEAR_MISS_THREE
# @project-field fixture-proj-xx board_token_env
# @project-field fixture-proj-ww board_token_env NEAR_MISS_FIVE
# @retired fixture-proj-vv
# @project-field fixture-proj-vv board_token_env NEAR_MISS_SIX
CONF
fx() { FLEET_CONF="$T/fx.conf" REGISTRY_SOURCE=file "$@"; }

# ── A1: prod-url.sh ────────────────────────────────────────────────────────
OUT=$(fx "$DIR/bin/prod-url.sh" fixture-proj-zz 2>"$T/a1.err"); R=$?
eq "A1a rc" "$R" "0"; eq "A1a the registry value" "$OUT" "https://zz.fixture.test"
OUT=$(fx "$DIR/bin/prod-url.sh" fixture-proj-xx 2>/dev/null); R=$?
eq "A1a a - prod is printed as today" "$R/$OUT" "0/-"
OUT=$(fx "$DIR/bin/prod-url.sh" fixture-proj-none 2>"$T/a1b.err"); R=$?
eq "A1b rc" "$R" "1"; eq "A1b stdout" "$OUT" ""
has "A1b stderr names the project" "fixture-proj-none" "$(cat "$T/a1b.err")"
has "A1b stderr names the field" "prod" "$(cat "$T/a1b.err")"
OUT=$(fx "$DIR/bin/prod-url.sh" project-3 2>/dev/null); R=$?
eq "A1c no case literal answers for project-3" "$R/$OUT" "1/"

# ── F1-F5: the reader in file mode ─────────────────────────────────────────
eq "F1 board_base_env" "$(fx "$FC" fixture-proj-zz board_base_env)" "FIXZZ_API_BASE"
eq "F2 board_token_env" "$(fx "$FC" fixture-proj-zz board_token_env)" "FIXZZ_INTERNAL_API_TOKEN"
eq "F3 self_actor whole" "$(fx "$FC" fixture-proj-zz self_actor)" "Fixture Zz Harness"
eq "F4 --projects-with-field" "$(fx "$FC" --projects-with-field board_token_env | tr '\n' ' ')" "fixture-proj-zz fixture-proj-yy "
eq "F4 --projects-with-field self_actor" "$(fx "$FC" --projects-with-field self_actor | tr '\n' ' ')" "fixture-proj-zz "
OUT=$(fx "$FC" fixture-proj-xx board_token_env); R=$?
eq "F5 near misses (##, -x project, _x field, no value) do not match" "$R/$OUT" "1/"
OUT=$(fx "$FC" fixture-proj-ww board_token_env); R=$?
eq "F5 a directive for a project with no row" "$R/$OUT" "1/"
OUT=$(fx "$FC" fixture-proj-vv board_token_env); R=$?
eq "F5 a directive for a retired project" "$R/$OUT" "1/"
OUT=$(fx "$FC" fixture-proj-yy short_name); R=$?
eq "F5 an unset field is rc 1 and no output (not an empty string)" "$R/$OUT" "1/"
eq "F5 the positional fields still answer" "$(fx "$FC" fixture-proj-zz board_prefix)" "/api/board"
eq "F5 --projects is unchanged by the directives" "$(fx "$FC" --projects | tr '\n' ' ')" "fixture-proj-zz fixture-proj-yy fixture-proj-xx "

# ── F6: the same answers from the registry cache (db mode) ─────────────────
jq -n '{version: 1, lane_boxes: [], box_accounts: [],
  boxes: [{box: "box-fixture", box_id: "fixture", tailnet_ip: null}],
  projects: [
    {project: "fixture-proj-zz", repo: "example-org/fixture-proj-zz", prod: "https://zz.fixture.test", board_prefix: "/api/board", cron_offset: 1, box: "box-fixture", position: 0, status: "active",
     board_base_env: "FIXZZ_API_BASE", board_token_env: "FIXZZ_INTERNAL_API_TOKEN", self_actor: "Fixture Zz Harness"},
    {project: "fixture-proj-yy", repo: "example-org/fixture-proj-yy", prod: "https://yy.fixture.test", board_prefix: "/api/board", cron_offset: 2, box: "box-fixture", position: 1, status: "active",
     board_base_env: "FIXYY_API_BASE", board_token_env: "FIXYY_INTERNAL_API_TOKEN"},
    {project: "fixture-proj-xx", repo: "example-org/fixture-proj-xx", prod: "-", board_prefix: "-", cron_offset: 3, box: "box-fixture", position: 2, status: "active"},
    {project: "fixture-proj-vv", repo: "-", prod: "-", board_prefix: "-", cron_offset: 0, box: null, position: 3, status: "retired", board_token_env: "NEAR_MISS_SIX"}]}' > "$T/f6.json"
mkdir -p "$T/f6"
( RCACHE_REGISTRY_JSON="$T/f6.json" rcache_install "$T/f6h" "$T/f6" ) || bad "F6 rcache_install"
db() { rcache_run "$T/f6h" "$@"; }
eq "F6 db board_base_env" "$(db "$FC" fixture-proj-zz board_base_env)" "FIXZZ_API_BASE"
eq "F6 db board_token_env" "$(db "$FC" fixture-proj-zz board_token_env)" "FIXZZ_INTERNAL_API_TOKEN"
eq "F6 db self_actor" "$(db "$FC" fixture-proj-zz self_actor)" "Fixture Zz Harness"
eq "F6 db --projects-with-field" "$(db "$FC" --projects-with-field board_token_env | tr '\n' ' ')" "fixture-proj-zz fixture-proj-yy "
OUT=$(db "$FC" fixture-proj-vv board_token_env); R=$?
eq "F6 db a retired project's field is not rendered" "$R/$OUT" "1/"

# ── F7: one field list for the shell and the worker ────────────────────────
WF=$(cd "$DIR/worker/jobs" && node --no-warnings --input-type=module -e \
  "const m = await import('./src/routes/registry.js'); console.log(m.PROJECT_FIELD_SPECS.map((s) => s.name).join(' '))" 2>&1)
eq "F7 --project-fields" "$("$FC" --project-fields | tr '\n' ' ')" "$FIELDS "
eq "F7 the worker's PROJECT_FIELD_SPECS" "$WF" "$FIELDS"
eq "F7 bin/lib/registry.sh _RG_PROJECT_FIELDS" "$(. "$DIR/bin/lib/registry.sh" && jq -r 'join(" ")' <<<"$_RG_PROJECT_FIELDS")" "$FIELDS"

# ── A4: --require ──────────────────────────────────────────────────────────
OUT=$(fx "$FC" --require fixture-proj-xx board_token_env 2>"$T/a4.err"); R=$?
eq "A4 rc" "$R" "1"; eq "A4 stdout" "$OUT" ""
E=$(cat "$T/a4.err")
has "A4 names the project" "fixture-proj-xx" "$E"
has "A4 names the field" "board_token_env" "$E"
has "A4 names the command" "bin/registry.sh set-project-field fixture-proj-xx board_token_env" "$E"
eq "A4 a set field answers" "$(fx "$FC" --require fixture-proj-zz board_token_env 2>&1)" "FIXZZ_INTERNAL_API_TOKEN"

# ── the real worker, seeded from this tree ─────────────────────────────────
rfx_setup; R=$?
if [ "$R" -eq 3 ]; then
  echo "SKIP: node:sqlite is not available (W, S2-S6, L1 skipped)"
  RFX=0
else
  [ "$R" -eq 0 ] || { echo "FAIL: the fixture registry could not be seeded"; exit 1; }
  RFX=1
fi
CLI="$DIR/bin/registry.sh"
dbval() { rfx_q "SELECT $2 AS v FROM registry_projects WHERE project='$1'" | jq -r '.[0].v // "NULL"'; }
patches() { grep -c -- '-X PATCH' "$T/curl.log"; }

if [ "$RFX" = 1 ]; then
  rfx_db "$CLI" add-project fixture-proj-zz --repo example-org/fixture-proj-zz --prod https://zz.fixture.test \
    --prefix /api/board --offset 1 --box box-small >/dev/null 2>"$T/add.err" || bad "setup add-project: $(cat "$T/add.err")"

  # ── W1-W4 ────────────────────────────────────────────────────────────────
  : > "$T/curl.log"
  OUT=$(rfx_db "$CLI" set-project-field fixture-proj-zz short_name fixzz 2>&1); R=$?
  eq "W1 rc" "$R" "0"
  has "W1 the write line" "registry: set-project-field changed=1 version=" "$OUT"
  has "W1 PATCH /api/registry/projects/fixture-proj-zz" "-X PATCH" "$(grep -F 'https://jobs.test/api/registry/projects/fixture-proj-zz' "$T/curl.log")"
  eq "W1 stored" "$(dbval fixture-proj-zz short_name)" "fixzz"
  OUT=$(rfx_db "$CLI" set-project-field fixture-proj-zz short_name - 2>&1); R=$?
  eq "W2 rc" "$R" "0"
  eq "W2 - sends null" "$(dbval fixture-proj-zz short_name)" "NULL"
  N0=$(rfx_calls)
  OUT=$(rfx_db "$CLI" set-project-field fixture-proj-zz nope x 2>&1); R=$?
  eq "W3 an unknown field rc" "$R" "2"
  eq "W3 no request" "$(rfx_calls)" "$N0"
  has "W3 names the fields" "board_base_env" "$OUT"
  OUT=$(rfx_db "$CLI" set-project-field fixture-proj-zz self_actor "Fixture Zz Harness" 2>&1); R=$?
  eq "W4 a value with spaces rc" "$R" "0"
  eq "W4 stored whole" "$(dbval fixture-proj-zz self_actor)" "Fixture Zz Harness"
  OUT=$(rfx_db "$CLI" set-project-field fixture-proj-zz board_token_env sk-ant-api03-fixture 2>&1); R=$?
  eq "W4 a secret-shaped value is refused by the route" "$R" "1"
  has "W4 the route names the field" "board_token_env" "$OUT"
  rfx_db "$CLI" set-project-field fixture-proj-zz self_actor - >/dev/null 2>&1
fi

# ── S1: the committed seed equals the literals the code holds today ────────
"$DIR/bin/registry-seed.sh" --emit --root "$DIR" > "$T/emit.json" 2>"$T/emit.err" || bad "S1 --emit: $(cat "$T/emit.err")"
emitf() { jq -r --arg p "$1" --arg f "$2" '.projects[] | select(.project == $p) | .[$f] // "NULL"' "$T/emit.json"; }
# Read from the scripts at test time, never retyped (D26). C1 removes these
# literals; then the seed is the only home and this pin has nothing to read.
lit() { sed -nE "s/^[[:space:]]*$1\)[[:space:]].*$2=\"([^\"]*)\".*/\1/p" "$3" | head -1; }
envlit() { sed -nE "s/^[[:space:]]*$1\)[[:space:]].*$2=\"\\$\\{([A-Z0-9_]+):-\\}\".*/\1/p" "$3" | head -1; }
fcf() { FLEET_CONF="$DIR/fleet.conf" REGISTRY_SOURCE=file "$DIR/bin/fleet-conf.sh" "$1" "$2" 2>/dev/null; }
S1N=0
for P in project-1 project-2 project-3 project-4; do
  B=$(envlit "$P" BASE "$DIR/bin/triage-gate.sh"); K=$(envlit "$P" TOKEN "$DIR/bin/triage-gate.sh")
  A=$(lit "$P" SELF_ACTORS "$DIR/bin/triage-gate.sh")
  SD=$(lit "$P" SIDE "$DIR/bin/post-proposal.sh"); KP=$(lit "$P" KEYPFX "$DIR/bin/post-proposal.sh"); U=$(lit "$P" UIP "$DIR/bin/post-proposal.sh")
  NS=$(sed -nE "s/^[[:space:]]*$P\)[[:space:]]+printf '([a-z]+)'.*/\1/p" "$DIR/bin/lib/ticket-lock.sh" | head -1)
  [ -n "$B$K$A$SD$KP$U$NS" ] || continue
  S1N=$((S1N + 1))
  # BH-10837 (C1) took the triage-gate literals out. The gate now reads these
  # three with bin/fleet-conf.sh, so with no literal the pin is that reader.
  [ -n "$B" ] || B=$(fcf "$P" board_base_env); [ -n "$K" ] || K=$(fcf "$P" board_token_env)
  [ -n "$A" ] || A=$(fcf "$P" self_actor)
  eq "S1 $P board_base_env" "$(emitf "$P" board_base_env)" "${B:-NULL}"
  eq "S1 $P board_token_env" "$(emitf "$P" board_token_env)" "${K:-NULL}"
  eq "S1 $P self_actor" "$(emitf "$P" self_actor)" "${A:-NULL}"
  eq "S1 $P requester_side" "$(emitf "$P" requester_side)" "${SD:-NULL}"
  eq "S1 $P ticket_key_prefix" "$(emitf "$P" ticket_key_prefix)" "${KP:-NULL}"
  eq "S1 $P board_ui_path" "$(emitf "$P" board_ui_path)" "${U:-NULL}"
  eq "S1 $P short_name" "$(emitf "$P" short_name)" "${NS:-NULL}"
done
SO=$(sed -nE 's/.*\[project-9\]=([A-Z]+).*/\1/p' "$DIR/bin/board-invariants.sh" | head -1)
[ -z "$SO" ] || eq "S1 project-9 ticket_key_prefix" "$(emitf project-9 ticket_key_prefix)" "$SO"
[ "$S1N" -gt 0 ] || echo "S1 note: no board literal left in bin/triage-gate.sh (slice C1 moved them); the seed is the only home"
eq "S1 a project with no seed line has no field key" "$(jq -r '.projects[] | select(.project == "cromford") | [keys[] | select(. == "short_name" or . == "board_token_env")] | length' "$T/emit.json")" "0"
# A typo in a field name is refused, never dropped.
mkdir -p "$T/typo"; cp -r "$DIR/catalog" "$T/typo/catalog"
{ cat "$DIR/fleet.conf"; echo "# @project-field cromford board_tokn_env FIXTURE_X"; } > "$T/typo/fleet.conf"
"$DIR/bin/registry-seed.sh" --emit --root "$T/typo" > /dev/null 2>"$T/typo.err"; R=$?
eq "S1 a typo field rc" "$R" "2"
has "S1 the typo is named" "board_tokn_env" "$(cat "$T/typo.err")"

if [ "$RFX" = 1 ]; then
  # ── S2-S6: --fill-fields against the real worker ─────────────────────────
  mkdir -p "$T/fill"
  cat > "$T/fill/fleet.conf" <<'CONF'
fixture-proj-zz example-org/fixture-proj-zz https://zz.fixture.test /api/board 1 box-small
fixture-proj-yy example-org/fixture-proj-yy https://yy.fixture.test /api/board 2 box-small
# @project-field fixture-proj-zz board_base_env FIXZZ_API_BASE
# @project-field fixture-proj-zz board_token_env FIXZZ_INTERNAL_API_TOKEN
# @project-field fixture-proj-zz ticket_key_prefix ZZ
# @project-field fixture-proj-zz board_ui_path /fixture-board
# @project-field fixture-proj-zz requester_side client
# @project-field fixture-proj-zz self_actor Fixture Zz Harness
# @project-field fixture-proj-zz short_name fixzz
# @project-field fixture-proj-yy board_base_env FIXYY_API_BASE
CONF
  fill() { REGISTRY_CACHE_TTL_S=0 rfx_db "$DIR/bin/registry-seed.sh" --fill-fields --root "$T/fill"; }
  : > "$T/curl.log"
  OUT=$(fill 2>"$T/s2.err"); R=$?
  eq "S2 rc" "$R" "0"
  eq "S2 the count line" "$OUT" "registry-seed: fill-fields patched=1 fields=7 kept=0"
  eq "S2 one PATCH" "$(patches)" "1"
  for F in $FIELDS; do
    W=$(awk -v f="$F" '$1 == "#" && $2 == "@project-field" && $3 == "fixture-proj-zz" && $4 == f { v = $5; for (i = 6; i <= NF; i++) v = v " " $i; print v }' "$T/fill/fleet.conf")
    eq "S2 $F stored" "$(dbval fixture-proj-zz "$F")" "$W"
  done
  has "S6 a directive for a project D1 lacks is named" "fixture-proj-yy" "$(cat "$T/s2.err")"
  eq "S6 no project row created" "$(rfx_q "SELECT COUNT(*) AS n FROM registry_projects WHERE project='fixture-proj-yy'" | jq '.[0].n')" "0"

  # S3: an operator value is kept; only the null field is filled.
  rfx_db "$CLI" set-project-field fixture-proj-zz short_name operator-set >/dev/null 2>&1
  rfx_db "$CLI" set-project-field fixture-proj-zz board_ui_path - >/dev/null 2>&1
  : > "$T/curl.log"
  OUT=$(fill 2>/dev/null); R=$?
  eq "S3 rc" "$R" "0"
  eq "S3 the count line" "$OUT" "registry-seed: fill-fields patched=1 fields=1 kept=6"
  eq "S3 the operator value is kept" "$(dbval fixture-proj-zz short_name)" "operator-set"
  eq "S3 the null field is filled" "$(dbval fixture-proj-zz board_ui_path)" "/fixture-board"
  : > "$T/curl.log"
  OUT=$(fill 2>/dev/null); R=$?
  eq "S3 nothing to do rc" "$R" "0"
  eq "S3 nothing to do line" "$OUT" "registry-seed: fill-fields patched=0 fields=0 kept=7"
  eq "S3 nothing to do sends no PATCH" "$(patches)" "0"

  # S4/S5: the sync wrapper. A PATCH 500 leaves no stamp; one ALERTS line per hash.
  H="$T/sync"
  for s in bin/registry-fields-sync.sh bin/registry-seed.sh bin/fleet-conf.sh; do
    scratch_install_closure "$s" "$H" >/dev/null || bad "S4 closure $s"
  done
  mkdir -p "$H/env" "$H/logs" "$H/state"
  printf '#!/bin/bash\necho "fixture-stamp $*" >> "${HARNESS:?}/logs/ALERTS.log"\n' > "$H/bin/alert-line.sh"; chmod +x "$H/bin/alert-line.sh"
  mkdir -p "$T/bin500"
  cat > "$T/bin500/curl" <<SH
#!/bin/bash
case " \$* " in *" -X PATCH "*) if [ -e "$T/patch-500" ]; then echo "{\"error\":\"fixture outage\"}"; echo 500; exit 0; fi ;; esac
exec "$T/bin/curl" "\$@"
SH
  chmod +x "$T/bin500/curl"
  sync_run() {
    env PATH="$T/bin500:$T/bin:$PATH" HARNESS="$H" HARNESS_CHECKOUT="$T/fill" JOBS_URL=https://jobs.test \
      HARNESS_SECRET=fixture-secret REGISTRY_ADMIN_TOKEN=fixture-admin-token REGISTRY_CACHE_TTL_S=0 \
      "$H/bin/registry-fields-sync.sh"
  }
  rfx_db "$CLI" set-project-field fixture-proj-zz requester_side - >/dev/null 2>&1
  : > "$T/patch-500"
  sync_run; R=$?
  eq "S4 the wrapper exits 0" "$R" "0"
  [ ! -e "$H/state/registry-fields/filled" ] && ok || bad "S4 a failed PATCH wrote the stamp"
  eq "S4 not filled" "$(dbval fixture-proj-zz requester_side)" "NULL"
  has "S4 the failure is the PATCH 500" "PATCH fixture-proj-zz failed (rc=0 http=500" "$(cat "$H/logs/registry-fields-sync.log" 2>/dev/null)"
  sync_run
  eq "S5 one ALERTS line for two failing runs of one hash" "$(grep -c 'registry project fields' "$H/logs/ALERTS.log" 2>/dev/null)" "1"
  rm -f "$T/patch-500"
  sync_run; R=$?
  eq "S4 the next run patches" "$(dbval fixture-proj-zz requester_side)" "client"
  [ -s "$H/state/registry-fields/filled" ] && ok || bad "S4 the success wrote no stamp"
  grep -q ' filled ' "$H/logs/registry-fields-sync.log" && ok || bad "S4 no filled line: $(cat "$H/logs/registry-fields-sync.log" 2>/dev/null)"
  : > "$T/curl.log"
  sync_run
  eq "S4 a stamped hash sends nothing" "$(rfx_calls)" "0"

  # ── R1: emit -> registry.json -> _rg_render -> fleet-conf.sh ─────────────
  ( rcache_install "$T/r1h" "$DIR" ) || bad "R1 rcache_install"
  for P in project-1 project-2 project-3 project-4 project-9; do
    for F in $FIELDS; do
      eq "R1 $P $F" "$(rcache_run "$T/r1h" "$FC" "$P" "$F" 2>/dev/null)" "$(REGISTRY_SOURCE=file FLEET_CONF="$DIR/fleet.conf" "$FC" "$P" "$F" 2>/dev/null)"
    done
  done
  eq "R1 project-3 board_base_env" "$(rcache_run "$T/r1h" "$FC" project-3 board_base_env)" "PROJECT_3_APP_BASE"

  # ── R2/R3: the export template rules ─────────────────────────────────────
  EXP="$DIR/bin/registry-export.sh"
  "$DIR/bin/registry-seed.sh" --emit --root "$DIR" > "$T/r3.seed.json"
  "$T/bin/curl" -sS -X POST -H "@$T/seed.headers" --data-binary "@$T/r3.seed.json" https://jobs.test/api/registry/import > "$T/r3.import.out"
  REGISTRY_CACHE_TTL_S=0 rfx_db "$EXP" --fleet-conf --template "$DIR/fleet.conf" > "$T/r3.conf" 2>"$T/r3.err"
  # The fixture projects added above are appended; the committed file is a prefix.
  head -n "$(wc -l < "$DIR/fleet.conf")" "$T/r3.conf" > "$T/r3.head"
  cmp -s "$T/r3.head" "$DIR/fleet.conf" && ok \
    || bad "R3 the export with the committed file as template is not that file: $(diff "$DIR/fleet.conf" "$T/r3.conf" | head -5)"
  rfx_db "$CLI" set-project-field project-3 board_ui_path - >/dev/null 2>&1
  rfx_db "$CLI" set-project-field cromford short_name fixcrom >/dev/null 2>&1
  REGISTRY_CACHE_TTL_S=0 rfx_db "$EXP" --fleet-conf --template "$DIR/fleet.conf" > "$T/r2.conf" 2>/dev/null
  grep -q '^# @project-field project-3 board_ui_path' "$T/r2.conf" && bad "R2 a template line whose field D1 lacks was kept" || ok
  grep -q '^# @project-field project-3 board_base_env PROJECT_3_APP_BASE$' "$T/r2.conf" && ok || bad "R2 the other project-3 lines must stay"
  grep -qx '# @project-field cromford short_name fixcrom' "$T/r2.conf" && ok || bad "R2 a D1 field with no template line is appended"
  rfx_db "$CLI" set-project-field project-3 board_base_env FIXTURE_project-3_BASE >/dev/null 2>&1
  REGISTRY_CACHE_TTL_S=0 rfx_db "$EXP" --fleet-conf --template "$DIR/fleet.conf" > "$T/r2b.conf" 2>/dev/null
  grep -qx '# @project-field project-3 board_base_env FIXTURE_project-3_BASE' "$T/r2b.conf" && ok || bad "R2 the D1 value replaces the template value"
  eq "R2 one line per field" "$(grep -c '^# @project-field project-3 board_base_env ' "$T/r2b.conf")" "1"

  # ── R4: the snapshot import.json keeps the fields ────────────────────────
  REGISTRY_CACHE_TTL_S=0 rfx_db "$EXP" --snapshot "$T/snap" --checkout "$DIR" >/dev/null 2>&1 || bad "R4 snapshot rc"
  eq "R4 import.json keeps a field" "$(jq -r '.projects[] | select(.project == "cromford") | .short_name' "$T/snap/latest/import.json" 2>/dev/null)" "fixcrom"
  eq "R4 import.json keeps self_actor" "$(jq -r '.projects[] | select(.project == "project-3") | .self_actor' "$T/snap/latest/import.json" 2>/dev/null)" "project-3 AI Harness"
fi

# ── L1-L3: load-project.sh ─────────────────────────────────────────────────
REAL_GIT=$(command -v git); export REAL_GIT
mkdir -p "$T/stub"
ghfake_install "$T/stub/gh" --then-rc 0
ghfake_route "$T/stub/gh" '*defaultBranchRef.name*' --out main
ghfake_route "$T/stub/gh" '"repo view"*' --out '{}'
ghfake_route "$T/stub/gh" '*' --out '[]'
cat > "$T/stub/git" <<'STUB'
#!/bin/bash
case "$1" in
  pull|push|fetch) exit 0 ;;
  rev-parse) case "$*" in *origin/*) exec "$REAL_GIT" rev-parse HEAD ;; esac ;;
esac
exec "$REAL_GIT" "$@"
STUB
printf '#!/bin/bash\necho zzz-fixture-host\n' > "$T/stub/hostname"
chmod +x "$T/stub/gh" "$T/stub/git" "$T/stub/hostname"
mkrepo() {
  local R="$1" s
  mkdir -p "$R/prompts"
  for s in bin/load-project.sh bin/fleet-conf.sh bin/box-for.sh bin/registry.sh bin/render-crontab.sh; do
    scratch_install_closure "$s" "$R" >/dev/null || return 1
  done
  cp "$DIR/prompts/TEMPLATE-GH.md" "$R/prompts/TEMPLATE-GH.md"
  cp "$DIR/fleet.conf" "$R/fleet.conf"
  ( cd "$R" && "$REAL_GIT" init -q . && "$REAL_GIT" config user.email t@t && "$REAL_GIT" config user.name t \
      && "$REAL_GIT" add -A && "$REAL_GIT" commit -qm base ) >/dev/null 2>&1
}

# L2: --dry-run prints every field, writes nothing, calls nothing.
mkrepo "$T/l2" || bad "L2 scratch checkout"
cp "$T/l2/fleet.conf" "$T/l2.orig"
[ "$RFX" = 1 ] && : > "$T/curl.log"
OUT=$(cd "$T/l2" && PATH="$T/stub:$PATH" REGISTRY_SOURCE=file bash bin/load-project.sh example-org/fixture-ld --project fixture-ld \
  --box box-small --dry-run --field board_ui_path=/fixture-board 2>&1); R=$?
eq "L2 rc" "$R" "0"
has "L2 the row" "dry-run: registry row fixture-ld example-org/fixture-ld - - " "$OUT"
has "L2 the given field" "dry-run: field board_ui_path=/fixture-board" "$OUT"
for F in $FIELDS; do
  [ "$F" = board_ui_path ] && continue
  has "L2 unset $F prints the command" "dry-run: field $F unset; set it later with: bin/registry.sh set-project-field fixture-ld $F <value>" "$OUT"
done
cmp -s "$T/l2/fleet.conf" "$T/l2.orig" && ok || bad "L2 fleet.conf changed"
[ ! -e "$T/l2/prompts/fixture-ld.md" ] && ok || bad "L2 a prompt was rendered"
eq "L2 no commit" "$("$REAL_GIT" -C "$T/l2" rev-list --count HEAD)" "1"
[ "$RFX" = 1 ] && eq "L2 no registry call" "$(rfx_calls)" "0"
OUT=$(cd "$T/l2" && PATH="$T/stub:$PATH" bash bin/load-project.sh example-org/fixture-ld --project fixture-ld --dry-run --field nope=x 2>&1); R=$?
eq "L2 an unknown --field name rc" "$R" "2"
has "L2 names it" "nope" "$OUT"

# L3: file mode appends the directive lines in the same commit.
mkrepo "$T/l3" || bad "L3 scratch checkout"
OUT=$(cd "$T/l3" && PATH="$T/stub:$PATH" REGISTRY_SOURCE=file bash bin/load-project.sh example-org/fixture-lf --project fixture-lf \
  --box box-small --no-bootstrap --field board_ui_path=/fixture-board --field "self_actor=Fixture Lf Harness" 2>&1); R=$?
eq "L3 rc" "$R" "0"; [ "$R" = 0 ] || echo "$OUT" | tail -20
grep -qx '# @project-field fixture-lf board_ui_path /fixture-board' "$T/l3/fleet.conf" && ok || bad "L3 no board_ui_path line"
eq "L3 reads back" "$(REGISTRY_SOURCE=file FLEET_CONF="$T/l3/fleet.conf" "$FC" fixture-lf self_actor)" "Fixture Lf Harness"
grep -q '^+# @project-field fixture-lf self_actor' <<<"$("$REAL_GIT" -C "$T/l3" show HEAD -- fleet.conf)" && ok || bad "L3 the lines are not in the commit"
has "L3 an unset field prints the command" "bin/registry.sh set-project-field fixture-lf short_name <value>" "$OUT"

# L1: db mode writes the field through the route after add-project.
if [ "$RFX" = 1 ]; then
  mkrepo "$T/l1" || bad "L1 scratch checkout"
  cp "$T/l1/fleet.conf" "$T/l1.orig"
  : > "$T/curl.log"
  OUT=$(cd "$T/l1" && PATH="$T/stub:$PATH" rfx_db bash bin/load-project.sh example-org/fixture-ld --project fixture-ld \
    --box box-small --no-bootstrap --field board_ui_path=/fixture-board 2>&1); R=$?
  eq "L1 rc" "$R" "0"; [ "$R" = 0 ] || echo "$OUT" | tail -20
  eq "L1 stored" "$(dbval fixture-ld board_ui_path)" "/fixture-board"
  has "L1 PATCH after add-project" "-X PATCH" "$(grep -F 'api/registry/projects/fixture-ld' "$T/curl.log")"
  cmp -s "$T/l1/fleet.conf" "$T/l1.orig" && ok || bad "L1 db mode changed fleet.conf"
fi

echo "registry-project-fields: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
