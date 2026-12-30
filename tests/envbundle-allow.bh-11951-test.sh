#!/bin/bash
# hub-load: the real bin/fly-envbundle.sh is the script under test, with a stub ssh; no lib holds its write step
# tests/envbundle-allow.bh-11951-test.sh — a builder's env bundle holds no fleet
# bearer, no PAT and only the listed project names (BH-11972, BH-11951.1; F17,
# F112, F231).
#
#   N1 the name table, on a live and on a cached extract: ship or drop.
#   N2 the statement forms: export, spaces, CRLF, quotes, a second word.
#   N3 one stderr line with the dropped names and no value; none with no drop.
#   N4 a shell that loads the shipped file runs nothing and learns no other name.
#   G1 no HARNESS_SECRET, CONSOLE_URL, GH_TOKEN or GH_TOKEN_INSTALLATION_ID line
#      in any mode, and no gh-token.sh call.
#   G2 an old cache file that holds them ships none of them.
#   G3 a marker line inside a project value moves nothing into the global half.
#   K1 the model keys: the project's own key, the shared key with one warn alert
#      per day, no other project's key, no provisioning key.
#   F1 no filter lib, or a filter that fails: FATAL and no bundle file.
#
# The REAL bin/fly-envbundle.sh runs on a scratch harness. ssh is a stub that
# runs the extractor here, or answers rc 255. 0 network calls.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/envbundle-allow.bh-11951-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
command -v jq >/dev/null || { echo "FAIL: jq is missing"; exit 1; }

P=fix-proj.2
SEC=tok-fixture-11972-bearer; PAT=ghp-fixture-11972-pat
H="$T/h"; BOX="$T/box"
mkdir -p "$H/bin/lib" "$H/env" "$H/logs" "$H/state" "$BOX/env" "$BOX/bin/lib" "$T/fake"
for s in bin/fly-envbundle.sh bin/jobs-client.sh; do
  scratch_install_closure "$s" "$H" >/dev/null || { echo "FAIL: the closure of $s does not install"; exit 1; }
done
scratch_install_closure bin/lib/env-path.sh "$BOX" >/dev/null || { echo "FAIL: env-path.sh does not install"; exit 1; }
[ -f "$DIR/bin/lib/envbundle-allow.sh" ] && ok || bad "bin/lib/envbundle-allow.sh is missing"
cat > "$H/bin/fleet-conf.sh" <<'STUB'
#!/bin/bash
case "$1" in --tailnet-ip) echo 192.0.2.10 ;; *) [ "${2:-}" = repo ] && echo example-org/fixture-repo ;; esac
STUB
# Every gh-token.sh call is recorded. It answers a PAT, as the box's ladder did.
printf '#!/bin/bash\necho "$*" >> "%s/gh.calls"\necho %s\n' "$T" "$PAT" | tee "$H/bin/gh-token.sh" > "$BOX/bin/gh-token.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts"\n' "$T" > "$H/bin/alert-line.sh"
# The owning box: the extractor runs on $BOX. SSH_RC = the box does not answer.
cat > "$T/fake/ssh" <<STUB
#!/bin/bash
[ "\${SSH_RC:-0}" = 0 ] || exit "\$SSH_RC"
s="\${!#}"; r=$BOX; exec env -i PATH="\$PATH" HARNESS="$BOX" HARNESS_ENV_DIR="$BOX/env" bash -c "\${s//\/root\/harness/\$r}"
STUB
chmod +x "$H/bin/"*.sh "$BOX/bin/"*.sh "$T/fake/ssh"
jq -nc '{fetched_at:1761400000,values:{}}' > "$H/state/settings-cache.json"

box_global() { # box_global [line]...
  { printf 'CLAUDE_CODE_OAUTH_TOKEN=tok-fixture-claude\nCONSOLE_URL=https://console.invalid\nHARNESS_SECRET=%s\nJOBS_URL=https://jobs.invalid\nRUNNER_EXECUTE=claude\nGH_TOKEN=%s\n' "$SEC" "$PAT"
    [ $# = 0 ] || printf '%s\n' "$@"; } > "$BOX/env/global.env"
  cp "$BOX/env/global.env" "$H/env/global.env"
}
# eb [third arg] [env assignments]... -> RC, ERR, the files in $OUT
OUT="$T/out"
eb() {
  local third="$1"; shift
  scratch_rm "$OUT"
  env -i PATH="$T/fake:/usr/bin:/bin" HOME="$T" HARNESS="$H" HARNESS_ENV_DIR="$H/env" LANE_GATE_NOW=1761400000 JOBS_URL= \
    ENVBUNDLE_HUB_CACHE=1 "$@" bash "$H/bin/fly-envbundle.sh" "$P" "$OUT" ${third:+"$third"} >"$T/o" 2>"$T/e"; RC=$?
  ERR=$(cat "$T/e"); cat "$T/o" "$T/e" >> "$T/all-output"
}
names() { sed -nE 's/^(export )?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/p' "$1" 2>/dev/null; }
has()   { names "$1" | grep -cx -- "$2"; }

# --- N1 ------------------------------------------------------------------------
SHIP="PROJECT_2_API_BASE PROJECT_2_APP_BASE KTHREE_INTERNAL_API_TOKEN INTERNAL_API_TOKEN BASE_BRANCH QA_TEST_EMAIL VERCEL_AUTOMATION_BYPASS_SECRET"
DROP="MIGRATION_TOKEN MIGRATION_LANE_DATABASE_URL MIGRATION_API_BASE DATA_LANE_X DATA_LANE_APP_BASE DEPLOY_HOOK DEPLOY_HOOK_URL
  OPENROUTER_PROVISIONING_KEY COMPOSIO_API_KEY ZZ_UNKNOWN QA_DATABASE_URL DATABASE_URL HARNESS_SECRET GH_TOKEN API_BASE_X XREPO_SLUG
  XINTERNAL_API_TOKEN INTERNAL_API_TOKEN_OLD XQA_A BOARD_TOKEN qa_lower PATH LD_PRELOAD BASH_ENV"
box_global
for n in $SHIP $DROP; do printf '%s=fixture-%s\n' "$n" "$n"; done > "$BOX/env/$P.env"
for mode in live cached; do
  if [ "$mode" = live ]; then eb --pool; else eb --pool SSH_RC=255; fi
  eq "N1 $mode rc" "$RC" 0
  [ "$mode" = live ] || { grep -q 'from hub cache' "$T/e" && ok || bad "N1 cached: the cache did not serve: $ERR"; }
  for n in $SHIP; do eq "N1 $mode ships $n" "$(grep -cx -- "$n=fixture-$n" "$OUT/$P.env" 2>/dev/null)" 1; done
  for n in $DROP; do eq "N1 $mode drops $n" "$(has "$OUT/$P.env" "$n")" 0; done
  eq "N1 $mode REPO_SLUG" "$(grep '^REPO_SLUG=' "$OUT/$P.env" 2>/dev/null)" REPO_SLUG=example-org/fixture-repo
  # --- N3
  eq "N3 $mode one line" "$(grep -c 'dropped' "$T/e")" 1
  L=$(grep dropped "$T/e")
  for n in MIGRATION_TOKEN ZZ_UNKNOWN QA_DATABASE_URL; do grep -qw -- "$n" <<<"$L" && ok || bad "N3 $mode: $n is not named in [$L]"; done
  for n in QA_TEST_EMAIL PROJECT_2_APP_BASE; do grep -qw -- "$n" <<<"$L" && bad "N3 $mode: $n ships and is named" || ok; done
  grep -q fixture- "$T/e" && bad "N3 $mode: a value is on stderr" || ok
done
printf 'QA_A=1\n\n# a note, don'"'"'t open a quote\n   # MIGRATION_TOKEN=fixture\nBASE_BRANCH=main\n' > "$BOX/env/$P.env"; eb --pool
eq "N3 nothing dropped: no line" "$ERR" ""; eq "N3 both ship" "$(paste -sd' ' "$OUT/$P.env")" "QA_A=1 BASE_BRANCH=main REPO_SLUG=example-org/fixture-repo"

# --- N2 ------------------------------------------------------------------------
# form <label> <want: the project half without REPO_SLUG, lines joined by "|"> <text>
form() {
  printf '%b' "$3" > "$BOX/env/$P.env"; eb --pool
  eq "N2 $1" "$RC:$(grep -v '^REPO_SLUG=example-org/' "$OUT/$P.env" 2>/dev/null | paste -sd'|')" "0:$2"
}
form "export"                 'QA_X=1'              'export QA_X=1\n'
form "export and tabs"        'QA_X=1'              '\texport \t QA_X=1\n'
form "leading spaces"         'QA_X=1'              '   QA_X=1\n'
form "CRLF"                   'QA_X=1|QA_Y="a b"'   'QA_X=1\r\nQA_Y="a b"\r\n'
form "no newline at the end"  'QA_X=1'              'QA_X=1'
form "double quotes"          'QA_X="a b"'          'QA_X="a b"\n'
form "single quotes"          "QA_X='a b'"          "QA_X='a b'\n"
form "an escaped quote"       'QA_X="a \" b"'       'QA_X="a \\" b"\n'
form "empty"                  'QA_X=|QA_Y=""'       'QA_X=\nQA_Y=""\n'
form "= and # in a value"     'QA_X=a=b#c'          'QA_X=a=b#c\n'
form "a trailing comment"     'QA_X=1'              "QA_X=1  # don't use MIGRATION_TOKEN=x\n"
form "a variable stays"       'QA_X=$HOME'          'QA_X=$HOME\n'
form "refused export"         ''                    'export MIGRATION_TOKEN=x\n'
form "refused, spaces"        ''                    '  MIGRATION_TOKEN=x\n'
form "refused, CRLF"          ''                    'MIGRATION_TOKEN=x\r\n'
form "refused multi-line"     'QA_Y=2'              'MIGRATION_TOKEN="fixture\nQA_IN=1\nb"\nQA_Y=2\n'
form "allowed multi-line"     'QA_Y=2'              "QA_X='a\nQA_IN=1\nMIGRATION_TOKEN=b'\nQA_Y=2\n"
form "a close opens again"    'QA_Y=2'              'ZZ="a\n" ZY="\nQA_IN=1\n"\nQA_Y=2\n'
form "a quote never closed"   'QA_X=1'              'QA_X=1\nZZ="a\nQA_IN=1\nMIGRATION_TOKEN=b\n'
form "an ANSI-C quote"        'QA_Y=2'              "ZZ=\$'a\\\\'\nQA_IN=1\n'\nQA_Y=2\n"
form "a continued line"       'QA_Y=2'              'QA_X=a\\\nQA_IN=1\nQA_Y=2\n'
form "a second assignment"    ''                    'QA_X=1 MIGRATION_TOKEN=y\n'
form "a command after"        ''                    'QA_X= id\n'
form "a second word"          ''                    'QA_X="a" b\n'
form "glued quotes"           ''                    'QA_X="a"b"c d"\n'
form "a separator"            ''                    'QA_X=1;id\nQA_Y=1&id\nQA_Z=1|id\nQA_W=1>f\nQA_V=<(id)\nQA_U=(a b)\n'
form "a substitution"         ''                    'QA_X=$(id)\nQA_Y="$(id)"\nQA_Z=`id`\nQA_W="`id`"\n'
form "no plain assignment"    ''                    'QA_X+=1\nexport QA_X\n. /etc/profile\nunset QA_X\nQA-X=1\nexport -n QA_X=1\n'
form "a here document"        'QA_Y=2'              'cat <<QA_E\nx\nQA_E\nQA_Y=2\n'
printf 'QA_X=1\nMIIfixtureKEYbody/line==\nfixtureLowerCaseBody==\n' > "$BOX/env/$P.env"; eb --pool
grep -qi 'fixture' "$T/e" && bad "N2 a bare key body is printed as a name: $ERR" || ok
grep -q '(unnamed)' "$T/e" && ok || bad "N2 a statement with no name is not counted: [$ERR]"

# --- N4 ------------------------------------------------------------------------
printf 'QA_X=$(touch %s/ran)\nQA_Y=`touch %s/ran`\nQA_Z=1; touch %s/ran\nQA_A=1 MIGRATION_TOKEN=fixture\nQA_B=2\n' "$T" "$T" "$T" > "$BOX/env/$P.env"; eb --pool
eq "N4 a shell that loads the file" "$(env -i bash -c 'set -a; . "$1"; printf "%s|%s" "${QA_B:-}" "${MIGRATION_TOKEN:-}"' _ "$OUT/$P.env" 2>&1)" "2|"
[ ! -e "$T/ran" ] && ok || bad "N4 a value ran a command"

# --- G1 ------------------------------------------------------------------------
printf 'QA_X=1\n' > "$BOX/env/$P.env"; cp "$BOX/env/$P.env" "$H/env/"
rm -f "$T/gh.calls"
for mode in "" --pool --hub-global cached; do
  if [ "$mode" = cached ]; then eb --pool SSH_RC=255; else eb "$mode"; fi
  m=${mode:-dispatch}; eq "G1 $m rc" "$RC" 0
  for n in HARNESS_SECRET CONSOLE_URL GH_TOKEN GH_TOKEN_INSTALLATION_ID; do eq "G1 $m: $n lines" "$(has "$OUT/global.env" "$n")" 0; done
  eq "G1 $m: the bearer and the PAT" "$(cat "$OUT"/* | grep -cF -e "$SEC" -e "$PAT")" 0
  for n in CLAUDE_CODE_OAUTH_TOKEN JOBS_URL RUNNER_EXECUTE; do eq "G1 $m keeps $n" "$(has "$OUT/global.env" "$n")" 1; done
  eq "G1 $m file modes" "$(stat -c %a "$OUT/global.env" "$OUT/$P.env" 2>/dev/null | paste -sd' ')" "600 600"
done
eq "G1 gh-token.sh calls" "$(cat "$T/gh.calls" 2>/dev/null)" ""

# --- G2, G3 -----------------------------------------------------------------------
CF="$H/state/bundle-cache/$P.raw"
[ -s "$CF" ] && ok || bad "G2 the live run wrote no cache"
printf '===GLOBAL===\nCLAUDE_CODE_OAUTH_TOKEN=tok-fixture-claude\nCONSOLE_URL=https://console.invalid\nHARNESS_SECRET=%s\n  export HARNESS_SECRET=%s\nGH_TOKEN=%s\nGH_TOKEN_INSTALLATION_ID=77\n===PROJECT===\nMIGRATION_TOKEN=fixture-m\nQA_X=1\n' "$SEC" "$SEC" "$PAT" > "$CF"
eb --pool SSH_RC=255; eq "G2 rc" "$RC" 0
eq "G2 the global half" "$(cat "$OUT/global.env" 2>/dev/null)" CLAUDE_CODE_OAUTH_TOKEN=tok-fixture-claude
eq "G2 the project half" "$(paste -sd' ' "$OUT/$P.env" 2>/dev/null)" "QA_X=1 REPO_SLUG=example-org/fixture-repo"
printf 'ZZ="a\n===GLOBAL===\nMOVED_G=1\nRUNNER_MOVED=1\n===PROJECT===\nQA_IN=1\n"\nQA_X=1\n' > "$BOX/env/$P.env"; eb --pool
eq "G3 nothing moves to the global half" "$(grep -c MOVED "$OUT/global.env" 2>/dev/null)" 0
eq "G3 the project half" "$(paste -sd' ' "$OUT/$P.env" 2>/dev/null)" "QA_X=1 REPO_SLUG=example-org/fixture-repo"
printf 'QA_X=1\n' > "$BOX/env/$P.env"

# --- K1 ------------------------------------------------------------------------
alerts() { [ -f "$T/alerts" ] && grep -c . "$T/alerts" || echo 0; }
keys() { grep -E '_KEY' "$OUT/global.env" 2>/dev/null | sort | paste -sd' '; }
rm -rf "$T/alerts" "$H/state/builder-token"
box_global OPENROUTER_API_KEY=fixture-or OPENROUTER_API_KEY_FIX_PROJ_2=fixture-or-own OPENROUTER_API_KEY_OTHER=fixture-or-other \
  OPENROUTER_PROVISIONING_KEY=fixture-prov OPENROUTER_FALLBACK=on FIREWORKS_API_KEY_FIX_PROJ_2=fixture-fw-own FIREWORKS_BASE_URL=https://fw.invalid
for mode in --pool --hub-global; do
  eb "$mode"
  eq "K1 $mode own keys" "$(keys)" "FIREWORKS_API_KEY=fixture-fw-own OPENROUTER_API_KEY=fixture-or-own"
  eq "K1 $mode the other settings stay" "$(grep -cxE 'OPENROUTER_FALLBACK=on|FIREWORKS_BASE_URL=https://fw.invalid' "$OUT/global.env" 2>/dev/null)" 2
done
eq "K1 own keys: no alert" "$(alerts)" 0
box_global OPENROUTER_API_KEY=fixture-or OPENROUTER_API_KEY_FIX_PROJ_2= OPENROUTER_API_KEY_OTHER=fixture-or-other FIREWORKS_API_KEY=fixture-fw
eb --pool; eq "K1 shared keys" "$RC:$(keys)" "0:FIREWORKS_API_KEY=fixture-fw OPENROUTER_API_KEY=fixture-or"
eb --pool; eq "K1 shared keys, two runs: one alert" "$(alerts)" 1
grep -q -- '--severity warn' "$T/alerts" 2>/dev/null && grep -q "$P" "$T/alerts" && grep -q OPENROUTER_API_KEY_FIX_PROJ_2 "$T/alerts" && ok || bad "K1 the alert: $(cat "$T/alerts" 2>/dev/null)"
grep -q fixture-or "$T/alerts" 2>/dev/null && bad "K1 the alert holds a key" || ok
box_global OPENROUTER_API_KEY_OTHER=fixture-or-other; eb --pool; eq "K1 only another project's key" "$RC:$(keys)" "0:"
box_global

# --- F1 ------------------------------------------------------------------------
LIB="$H/bin/lib/envbundle-allow.sh"
dead() { eb --pool; eq "F1 $1 rc" "$RC" 1; grep -q 'FATAL:' <<<"$ERR" && ok || bad "F1 $1: no FATAL: $ERR"; eq "F1 $1: files" "$(cat "$OUT"/*.env "$OUT"/.project* 2>/dev/null)" ""; }
mv "$LIB" "$T/lib.keep" 2>/dev/null; dead "no lib"
echo 'envbundle_allow() { cp "$1" "$2"; return 1; }' > "$LIB"; dead "the filter fails"
mv "$T/lib.keep" "$LIB" 2>/dev/null

grep -qF -e "$SEC" -e "$PAT" -e fixture-or -e fixture-m "$T/all-output" && bad "a fixture value is on stdout or stderr" || ok
echo "envbundle-allow: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
