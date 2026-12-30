#!/bin/bash
# tests/board-fetch-attachments.bh-10112-test.sh — bin/board-fetch.sh keeps a
# comment's attachment metadata (name, type, id, url) and drops its heavy bytes,
# so a video attached in a comment is seen (BH-10112 T1).
#   A1 a comment with an attachment keeps name, type, id, url
#   A2 the base64 data and the thumbnail are gone
#   A3 a comment with no attachments gets no attachments key
#   A4 the fileName / mimeType / pathname spellings map to name / type / url
# Drives the real CLI with a stub curl. No network.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/board-fetch-attachments.bh-10112-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }

mkdir -p "$T/stub" "$T/logs"
cat > "$T/answer.json" <<'EOF'
{"ticket": {"id": "t-fixture-1", "title": "fixture"},
 "comments": [
  {"author": {"name": "Client Fixture"}, "body": "walk-through attached", "createdAt": "2026-11-25T10:00:00Z",
   "attachments": [{"name": "walk.mp4", "type": "video/mp4", "id": "a1", "url": "https://x.example/a1", "data": "AAAA", "thumbnail": "BBBB"}]},
  {"author": {"name": "Client Fixture"}, "body": "no file here", "createdAt": "2026-11-25T11:00:00Z"},
  {"author": {"name": "Client Fixture"}, "body": "second file", "createdAt": "2026-11-25T12:00:00Z",
   "attachments": [{"fileName": "walk.MOV", "mimeType": "video/quicktime", "id": "a2", "pathname": "/files/a2", "data": "CCCC"}]}
 ]}
EOF
cat > "$T/stub/curl" <<EOF
#!/bin/bash
OUT=""; FMT=""
while [ \$# -gt 0 ]; do
  case "\$1" in -o) shift; OUT="\$1" ;; -w) shift; FMT="\$1" ;; -H|-m) shift ;; esac
  shift
done
cat "$T/answer.json" > "\$OUT"
printf '%s' "\${FMT//%\{http_code\}/200}"
EOF
chmod +x "$T/stub/curl"

# TEST-CHANGE: BH-11972, a fetch with no token at all makes no call.
out=$(PATH="$T/stub:$PATH" HARNESS="$T" INTERNAL_TOKEN=tok-fixture bash "$DIR/bin/board-fetch.sh" "https://board.example/api/board/tickets/t-fixture-1")
c0=$(jq -c '.comments[0].attachments' <<<"$out")
eq "A1 name"  "$(jq -r '.[0].name' <<<"$c0")" "walk.mp4"
eq "A1 type"  "$(jq -r '.[0].type' <<<"$c0")" "video/mp4"
eq "A1 id"    "$(jq -r '.[0].id'   <<<"$c0")" "a1"
eq "A1 url"   "$(jq -r '.[0].url'  <<<"$c0")" "https://x.example/a1"
eq "A2 no data"      "$(jq -r '.[0] | has("data")'      <<<"$c0")" "false"
eq "A2 no thumbnail" "$(jq -r '.[0] | has("thumbnail")' <<<"$c0")" "false"
eq "A3 no key on a comment with none" "$(jq -r '.comments[1] | has("attachments")' <<<"$out")" "false"
eq "A4 fileName->name"  "$(jq -r '.comments[2].attachments[0].name' <<<"$out")" "walk.MOV"
eq "A4 mimeType->type"  "$(jq -r '.comments[2].attachments[0].type' <<<"$out")" "video/quicktime"
eq "A4 pathname->url"   "$(jq -r '.comments[2].attachments[0].url'  <<<"$out")" "/files/a2"
eq "A4 no data"         "$(jq -r '.comments[2].attachments[0] | has("data")' <<<"$out")" "false"

echo "board-fetch-attachments: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
