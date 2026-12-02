#!/bin/bash
# tests/migration-ledger-read.bh-11150-test.sh — BH-11150: the ledger probe of
# the merge conductor (mmh_probe) and of the data lane (dlp_probe) reads
# /api/internal/migrations/ledger with a read-only token when one is set, and
# never sends MIGRATION_TOKEN then. The Fly-placed conductor reads the base and
# the read token from process env (DATA_LANE_APP_BASE_<P>,
# MIGRATION_LEDGER_READ_TOKEN_<P>), staged by mmh_ledger_stage_lines.
#
#   R1-R12  mmh_ledger_resolve decision table (bin/lib/migration-hold.sh)
#   M1-M6   mmh_probe through the resolver: route, header, argv, messages
#   D0-D5   dlp_probe and dlp_probe_alert_line (bin/lib/data-lane-pending.sh)
#   S1-S3   mmh_ledger_stage_lines: the Fly secret lines, never MIGRATION_TOKEN
#   X1      the resolver and stage functions hold no request code; no POST
#   V1      every fake curl URL is on a .test host (0 network)
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/migration-ledger-read.bh-11150-test.sh   (exit 0 = pass)
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
set -uo pipefail
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: migration-ledger-read: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
export REGISTRY_SOURCE=file
unset HARNESS_ENV_DIR MIGRATION_TOKEN DATA_LANE_APP_BASE MIGRATION_LEDGER_READ_TOKEN

R="$T/r"; mkdir -p "$R"
scratch_install_closure bin/lib/migration-hold.sh "$R" >/dev/null || bad "install the closure of bin/lib/migration-hold.sh"
scratch_install_closure bin/lib/data-lane-pending.sh "$R" >/dev/null || bad "install the closure of bin/lib/data-lane-pending.sh"

# ---- the fake curl ----------------------------------------------------------
# FX/argv.log: the whole argv, one line per call. FX/hdr.log: the text of each
# -H @file. FX/urls.log: the URL. <route>-code / <route>-body answer it
# (absent: 200 {"applied":[]}).
FX="$T/fx"; FB="$T/fakebin"; mkdir -p "$FX" "$FB"
cat > "$FB/curl" <<EOF
#!/bin/bash
FX="$FX"
printf '%s\n' "\$*" >> "\$FX/argv.log"
out=""; w=""; URL=""
while [ \$# -gt 0 ]; do case "\$1" in
  -o) out="\$2"; shift 2 ;; -w) w="\$2"; shift 2 ;;
  -H) case "\$2" in @*) cat "\${2#@}" >> "\$FX/hdr.log" ;; *) printf '%s\n' "\$2" >> "\$FX/hdr.log" ;; esac; shift 2 ;;
  -m|-X|--max-time|--connect-timeout) printf '%s\n' "\$1 \$2" >> "\$FX.opts.log"; shift 2 ;;
  -*) shift ;; *) URL="\$1"; shift ;;
esac; done
printf '%s\n' "\$URL" >> "\$FX/urls.log"; printf '%s\n' "\$URL" >> "\$FX.all-urls.log"
case "\$URL" in
  */api/internal/migrations/ledger) r=ledger ;;
  */api/internal/migrations/status) r=status ;;
  *) r=other ;;
esac
code=\$(cat "\$FX/\$r-code" 2>/dev/null || echo 200)
body=\$(cat "\$FX/\$r-body" 2>/dev/null || echo '{"applied":[]}')
[ "\$r" = other ] && { code=404; body='{}'; }
if [ -n "\$out" ]; then printf '%s' "\$body" > "\$out"; else printf '%s' "\$body"; fi
[ -n "\$w" ] && printf '%s' "\$code"
exit 0
EOF
chmod +x "$FB/curl"
export PATH="$FB:$PATH"
fxreset() { rm -f "$FX"/*.log "$FX"/*-code "$FX"/*-body; }
nreq() { if [ -f "$FX/urls.log" ]; then grep -c . "$FX/urls.log"; else echo 0; fi; }
ntmp() { find "$TMPDIR" -maxdepth 1 \( -name 'mmh-probe.*' -o -name 'dlp-probe.*' \) 2>/dev/null | grep -c .; }

export TMPDIR="$T/tmp"; mkdir -p "$TMPDIR"
ENVD="$T/env"; mkdir -p "$ENVD"
P=project-6-os
EF="$ENVD/$P.env"
RTOK=fixture-read-token
WTOK=fixture-write-token
BASE=https://app.test

# setting_get: no rows, so mmh_probe uses its defaults.
setting_get() { return 2; }

# ============================================================================
# D0 — the production path: bin/review-rescue.sh sources ONLY
# data-lane-pending.sh. dlp_probe must load the resolver itself.
# ============================================================================
G="$T/repo"; mkdir -p "$G/prisma/migrations"
git -C "$G" init -q
HEADSQL=$'-- fixture migration\nCREATE TABLE fixture_x (id int);\n'
HSUM=$(printf '%s' "$HEADSQL" | sha256sum | cut -c1-64)
printf '%s' "$HEADSQL" > "$G/prisma/migrations/0087_x.sql"
git -C "$G" add -A && git -C "$G" -c user.email=fixture@example.test -c user.name=fixture commit -qm fixture
GH=$(git -C "$G" rev-parse HEAD)

fxreset
printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_TOKEN=$WTOK" "MIGRATION_LEDGER_READ_TOKEN=$RTOK" > "$EF"
jq -nc --arg c "$HSUM" '{applied:[{filename:"0087_x.sql",checksum:$c}],tenants:[]}' > "$FX/ledger-body"
OUT=$(env -i PATH="$PATH" HOME="$T" TMPDIR="$TMPDIR" HENV="$ENVD" bash -c '
  . "$1/bin/lib/data-lane-pending.sh" || exit 9
  dlp_probe "$2" "$3" "$4" prisma/migrations/0087_x.sql' _ "$R" "$P" "$G" "$GH"); RC=$?
[ "$RC" = 0 ] && [ "$(sed -n 1p <<<"$OUT")" = confirmed ] && grep -qxF "$BASE/api/internal/migrations/ledger" "$FX/urls.log" 2>/dev/null \
  && ok || bad "D0 dlp_probe sourced alone does not read /ledger: rc $RC '$OUT' urls $(cat "$FX/urls.log" 2>/dev/null)"

# shellcheck source=bin/lib/migration-hold.sh
. "$R/bin/lib/migration-hold.sh" || bad "source migration-hold.sh"
# shellcheck source=bin/lib/data-lane-pending.sh
. "$R/bin/lib/data-lane-pending.sh" || bad "source data-lane-pending.sh"

# ============================================================================
# R1-R12 — mmh_ledger_resolve
# ============================================================================
res() { # res <envd>: prints "rc|route|tokvar|from|base|tok"
  local rc=0
  mmh_ledger_resolve "$P" "$1" || rc=$?
  printf '%s|%s|%s|%s|%s|%s\n' "$rc" "${MLR_ROUTE:-}" "${MLR_TOKVAR:-}" "${MLR_FROM:-}" "${MLR_BASE:-}" "${MLR_TOK:-}"
}
if ! declare -F mmh_ledger_resolve >/dev/null; then
  bad "R* mmh_ledger_resolve missing: R1-R12 not run"
else
  printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_LEDGER_READ_TOKEN=$RTOK" > "$EF"
  [ "$(res "$ENVD")" = "0|ledger|MIGRATION_LEDGER_READ_TOKEN|$EF|$BASE|$RTOK" ] && ok || bad "R1 read only: $(res "$ENVD")"

  printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_TOKEN=$WTOK" "MIGRATION_LEDGER_READ_TOKEN=$RTOK" > "$EF"
  [ "$(res "$ENVD")" = "0|ledger|MIGRATION_LEDGER_READ_TOKEN|$EF|$BASE|$RTOK" ] && ok || bad "R2 both set: the read token wins: $(res "$ENVD")"

  printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_TOKEN=$WTOK" > "$EF"
  [ "$(res "$ENVD")" = "0|status|MIGRATION_TOKEN|$EF|$BASE|$WTOK" ] && ok || bad "R3 today's path: $(res "$ENVD")"

  printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_LEDGER_READ_TOKEN=" "MIGRATION_TOKEN=$WTOK" > "$EF"
  [ "$(res "$ENVD")" = "0|status|MIGRATION_TOKEN|$EF|$BASE|$WTOK" ] && ok || bad "R4 an empty read value keeps the status route: $(res "$ENVD")"

  printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "#MIGRATION_LEDGER_READ_TOKEN=$RTOK" "MIGRATION_TOKEN=$WTOK" > "$EF"
  [ "$(res "$ENVD")" = "0|status|MIGRATION_TOKEN|$EF|$BASE|$WTOK" ] && ok || bad "R5 a commented read line keeps the status route: $(res "$ENVD")"

  rm -f "$EF"
  OUT=$(DATA_LANE_APP_BASE_project-6_OS=$BASE MIGRATION_LEDGER_READ_TOKEN_project-6_OS=$RTOK res "$ENVD")
  [ "$OUT" = "0|ledger|MIGRATION_LEDGER_READ_TOKEN_project-6_OS|process env|$BASE|$RTOK" ] && ok || bad "R6 Fly process env: $OUT"

  OUT=$(MIGRATION_TOKEN=$WTOK MIGRATION_TOKEN_project-6_OS=$WTOK DATA_LANE_APP_BASE_project-6_OS=$BASE res "$ENVD")
  [[ $OUT == 3\|* ]] && [[ $OUT != *"$WTOK"* ]] && ok || bad "R7 a process-env MIGRATION_TOKEN is never read: $OUT"

  OUT=$(DATA_LANE_APP_BASE_project-6=$BASE MIGRATION_LEDGER_READ_TOKEN_project-6=$RTOK res "$ENVD")
  [[ $OUT == 3\|* ]] && ok || bad "R8 another project's suffixed vars do not match: $OUT"

  printf 'DATA_LANE_APP_BASE=%s\n' "$BASE" > "$EF"
  OUT=$(MIGRATION_LEDGER_READ_TOKEN_project-6_OS=$RTOK res "$ENVD")
  [ "$OUT" = "0|ledger|MIGRATION_LEDGER_READ_TOKEN_project-6_OS|process env|$BASE|$RTOK" ] && ok || bad "R9 file base, env read token: $OUT"

  printf '%s\n' "MIGRATION_LEDGER_READ_TOKEN=$RTOK" > "$EF"
  rc=0; mmh_ledger_resolve "$P" "$ENVD" || rc=$?
  [ "$rc" = 3 ] && [[ $MLR_WHY == *"DATA_LANE_APP_BASE is not set in the env this lane reads ($EF; process env DATA_LANE_APP_BASE_project-6_OS)"* ]] \
    && [[ $MLR_WHY != *"no ledger token"* ]] && ok || bad "R10 no base: rc $rc why '$MLR_WHY'"

  printf '%s\n' "DATA_LANE_APP_BASE=\"$BASE\"" "MIGRATION_LEDGER_READ_TOKEN=fixture-old-token" "MIGRATION_LEDGER_READ_TOKEN=\"$RTOK\"" > "$EF"
  [ "$(res "$ENVD")" = "0|ledger|MIGRATION_LEDGER_READ_TOKEN|$EF|$BASE|$RTOK" ] && ok || bad "R11 quotes stripped, last line wins: $(res "$ENVD")"

  rc=0; mmh_ledger_resolve "$P" "" || rc=$?
  [ "$rc" = 3 ] && [[ $MLR_WHY == *"DATA_LANE_APP_BASE is not set in the env this lane reads (no env dir; process env DATA_LANE_APP_BASE_project-6_OS)"* ]] \
    && [[ $MLR_WHY == *"no ledger token is set in the env this lane reads (no env dir; process env MIGRATION_LEDGER_READ_TOKEN_project-6_OS)"* ]] \
    && ok || bad "R12 no env dir: rc $rc why '$MLR_WHY'"
fi

# ============================================================================
# M1-M6 — mmh_probe
# ============================================================================
HENV="$ENVD"; export HENV
mprobe() { MMH_PATHS=""; MMH_STRICT=0; MMH_VERDICT=""; MMH_DETAIL=""; mmh_probe "$P" "$@"; }
TMP0=$(ntmp)

fxreset
printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_TOKEN=$WTOK" "MIGRATION_LEDGER_READ_TOKEN=$RTOK" > "$EF"
printf '%s' '{"applied":[{"filename":"0423_x.sql","checksum":"c0ffee"}],"tenants":[]}' > "$FX/ledger-body"
mprobe 0423_x
grep -qxF "$BASE/api/internal/migrations/ledger" "$FX/urls.log" 2>/dev/null && [ "$(nreq)" = 1 ] && ok || bad "M1 the ledger route was not the one call: $(cat "$FX/urls.log" 2>/dev/null)"
grep -qxF "Authorization: Bearer $RTOK" "$FX/hdr.log" 2>/dev/null && ok || bad "M1 the header does not carry the read token"
grep -qF "$WTOK" "$FX/hdr.log" "$FX/argv.log" 2>/dev/null && bad "M1 MIGRATION_TOKEN was sent with a read token set" || ok
[ "$MMH_VERDICT" = applied ] && ok || bad "M1 the ledger answer names the file: verdict $MMH_VERDICT ($MMH_DETAIL)"
grep -qF "$RTOK" "$FX/argv.log" 2>/dev/null && bad "M5 the read token is on curl argv" || ok

fxreset
printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_TOKEN=$WTOK" > "$EF"
printf '%s' '{"applied":[{"filename":"0423_x.sql"}]}' > "$FX/status-body"
mprobe 0423_x
grep -qxF "$BASE/api/internal/migrations/status" "$FX/urls.log" 2>/dev/null && [ "$(nreq)" = 1 ] && ok || bad "M2 no read key: the status route: $(cat "$FX/urls.log" 2>/dev/null)"
grep -qxF "Authorization: Bearer $WTOK" "$FX/hdr.log" 2>/dev/null && ok || bad "M2 the header does not carry MIGRATION_TOKEN"
[ "$MMH_VERDICT" = applied ] && ok || bad "M2 verdict $MMH_VERDICT ($MMH_DETAIL)"
grep -qF "$WTOK" "$FX/argv.log" 2>/dev/null && bad "M5 MIGRATION_TOKEN is on curl argv" || ok

fxreset
: > "$EF"
mprobe 0423_x
[ "$MMH_VERDICT" = unreadable ] && [[ $MMH_DETAIL == "probe not configured: "*"not set in the env this lane reads ($EF;"* ]] && [ "$(nreq)" = 0 ] \
  && ok || bad "M3 not configured: verdict $MMH_VERDICT detail '$MMH_DETAIL' requests $(nreq)"

fxreset
printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_LEDGER_READ_TOKEN=$RTOK" > "$EF"
echo 401 > "$FX/ledger-code"
mprobe 0423_x
[ "$MMH_VERDICT" = unreadable ] && [[ $MMH_DETAIL == *"the token was refused (HTTP 401, MIGRATION_LEDGER_READ_TOKEN from $EF)"* ]] \
  && ok || bad "M4 refused: verdict $MMH_VERDICT detail '$MMH_DETAIL'"
fxreset
echo 500 > "$FX/ledger-code"
mprobe 0423_x
[ "$MMH_VERDICT" = unreadable ] && [[ $MMH_DETAIL == *"migrations/ledger answered HTTP 500"* ]] && ok || bad "M4 a 500 names the ledger route: '$MMH_DETAIL'"
fxreset
printf 'not json' > "$FX/ledger-body"
mprobe 0423_x
[ "$MMH_VERDICT" = unreadable ] && [[ $MMH_DETAIL == *"migrations/ledger did not answer a JSON applied list"* ]] && ok || bad "M4 a bad body names the ledger route: '$MMH_DETAIL'"

# M6 — the /ledger shape, name plus checksum through mmh_head_sums.
fxreset
gh_rest() { GH_REST_STATUS=200; jq -nc --arg c "$(printf '%s' "$HEADSQL" | base64 -w0)" '{encoding:"base64",content:$c}'; }
m6() { MMH_PATHS=$'0423_x\tprisma/migrations/0423_x/migration.sql'; MMH_SLUG=example-org/fixture-repo; MMH_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; MMH_STRICT=0; mmh_probe "$P" 0423_x; }
jq -nc --arg c "$HSUM" '{applied:[{filename:"0423_x",checksum:$c}],tenants:[{id:"t-fixture"}]}' > "$FX/ledger-body"
m6
[ "$MMH_VERDICT" = applied ] && ok || bad "M6 the head checksum on /ledger: verdict $MMH_VERDICT ($MMH_DETAIL)"
jq -nc '{applied:[{filename:"0423_x",checksum:"0000000000000000000000000000000000000000000000000000000000000000"}],tenants:[]}' > "$FX/ledger-body"
m6
[ "$MMH_VERDICT" = missing ] && [[ $MMH_DETAIL == *"applied at checksum 000000000000"* ]] && ok || bad "M6 a changed checksum on /ledger: verdict $MMH_VERDICT ($MMH_DETAIL)"
unset -f gh_rest
MMH_PATHS=""
[ "$(ntmp)" = "$TMP0" ] && ok || bad "M* mmh_probe left temp dirs: $(ntmp) vs $TMP0"

# ============================================================================
# D1-D5 — dlp_probe
# ============================================================================
dprobe() { DOUT=$(dlp_probe "$P" "$G" "$GH" prisma/migrations/0087_x.sql); DRC=$?; }

fxreset
printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_TOKEN=$WTOK" "MIGRATION_LEDGER_READ_TOKEN=$RTOK" > "$EF"
jq -nc --arg c "$HSUM" '{applied:[{filename:"0087_x.sql",checksum:$c}],tenants:[]}' > "$FX/ledger-body"
dprobe
grep -qxF "$BASE/api/internal/migrations/ledger" "$FX/urls.log" 2>/dev/null && ok || bad "D1 dlp_probe did not ask the ledger route: $(cat "$FX/urls.log" 2>/dev/null)"
grep -qxF "Authorization: Bearer $RTOK" "$FX/hdr.log" 2>/dev/null && ok || bad "D1 the header does not carry the read token"
grep -qF "$WTOK" "$FX/hdr.log" "$FX/argv.log" 2>/dev/null && bad "D1 MIGRATION_TOKEN was sent with a read token set" || ok
grep -qF "$RTOK" "$FX/argv.log" 2>/dev/null && bad "D1 the read token is on curl argv" || ok
[ "$DRC" = 0 ] && [ "$DOUT" = $'confirmed\nledger: 0087_x.sql applied at the head checksum' ] && ok || bad "D5 the /ledger shape confirms: rc $DRC '$DOUT'"

fxreset
echo 401 > "$FX/ledger-code"
dprobe
DDET=$(sed -n 2p <<<"$DOUT")
[ "$DRC" = 75 ] && [ "$DDET" = "probe: the token was refused (HTTP 401, MIGRATION_LEDGER_READ_TOKEN)" ] && ok || bad "D2 refused: rc $DRC '$DOUT'"
QR="$T/qr"; mkdir -p "$QR"
printf 'url=https://github.com/o/fixture/pull/501\nfile=prisma/migrations/0087_x.sql\n' > "$QR/data-lane-pending"
AL=$(dlp_probe_alert_line "$QR" "$P" TP-87 75 "$DDET" 2026-11-30T00:00:00Z 24)
[[ $AL == *"set a MIGRATION_LEDGER_READ_TOKEN the app accepts in env/$P.env"* ]] && ok || bad "D2 the alert fix names the read token: '$AL'"
AL=$(dlp_probe_alert_line "$QR" "$P" TP-87 75 "probe: the token was refused (HTTP 401, MIGRATION_TOKEN)" 2026-11-30T00:00:00Z 24)
[[ $AL == *"set a MIGRATION_TOKEN the app accepts in env/$P.env"* ]] && ok || bad "D2 the alert fix for the write token: '$AL'"

fxreset
: > "$EF"
dprobe
[ "$DRC" = 3 ] && [ "$(sed -n 1p <<<"$DOUT")" = not-configured ] && [[ $DOUT == *"not set in the env this lane reads ($EF;"* ]] && [ "$(nreq)" = 0 ] \
  && ok || bad "D3 not configured: rc $DRC '$DOUT' requests $(nreq)"

fxreset
printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_TOKEN=$WTOK" > "$EF"
jq -nc --arg c "$HSUM" '{applied:[{filename:"0087_x.sql",checksum:$c,appliedAt:"2026-11-30T10:00:00Z",actor:"fixture-operator"}]}' > "$FX/status-body"
dprobe
grep -qxF "$BASE/api/internal/migrations/status" "$FX/urls.log" 2>/dev/null && grep -qxF "Authorization: Bearer $WTOK" "$FX/hdr.log" 2>/dev/null \
  && [ "$DOUT" = $'confirmed\nledger: 0087_x.sql applied at 2026-11-30T10:00:00Z by fixture-operator' ] \
  && ok || bad "D4 no read key keeps /status: rc $DRC '$DOUT' urls $(cat "$FX/urls.log" 2>/dev/null)"
[ "$(ntmp)" = "$TMP0" ] && ok || bad "D* dlp_probe left temp dirs: $(ntmp) vs $TMP0"

# ============================================================================
# S1-S3 — mmh_ledger_stage_lines (the Fly secret list)
# ============================================================================
HE="$T/hubenv"; mkdir -p "$HE"
printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_TOKEN=$WTOK" "MIGRATION_LEDGER_READ_TOKEN=$RTOK" > "$HE/$P.env"
OUT=$(mmh_ledger_stage_lines "$P" "$HE"); rc=$?
[ "$rc" = 0 ] && [ "$OUT" = "DATA_LANE_APP_BASE_project-6_OS=$BASE"$'\n'"MIGRATION_LEDGER_READ_TOKEN_project-6_OS=$RTOK" ] \
  && ok || bad "S1 the stage lines: rc $rc '$OUT'"
[[ $OUT == *MIGRATION_TOKEN* || $OUT == *"$WTOK"* ]] && bad "S1 MIGRATION_TOKEN is in the stage lines: '$OUT'" || ok

# S2 — the Fly-placed conductor: no <p>.env, the staged lines as process env.
fxreset
rm -f "$EF"
printf '%s' '{"applied":[{"filename":"0423_x.sql"}],"tenants":[]}' > "$FX/ledger-body"
SOUT=$( while IFS= read -r l; do export "${l?}"; done <<<"$OUT"
        mprobe 0423_x; printf '%s|%s' "$MMH_VERDICT" "$MMH_DETAIL" )
grep -qxF "$BASE/api/internal/migrations/ledger" "$FX/urls.log" 2>/dev/null && grep -qxF "Authorization: Bearer $RTOK" "$FX/hdr.log" 2>/dev/null \
  && [[ $SOUT == applied\|* ]] && ok || bad "S2 the Fly conductor did not read /ledger with the staged token: $SOUT $(cat "$FX/urls.log" 2>/dev/null)"

printf '%s\n' "DATA_LANE_APP_BASE=$BASE" "MIGRATION_TOKEN=$WTOK" > "$HE/$P.env"
OUT=$(mmh_ledger_stage_lines "$P" "$HE"); rc=$?
[ "$rc" = 2 ] && [ -z "$OUT" ] && ok || bad "S3 no read key: rc $rc '$OUT'"
printf '%s\n' "MIGRATION_LEDGER_READ_TOKEN=$RTOK" > "$HE/$P.env"
OUT=$(mmh_ledger_stage_lines "$P" "$HE"); rc=$?
[ "$rc" = 2 ] && [ -z "$OUT" ] && ok || bad "S3 no base: rc $rc '$OUT'"

# ============================================================================
# X1, V1
# ============================================================================
CODE=$(declare -f mmh_ledger_up mmh_ledger_resolve mmh_ledger_stage_lines 2>/dev/null)
if [ -n "$CODE" ]; then
  REQ=$(grep -E 'curl|wget|POST|-X |apply' <<<"$CODE" || true)
  [ -z "$REQ" ] && ok || bad "X1 the resolver functions hold request code: $REQ"
else
  bad "X1 the resolver functions are not defined"
fi
WRITE=$(grep -E -- '-X|POST|PUT|PATCH|DELETE' <<<"$(declare -f mmh_probe dlp_probe)" || true)
[ -z "$WRITE" ] && ok || bad "X1 a probe holds a write verb: $WRITE"
! grep -q "^-X" "$FX.opts.log" 2>/dev/null && ok || bad "X1 a probe sent -X: $(cat "$FX.opts.log")"
[ -s "$FX.all-urls.log" ] && ok || bad "V1 the fake curl saw no call at all"
ALL=$(grep -vE '^https?://[a-z0-9.-]+\.test(/|$)' "$FX.all-urls.log" || true)
[ -z "$ALL" ] && ok || bad "V1 a curl left the fixture hosts: $ALL"

echo "migration-ledger-read: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
