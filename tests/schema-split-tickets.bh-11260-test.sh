#!/bin/bash
# tests/schema-split-tickets.bh-11260-test.sh — bin/schema-split-tickets.sh,
# the operator tool that files one "Split or generate <path>" ticket per
# project with a hot schema file (BH-11260, slice C3 of BH-9925).
#
# A scratch harness tree carries the tool, the real bin/lib/tracker.sh,
# bin/lib/ticket-ref.sh and bin/lib/gh-rest.sh, the real rows of
# catalog/schema-split-tickets.d/, with the real ticket body
# catalog/schema-split-tickets.d/ticket-body.md.
# The tracker seam is faked: bin/lib/tracker/github-issues.sh in the scratch
# tree is a local adapter (search reads $T/trk/<owner>_<repo>.search or fails
# with the rc in .rc; create logs and answers a ticket; read answers it back).
# No call leaves the box. Other stubs:
#   gh                 on PATH. `gh api -i` answers repos/<slug> (default branch
#                      main) and contents/<path>?ref=main (200, or 404 with
#                      fx/<slug>/split, or 403 with fx/<slug>/403).
#   bin/fleet-conf.sh  <project> repo|board_prefix from $T/fleet.tsv
#   bin/alert-line.sh  appends to $HARNESS/logs/ALERTS.log
#
#   s1 no match: 4 FILED, bodies hold the counts and the merge-window line,
#      no ai-build label, and no lane text (no client-questions:begin, no <!--,
#      no /root/harness, no ALERTS.log, no PLAN_BLOCKED)
#   s2 an open match: SKIP, no create     s3 a closed match: SKIP, no create
#   s4 a longer title that holds the path: filed
#   s5 --all reads only the 4 rows (no project-3, no project-6)
#   s6 search rc 75: UNREADABLE, rc 1, no create
#   s7 the path is gone (404): ALREADY_SPLIT, no search, no create
#   s8 --dry-run: DRYRUN lines, no create
#   s9 a template with a <!-- --> marker line: FAILED, rc 1, no create
#   s10 ticket-body.md in the rows dir is not a row: --all reads 4 rows
#   s11 no tracker context: UNREADABLE, no create; a 403 on the path: UNREADABLE
#   s12 the tool does not name prompts/ (the body is not a lane prompt)
# Run: HARNESS_TEST_SANDBOX=1 bash tests/schema-split-tickets.bh-11260-test.sh
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/scratch.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

TOOL_SRC="$DIR/bin/schema-split-tickets.sh"
TPL_SRC="$DIR/catalog/schema-split-tickets.d/ticket-body.md"
for f in "$TOOL_SRC" "$TPL_SRC"; do [ -f "$f" ] && ok || bad "missing $f"; done
[ "$FAIL" -eq 0 ] || { echo "schema-split-tickets: $PASS passed, $FAIL failed"; exit 1; }

H="$T/h"
mkdir -p "$H/bin/lib/tracker" "$H/catalog" "$H/logs" "$T/stub" "$T/fx" "$T/trk" "$T/tmp"
cp "$TOOL_SRC" "$H/bin/"
# scratch-closure-allow: bin/lib/tracker/github-issues.sh is replaced by a local fake adapter (the tracker seam), and the closure would bring the real adapters and jobs client that call out
for l in tracker.sh ticket-ref.sh gh-rest.sh; do cp "$DIR/bin/lib/$l" "$H/bin/lib/"; done
cp -r "$DIR/catalog/schema-split-tickets.d" "$H/catalog/"
TPL="$H/catalog/schema-split-tickets.d/ticket-body.md"
cat > "$H/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "${2:-}" in
  repo) awk -v p="${1:-}" '$1 == p { print $2; f=1 } END { exit !f }' "$STUB_DIR/fleet.tsv" ;;
  board_prefix) awk -v p="${1:-}" '$1 == p && $3 != "" { print $3; f=1 } END { exit !f }' "$STUB_DIR/fleet.tsv" ;;
  *) exit 1 ;;
esac
SH
cat > "$H/bin/alert-line.sh" <<'SH'
#!/bin/bash
mkdir -p "$HARNESS/logs"; printf 'ALERT %s\n' "$*" >> "$HARNESS/logs/ALERTS.log"
SH
# The fake tracker adapter: the github-issues seam, local, no network.
cat > "$H/bin/lib/tracker/github-issues.sh" <<'SH'
trk_gh_search() {
  local f="$STUB_DIR/trk/${TRK_SLUG//\//_}"
  printf 'search %s %s\n' "$TRK_SLUG" "$TRK_SEARCH_Q" >> "$STUB_DIR/trk.log"
  [ -f "$f.rc" ] && return "$(cat "$f.rc")"
  if [ -f "$f.search" ]; then cat "$f.search"; else echo '[]'; fi
}
trk_gh_create_ticket() {
  _trk_logw "create $TRK_SLUG $TRK_CREATE_TITLE"
  _trk_dry && return 0
  printf 'create %s|%s|labels=%s\n' "$TRK_SLUG" "$TRK_CREATE_TITLE" "${TRK_CREATE_LABELS//$'\n'/,}" >> "$STUB_DIR/trk.log"
  cp "$TRK_CREATE_BODY" "$STUB_DIR/body-${TRK_SLUG//\//_}.md"
  printf '{"id":"41","key":"#41","url":"https://github.com/%s/issues/41","relationErrors":[]}\n' "$TRK_SLUG"
}
trk_gh_read() {
  printf '{"id":"%s","key":"#%s","title":"t","state":"open","url":"https://github.com/%s/issues/%s"}\n' "$1" "$1" "$TRK_SLUG" "$1"
}
SH
cat > "$T/stub/gh" <<'SH'
#!/bin/bash
echo "gh $*" >> "$STUB_DIR/gh.log"
[ "${1:-} ${2:-}" = "api -i" ] || exit 1
path=""
for a in "$@"; do case "$a" in repos/*) path="$a" ;; esac; done
answer() { printf 'HTTP/2.0 %s X\r\nContent-Type: application/json\r\n\r\n%s\n' "$1" "$2"; }
slug=$(cut -d/ -f2-3 <<<"$path"); slug="${slug%%\?*}"
fx="$STUB_DIR/fx/$slug"
case "$path" in
  repos/*/*/contents/*)
    [ -f "$fx/403" ] && { answer 403 '{"message":"API rate limit exceeded"}'; exit 1; }
    [ -f "$fx/split" ] && { answer 404 '{"message":"Not Found"}'; exit 1; }
    answer 200 '{"type":"file","name":"schema.prisma"}' ;;
  repos/*/*) answer 200 '{"default_branch":"main"}' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$T/stub/gh" "$H/bin/fleet-conf.sh" "$H/bin/alert-line.sh" "$H/bin/schema-split-tickets.sh"
cat > "$T/fleet.tsv" <<'EOF'
project-4 example-org/project-4 -
project-2 example-org/project-2 -
project-1 example-org/project-1 -
project-5 example-org/project-5 -
project-3 example-org/project-3 -
project-6-os example-org/project-6 -
EOF
export STUB_DIR="$T" PATH="$T/stub:$PATH" HARNESS="$H" TMPDIR="$T/tmp"
unset JOBS_URL HARNESS_SECRET TRK_DRY
SST() { bash "$H/bin/schema-split-tickets.sh" "$@"; }
reset() { : > "$T/gh.log"; : > "$T/trk.log"; : > "$H/logs/ALERTS.log"; rm -f "$T"/trk/* "$T"/body-*.md; rm -rf "$T/fx"; mkdir -p "$T/fx"; }
creates() { grep -c '^create ' "$T/trk.log"; }
reset

# ── s1 / s5: --all, no match anywhere ───────────────────────────────────────
out=$(SST --all 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok || bad "s1 rc=$rc: $out"
[ "$(grep -c ' FILED https://' <<<"$out")" -eq 4 ] && ok || bad "s1 want 4 FILED lines: $out"
[ "$(awk '{print $1}' <<<"$out" | tr '\n' ' ')" = "project-4 project-1 project-2 project-5 " ] \
  && ok || bad "s5 --all projects: $(awk '{print $1}' <<<"$out" | tr '\n' ' ')"
grep -q '^project-4 FILED https://github.com/example-org/project-4/issues/41$' <<<"$out" && ok || bad "s1 FILED line does not carry the returned URL"
[ "$(creates)" -eq 4 ] && ok || bad "s1 want 4 creates, got $(creates)"
grep -qE 'project-3|project-6' "$T/trk.log" "$T/gh.log" && bad "s5 --all touched project-3 or project-6" || ok
for pair in project-4:376 project-2:320 project-1:254 project-5:173; do
  f="$T/body-example-org_${pair%%:*}.md"
  grep -q "${pair##*:} models" "$f" 2>/dev/null && ok || bad "s1 body of ${pair%%:*} lacks '${pair##*:} models'"
  grep -q 'merges when few pull requests are open' "$f" 2>/dev/null && ok || bad "s1 body of ${pair%%:*} lacks the merge-window line"
  grep -q 'prisma migrate diff --exit-code' "$f" 2>/dev/null && ok || bad "s1 body of ${pair%%:*} lacks the migrate-diff check"
  grep -q '{{' "$f" 2>/dev/null && bad "s1 body of ${pair%%:*} has an unfilled placeholder" || ok
done
for f in "$T"/body-*.md; do
  for bad_text in 'client-questions:begin' '<!--' '/root/harness' 'ALERTS.log' 'PLAN_BLOCKED'; do
    grep -qF -- "$bad_text" "$f" && bad "s1 $(basename "$f") holds lane text '$bad_text'" || ok
  done
done
[ "$(ls "$T"/body-*.md 2>/dev/null | wc -l)" -eq 4 ] && ok || bad "s1 want 4 bodies on the tracker"
grep -q 'misc.prisma holds 86' "$T/body-example-org_project-5.md" && ok || bad "s1 project-5 body does not name misc.prisma and 86"
grep -q '^create example-org/project-4|Split or generate prisma/schema.prisma|' "$T/trk.log" && ok || bad "s1 project-4 title: $(grep project-4 "$T/trk.log")"
grep -q '^create example-org/project-5|Split or generate prisma/schema/misc.prisma|' "$T/trk.log" && ok || bad "s1 project-5 title"
grep '^create ' "$T/trk.log" | grep -v 'labels=$' && bad "s1 a ticket got a label (the split is started by a person)" || ok
grep -q '^search example-org/project-4 Split or generate prisma/schema.prisma$' "$T/trk.log" && ok || bad "s1 the search was not by title"
grep -E '^gh api -i -X (POST|PUT|PATCH)' "$T/gh.log" && bad "s1 a GitHub write outside the tracker seam" || ok

# ── s2 / s3: an open or a closed match is a SKIP ────────────────────────────
reset
echo '[{"id":"9","key":"#9","title":"Split or generate prisma/schema.prisma","state":"open","url":"https://x/9"}]' > "$T/trk/example-org_project-4.search"
echo '[{"id":"8","key":"#8","title":"split or generate prisma/schema.prisma","state":"closed","url":"https://x/8"}]' > "$T/trk/example-org_project-1.search"
out=$(SST project-4 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q '^project-4 SKIP https://x/9$' <<<"$out" && ok || bad "s2 open match: rc=$rc $out"
out=$(SST project-1 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q '^project-1 SKIP https://x/8$' <<<"$out" && ok || bad "s3 closed match: rc=$rc $out"
[ "$(creates)" -eq 0 ] && ok || bad "s2/s3 a create ran"

# ── s4: a longer title that holds the path is not a match ───────────────────
reset
echo '[{"id":"7","key":"#7","title":"Split or generate prisma/schema.prisma.bak","state":"open","url":"https://x/7"}]' > "$T/trk/example-org_project-2.search"
out=$(SST project-2 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q '^project-2 FILED ' <<<"$out" && ok || bad "s4 near miss: rc=$rc $out"
[ "$(creates)" -eq 1 ] && ok || bad "s4 want 1 create"

# ── s6: the search cannot be read ───────────────────────────────────────────
reset
echo 75 > "$T/trk/example-org_project-5.rc"
out=$(SST project-5 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok || bad "s6 rc=$rc, want 1: $out"
grep -q '^project-5 UNREADABLE' <<<"$out" && ok || bad "s6 no UNREADABLE line: $out"
[ "$(creates)" -eq 0 ] && ok || bad "s6 a create ran after an unreadable search"
[ "$(grep -c project-5 "$H/logs/ALERTS.log")" -eq 1 ] && ok || bad "s6 want one ALERTS line"
# --all goes on past one project and still says rc 1
out=$(SST --all 2>&1); rc=$?
[ "$rc" -eq 1 ] && [ "$(grep -c ' FILED ' <<<"$out")" -eq 3 ] && ok || bad "s6 --all with one unreadable: rc=$rc $out"

# ── s7: the path is gone on the default branch ──────────────────────────────
reset
mkdir -p "$T/fx/example-org/project-1"; touch "$T/fx/example-org/project-1/split"
out=$(SST project-1 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q '^project-1 ALREADY_SPLIT' <<<"$out" && ok || bad "s7 rc=$rc $out"
[ -s "$T/trk.log" ] && bad "s7 the tracker was asked" || ok

# ── s8: --dry-run ───────────────────────────────────────────────────────────
reset
out=$(SST --dry-run --all 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok || bad "s8 rc=$rc: $out"
[ "$(grep -c '^[a-z-]* DRYRUN ' <<<"$out")" -eq 4 ] && ok || bad "s8 want 4 DRYRUN lines: $out"
[ "$(creates)" -eq 0 ] && ok || bad "s8 a real create ran in a dry run"
ls "$T"/body-*.md >/dev/null 2>&1 && bad "s8 a body was sent" || ok

# ── s9: a marker in the template fails closed ───────────────────────────────
reset
cp "$TPL" "$T/tpl.keep"
printf '<!-- x -->\n' >> "$TPL"
out=$(SST project-4 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok || bad "s9 marker: rc=$rc, want 1: $out"
[ "$(grep -c '^project-4 FAILED body holds an HTML comment marker$' <<<"$out")" -eq 1 ] && ok || bad "s9 want one FAILED marker line: $out"
[ "$(creates)" -eq 0 ] && ok || bad "s9 a create ran with a marker in the body"
ls "$T"/body-*.md >/dev/null 2>&1 && bad "s9 a body with a marker was sent" || ok
# a marker mid-line fails closed too
cp "$T/tpl.keep" "$TPL"; sed -i '1s/$/ <!-- y -->/' "$TPL"
out=$(SST project-4 2>&1); rc=$?
[ "$rc" -eq 1 ] && [ "$(creates)" -eq 0 ] && ok || bad "s9 mid-line marker: rc=$rc $out"
# a near miss: a lone '<' is not a marker
cp "$T/tpl.keep" "$TPL"; printf 'Each area file holds < 26 models.\n' >> "$TPL"
out=$(SST project-4 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q '^project-4 FILED ' <<<"$out" && ok || bad "s9 near miss '<' was refused: rc=$rc $out"
cp "$T/tpl.keep" "$TPL"

# ── s10: ticket-body.md is in the rows dir but is not a row ─────────────────
reset
[ -f "$H/catalog/schema-split-tickets.d/ticket-body.md" ] && ok || bad "s10 ticket-body.md is not in the scratch rows dir"
out=$(SST --dry-run --all 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok || bad "s10 --all with ticket-body.md beside the rows: rc=$rc $out"
[ "$(wc -l <<<"$out")" -eq 4 ] && ok || bad "s10 want 4 lines (4 rows): $out"
grep -q 'ticket-body' <<<"$out" && bad "s10 ticket-body.md was read as a row" || ok

# ── s11: no tracker context; a 403 on the path ──────────────────────────────
reset
sed -i 's/^project-4 example-org\/project-4 -$/project-4 example-org\/project-4/' "$T/fleet.tsv"
out=$(SST project-4 2>&1); rc=$?
[ "$rc" -eq 1 ] && grep -q '^project-4 UNREADABLE' <<<"$out" && ok || bad "s11 no context: rc=$rc $out"
[ "$(creates)" -eq 0 ] && ok || bad "s11 a create ran with no context"
sed -i 's/^project-4 example-org\/project-4$/project-4 example-org\/project-4 -/' "$T/fleet.tsv"
mkdir -p "$T/fx/example-org/project-4"; touch "$T/fx/example-org/project-4/403"
out=$(SST project-4 2>&1); rc=$?
[ "$rc" -eq 1 ] && grep -q '^project-4 UNREADABLE.*HTTP 403' <<<"$out" && ok || bad "s11 a 403: rc=$rc $out"
[ -s "$T/trk.log" ] && bad "s11 the tracker was asked after a 403" || ok

# ── s12: the body is not a lane prompt ──────────────────────────────────────
grep -q 'prompts/' "$TOOL_SRC" && bad "s12 bin/schema-split-tickets.sh names prompts/" || ok
[ -e "$DIR/prompts/schema-split-ticket.md" ] && bad "s12 prompts/schema-split-ticket.md exists (a client body under prompts/ must carry the BH-9028 lane block)" || ok

# ── usage ───────────────────────────────────────────────────────────────────
SST >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "usage: no target is not rc 2"
SST project-3 >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "usage: a project with no row is not rc 2"
SST --bogus project-4 >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "usage: an unknown flag is not rc 2"

echo "schema-split-tickets: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
