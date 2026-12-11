#!/bin/bash
# tests/triage-gate-video.bh-10112-test.sh — BH-10112 T9: the buildable gate
# reads the board's videoCheck from the ticket it already fetched.
#
#   V1  processing (any case) -> BLOCKED video-processing, also under --buildable-strict
#   V2  problem -> not a video block: the same answer as the ticket with no field
#   V3  needs_confirmation -> buildable with no row and with row 0; BLOCKED
#       video-needs-confirmation with settings row video.needs_confirmation_blocks.<project> = 1
#       or with VIDEO_NEEDS_CONFIRMATION_BLOCKS=1 in the project env file
#   V4  confirmed / none / null / absent -> byte-identical to the no-field ticket
#   V5  bin/triage-signal.py: a problem videoCheck moves the digest; none, null
#       and an absent field give the same digest
#
# Drives the REAL bin/triage-gate.sh CLI and bin/board-fetch.sh against a
# scratch HARNESS with a curl stub. No network, no clock.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/triage-gate-video.bh-10112-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got [$2], want [$3]"; fi; }
command -v jq >/dev/null 2>&1 || { echo "triage-gate-video: jq missing" >&2; exit 1; }

mkdir -p "$T/bin" "$T/env" "$T/state" "$T/logs" "$T/flags" "$T/fixture"
scratch_install_closure bin/triage-gate.sh "$T" >/dev/null || { echo "closure install failed" >&2; exit 1; }
scratch_install_closure bin/board-fetch.sh "$T" >/dev/null || { echo "closure install failed" >&2; exit 1; }
[ -f "$T/bin/lib/video-context.sh" ] || scratch_install_closure bin/lib/video-context.sh "$T" >/dev/null
chmod +x "$T/bin/triage-gate.sh" "$T/bin/board-fetch.sh"

cat > "$T/bin/fleet-conf.sh" <<'EOC'
#!/bin/bash
case "${2:-}" in repo) echo "" ;; *) echo "/api/board" ;; esac
EOC
chmod +x "$T/bin/fleet-conf.sh"

# A stub jobs client: setting_get reads $T/settings.tsv (rc 2 = no row).
cat > "$T/bin/jobs-client.sh" <<EOC
setting_get() { local v; v=\$(awk -F'\t' -v k="\$1" '\$1 == k { print \$2 }' "$T/settings.tsv" 2>/dev/null | tail -1); [ -n "\$v" ] || return 2; printf '%s' "\$v"; }
job_ledger_get() { return 2; }
EOC
: > "$T/settings.tsv"

envfile() { # envfile [extra line]
  printf 'XOS_API_BASE=https://board.example\nXOS_INTERNAL_API_TOKEN=tok-fixture-1\n%s\n' "${1:-}" > "$T/env/x-os.env"
}
envfile

cat > "$T/bin/curl" <<EOC
#!/bin/bash
OUT=""; FMT=""; URL=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) shift; OUT="\${1:-}" ;;
    -w) shift; FMT="\${1:-}" ;;
    -H|-m) shift ;;
    -*) : ;;
    *) URL="\$1" ;;
  esac
  shift || true
done
BODY="no route"; HTTP=404
case "\$URL" in
  */tickets/*) F="$T/fixture/ticket-\${URL##*/tickets/}.json"; [ -f "\$F" ] && { HTTP=200; BODY=\$(cat "\$F"); } ;;
esac
if [ -n "\$OUT" ]; then printf '%s' "\$BODY" > "\$OUT"; else printf '%s' "\$BODY"; fi
printf '%s' "\$FMT" | sed "s/%{http_code}/\$HTTP/g"
EOC
chmod +x "$T/bin/curl"
export HARNESS="$T" PATH="$T/bin:$PATH"

# serve <id> [jq mutation] — a ready, team-side ticket with one client comment.
serve() {
  jq -nc --arg id "$1" '{id:$id, title:"Fixture video ticket", status:"todo", waitingOn:"team",
    triageVerdict:"ready", comments:[{id:"c1", body:"Here is my walk-through.",
    author:{name:"Client Fixture", userId:"u-fixture"}, createdAt:"2026-11-01T00:00:00Z"}]}' \
    | jq -c "${2:-.}" > "$T/fixture/ticket-$1.json"
}
gate() { bash "$T/bin/triage-gate.sh" x-os "${2:---buildable}" "$1" 2>/dev/null; }

serve base
BASE_OUT=$(gate base)
eq "baseline no-field ticket is buildable" "$BASE_OUT" "OK"

# V1
serve proc '.videoCheck = "processing"'
eq "V1 processing blocks" "$(gate proc)" "BLOCKED video-processing"
serve procu '.videoCheck = "PROCESSING"'
eq "V1 PROCESSING blocks" "$(gate procu)" "BLOCKED video-processing"
serve procw '{ticket: (. + {videoCheck: "processing"})}'
eq "V1 processing under .ticket blocks" "$(gate procw)" "BLOCKED video-processing"
eq "V1 strict processing blocks" "$(gate proc --buildable-strict)" "BLOCKED video-processing"

# V2
serve prob '.videoCheck = "problem" | .videos = [{id:"v1", status:"problem", statusReason:"transcript failed"}]'
out=$(gate prob)
eq "V2 problem gives the no-field answer" "$out" "$BASE_OUT"
case "$out" in *video*) bad "V2 problem must not be a video block: $out" ;; *) ok ;; esac

# V3
serve nc '.videoCheck = "needs_confirmation"'
eq "V3 needs_confirmation, no row -> buildable" "$(gate nc)" "OK"
printf 'video.needs_confirmation_blocks.x-os\t0\n' > "$T/settings.tsv"
eq "V3 needs_confirmation, row 0 -> buildable" "$(gate nc)" "OK"
printf 'video.needs_confirmation_blocks.x-os\t1\n' > "$T/settings.tsv"
eq "V3 needs_confirmation, row 1 -> blocked" "$(gate nc)" "BLOCKED video-needs-confirmation"
eq "V3 row 1 does not touch a no-field ticket" "$(gate base)" "$BASE_OUT"
printf 'video.needs_confirmation_blocks.other-os\t1\n' > "$T/settings.tsv"
eq "V3 another project's row does not block" "$(gate nc)" "OK"
: > "$T/settings.tsv"
envfile 'VIDEO_NEEDS_CONFIRMATION_BLOCKS=1'
eq "V3 env override 1 -> blocked" "$(gate nc)" "BLOCKED video-needs-confirmation"
envfile

# V4
for v in confirmed none; do
  serve "v4$v" ".videoCheck = \"$v\""
  eq "V4 $v is today's answer" "$(gate "v4$v")" "$BASE_OUT"
done
serve v4null '.videoCheck = null'
eq "V4 null is today's answer" "$(gate v4null)" "$BASE_OUT"
# A blocked waitingOn still wins over a buildable video state.
serve v4client '.videoCheck = "problem" | .waitingOn = "client"'
eq "V4 waitingOn=client still blocks" "$(gate v4client)" "BLOCKED waitingOn=client"

# V5 — the signal digest.
SIG="$DIR/bin/triage-signal.py"
dig() { jq -c "$1" <<<'{"title":"t","status":"todo","comments":[{"id":"c1","body":"hi","author":{"name":"Client Fixture"}}]}' \
  | SELF_ACTORS="" SELF_IDENTITIES="" python3 "$SIG" --kind inapp; }
d_abs=$(dig '.'); d_none=$(dig '.videoCheck = "none"'); d_null=$(dig '.videoCheck = null')
d_prob=$(dig '.videoCheck = "problem" | .videos = [{status:"problem", statusReason:"stills failed"}]')
d_prob2=$(dig '.videoCheck = "problem" | .videos = [{status:"problem", statusReason:"transcript failed"}]')
d_proc=$(dig '.videoCheck = "processing"')
[[ "$d_abs" =~ ^[0-9a-f]{16}$ ]] && ok || bad "V5 digest shape: $d_abs"
eq "V5 none == absent" "$d_none" "$d_abs"
eq "V5 null == absent" "$d_null" "$d_abs"
[ "$d_prob" != "$d_abs" ] && ok || bad "V5 problem must move the digest"
[ "$d_prob" != "$d_proc" ] && ok || bad "V5 problem and processing must differ"
[ "$d_prob" != "$d_prob2" ] && ok || bad "V5 the problem reason is in the digest"

echo "triage-gate-video: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
