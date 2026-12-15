#!/bin/bash
# tests/schema-check-rollout-tickets.bh-11781-test.sh — bin/schema-check-rollout-tickets.sh,
# the operator tool that files one "Add the schema check to CI" ticket per
# project repo, project-3 first (BH-11781, the rollout of BH-9928).
# hub-load: writes a local stub of bin/fleet-conf.sh into the scratch tree; the real hub never runs
#
# A scratch harness tree carries the tool, the real bin/lib/tracker.sh,
# bin/lib/ticket-ref.sh and bin/lib/gh-rest.sh, the real rows and the real
# ticket body of catalog/schema-check-rollout.d/. The scratch tree is a git
# repo with one commit of bin/schema-check, so the tool has a sha to name.
# The tracker seam is faked: bin/lib/tracker/github-issues.sh in the scratch
# tree is a local adapter (search reads $T/trk/<owner>_<repo>.search or fails
# with the rc in .rc; create logs and answers a ticket; with $T/trk/nourl the create answers no
# URL and the read-back fails). No call leaves the box. Other stubs:
#   gh                 on PATH. `gh api -i` answers repos/<slug> (default branch
#                      main) and contents/.schema-check/config.json?ref=main
#                      (404, or 200 with fx/<slug>/config, or 403 with fx/<slug>/403).
#   bin/fleet-conf.sh  <project> repo|board_prefix from $T/fleet.tsv
#   bin/alert-line.sh  appends to $HARNESS/logs/ALERTS.log
#
#   r1  --all, project-3 has no config: project-3 FILED, 6 WAITING project-3, 1 create;
#       the body holds the sha, the 6 steps, the 61 line, the out-of-scope lines
#   r2  --all, project-3 has config: project-3 ALREADY_DONE, 6 FILED; project-6-os
#       body names report_choice_ext and report_choice_ext2; project-2 does not
#   r3  an open exact-title match: SKIP     r4 a closed exact match: SKIP
#   r5  a longer title that holds the text: filed
#   r6  search rc 75: UNREADABLE, rc 1, one ALERTS line, no create
#   r7  a 403 on the project's config read: UNREADABLE, no create
#   r8  a 403 on the project-3 (after) read: UNREADABLE, never WAITING, no create
#   r9  --dry-run: DRYRUN lines, no create
#   r10 a template with <!-- -->: FAILED, rc 1, no create
#   r11 no commit of bin/schema-check: FAILED no sha, no create
#   r12 ticket-body.md is not a row (--all reads 7); a row with no order: rc 2
#   r13 the create returns no URL: FAILED, one alert, rc 1
#   r14 the real rows: only project-3 has no `after`; every other row waits on project-3
# Run: HARNESS_TEST_SANDBOX=1 bash tests/schema-check-rollout-tickets.bh-11781-test.sh
set -uo pipefail
SRC=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/scratch.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

TOOL_SRC="$SRC/bin/schema-check-rollout-tickets.sh"
ROWS_SRC="$SRC/catalog/schema-check-rollout.d"
for f in "$TOOL_SRC" "$ROWS_SRC/ticket-body.md" "$ROWS_SRC/project-3.json" "$SRC/bin/schema-check"; do
  [ -f "$f" ] && ok || bad "missing $f"
done
[ "$FAIL" -eq 0 ] || { echo "schema-check-rollout-tickets: PASS=$PASS FAIL=$FAIL"; exit 1; }

H="$T/h"
mkdir -p "$H/bin/lib/tracker" "$H/catalog" "$H/logs" "$T/stub" "$T/fx" "$T/trk" "$T/tmp"
cp "$TOOL_SRC" "$H/bin/"
# scratch-closure-allow: bin/lib/tracker/github-issues.sh is replaced by a local fake adapter (the tracker seam), and the closure would bring the real adapters and jobs client that call out
for l in tracker.sh ticket-ref.sh gh-rest.sh; do cp "$SRC/bin/lib/$l" "$H/bin/lib/"; done
cp -r "$ROWS_SRC" "$H/catalog/"
TPL="$H/catalog/schema-check-rollout.d/ticket-body.md"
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
  if [ -f "$STUB_DIR/trk/nourl" ]; then echo '{"id":"41","key":"#41","relationErrors":[]}'; return 0; fi
  printf '{"id":"41","key":"#41","url":"https://github.com/%s/issues/41","relationErrors":[]}\n' "$TRK_SLUG"
}
trk_gh_read() {
  [ -f "$STUB_DIR/trk/nourl" ] && return 1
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
  repos/*/*/contents/.schema-check/config.json\?ref=main)
    [ -f "$fx/403" ] && { answer 403 '{"message":"Resource not accessible by integration"}'; exit 1; }
    [ -f "$fx/config" ] && { answer 200 '{"type":"file","name":"config.json"}'; exit 0; }
    answer 404 '{"message":"Not Found"}'; exit 1 ;;
  repos/*/*/contents/*) answer 500 '{"message":"unexpected path"}'; exit 1 ;;
  repos/*/*) answer 200 '{"default_branch":"main"}' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$T/stub/gh" "$H/bin/fleet-conf.sh" "$H/bin/alert-line.sh" "$H/bin/schema-check-rollout-tickets.sh"
cat > "$T/fleet.tsv" <<'EOF'
project-3 example-org/project-3 -
project-2 example-org/project-2 -
project-4 example-org/project-4 -
project-1 example-org/project-1 -
project-6-os example-org/project-6 -
project-5 example-org/project-5 -
project-8 example-org/project-8 -
EOF
# The scratch tree is a git repo with one commit of bin/schema-check.
G() { git -C "$H" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false "$@"; }
G init -q
G commit -q --allow-empty -m "fixture: base"
cp "$SRC/bin/schema-check" "$H/bin/schema-check"
G add bin/schema-check
G commit -q -m "fixture: bin/schema-check"
SHA=$(git -C "$H" log -1 --format=%H -- bin/schema-check)
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] && ok || bad "fixture: no sha for bin/schema-check ($SHA)"

export STUB_DIR="$T" PATH="$T/stub:$PATH" HARNESS="$H" TMPDIR="$T/tmp"
unset JOBS_URL HARNESS_SECRET TRK_DRY
SCR() { bash "$H/bin/schema-check-rollout-tickets.sh" "$@"; }
reset() { : > "$T/gh.log"; : > "$T/trk.log"; : > "$H/logs/ALERTS.log"; rm -f "$T"/trk/* "$T"/body-*.md; rm -rf "$T/fx"; mkdir -p "$T/fx"; }
creates() { grep -c '^create ' "$T/trk.log"; }
project-3_done() { mkdir -p "$T/fx/example-org/project-3"; touch "$T/fx/example-org/project-3/config"; }
WAITERS="project-2 project-4 project-1 project-6-os project-5 project-8"
reset

# ── r1: --all, project-3 has no config yet ────────────────────────────────────
out=$(SCR --all 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok || bad "r1 rc=$rc: $out"
grep -q '^project-3 FILED https://github.com/example-org/project-3/issues/41$' <<<"$out" && ok || bad "r1 project-3 not FILED with the returned URL: $out"
[ "$(awk '{print $1}' <<<"$out" | head -n 1)" = project-3 ] && ok || bad "r1 project-3 is not the first row: $out"
for p in $WAITERS; do
  grep -q "^$p WAITING project-3\$" <<<"$out" && ok || bad "r1 $p is not WAITING project-3: $out"
done
[ "$(wc -l <<<"$out")" -eq 7 ] && ok || bad "r1 want 7 lines: $out"
[ "$(creates)" -eq 1 ] && ok || bad "r1 want exactly 1 create, got $(creates)"
grep -q '^create example-org/project-3|Add the schema check to CI|labels=$' "$T/trk.log" && ok || bad "r1 project-3 create line (title, no label): $(cat "$T/trk.log")"
grep -q '^search example-org/project-3 Add the schema check to CI$' "$T/trk.log" && ok || bad "r1 the search was not by title"
B="$T/body-example-org_project-3.md"
grep -qF "example-org/cromford at \`$SHA\`" "$B" && ok || bad "r1 body does not carry the bin/schema-check sha $SHA"
for step in 'to `scripts/schema-check`' '`.schema-check/config.json`' '--write-baseline' 'SCHEMA_CHECK: clean' \
            '--base origin/<default branch>' 'fetch-depth: 0' 'baseline row counts for each rule'; do
  grep -qF -- "$step" "$B" && ok || bad "r1 body lacks step text '$step'"
done
[ "$(grep -c '^- \[ \] ' "$B")" -eq 7 ] && ok || bad "r1 want 6 steps + 1 acceptance line as checklist lines, got $(grep -c '^- \[ \] ' "$B")"
grep -q '^- \[ \] .*`prefix-duplicate-index` reports 61 rows' "$B" && ok || bad "r1 body lacks the 61 acceptance line"
grep -qF 'Do not fix the existing violations in this PR.' "$B" && ok || bad "r1 body lacks the violations out-of-scope line"
grep -qF 'Do not change the rule text in prompts or CLAUDE.md files.' "$B" && ok || bad "r1 body lacks the rule-text out-of-scope line"
grep -qF 'Project: project-3.' "$B" && ok || bad "r1 body lacks the project line"
grep -q '{{' "$B" && bad "r1 body has an unfilled placeholder" || ok
for bad_text in '<!--' '/root/harness' 'ALERTS.log' 'PLAN_BLOCKED' 'client-questions:begin'; do
  grep -qF -- "$bad_text" "$B" && bad "r1 body holds lane text '$bad_text'" || ok
done
grep -E '^gh api -i -X (POST|PUT|PATCH)' "$T/gh.log" && bad "r1 a GitHub write outside the tracker seam" || ok
[ -s "$H/logs/ALERTS.log" ] && bad "r1 an alert on a clean run: $(cat "$H/logs/ALERTS.log")" || ok

# ── r2: --all, project-3 has its config on main ───────────────────────────────
reset; project-3_done
out=$(SCR --all 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok || bad "r2 rc=$rc: $out"
grep -q '^project-3 ALREADY_DONE' <<<"$out" && ok || bad "r2 project-3 not ALREADY_DONE: $out"
[ "$(grep -c ' FILED https://' <<<"$out")" -eq 6 ] && ok || bad "r2 want 6 FILED: $out"
[ "$(creates)" -eq 6 ] && ok || bad "r2 want 6 creates, got $(creates)"
grep -q 'example-org/project-3' "$T/trk.log" && bad "r2 project-3 tracker touched after ALREADY_DONE" || ok
MK="$T/body-example-org_project-6.md"; TX="$T/body-example-org_project-2.md"
grep -q '^- \[ \] `clone-suffix` reports `report_choice_ext` and `report_choice_ext2`' "$MK" && ok || bad "r2 project-6-os body lacks the report_choice_ext acceptance line"
grep -qF '`prisma/sql`' "$MK" && ok || bad "r2 project-6-os body lacks its note"
grep -qF 'report_choice' "$TX" && bad "r2 project-2 body names report_choice" || ok
grep -qF 'reports 61' "$TX" && bad "r2 project-2 body holds the 61 line" || ok
[ "$(grep -c '^- \[ \] ' "$TX")" -eq 6 ] && ok || bad "r2 project-2 want 6 checklist lines"
grep -qF 'Project: project-2.' "$TX" && ok || bad "r2 project-2 project line"
for f in "$T"/body-*.md; do grep -q '{{' "$f" && bad "r2 $(basename "$f") unfilled placeholder" || ok; done

# ── r3 / r4: an open or a closed exact match is a SKIP ──────────────────────
reset
echo '[{"id":"9","key":"#9","title":"Add the schema check to CI","state":"open","url":"https://x/9"}]' > "$T/trk/example-org_project-3.search"
out=$(SCR project-3 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q '^project-3 SKIP https://x/9$' <<<"$out" && ok || bad "r3 open match: rc=$rc $out"
project-3_done
echo '[{"id":"8","key":"#8","title":"add the SCHEMA check to ci","state":"closed","url":"https://x/8"}]' > "$T/trk/example-org_project-4.search"
out=$(SCR project-4 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q '^project-4 SKIP https://x/8$' <<<"$out" && ok || bad "r4 closed match: rc=$rc $out"
[ "$(creates)" -eq 0 ] && ok || bad "r3/r4 a create ran"

# ── r5: a longer title that holds the text is not a match ───────────────────
reset; project-3_done
echo '[{"id":"7","key":"#7","title":"Add the schema check to CI for the docs site","state":"open","url":"https://x/7"}]' > "$T/trk/example-org_project-1.search"
out=$(SCR project-1 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q '^project-1 FILED https://' <<<"$out" && ok || bad "r5 near miss: rc=$rc $out"
[ "$(creates)" -eq 1 ] && ok || bad "r5 want 1 create"

# ── r6: the search cannot be read ───────────────────────────────────────────
reset
echo 75 > "$T/trk/example-org_project-3.rc"
out=$(SCR project-3 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok || bad "r6 rc=$rc, want 1: $out"
grep -q '^project-3 UNREADABLE tracker search rc 75' <<<"$out" && ok || bad "r6 no UNREADABLE line: $out"
[ "$(creates)" -eq 0 ] && ok || bad "r6 a create ran after an unreadable search"
[ "$(grep -c 'project-3' "$H/logs/ALERTS.log")" -eq 1 ] && ok || bad "r6 want one ALERTS line: $(cat "$H/logs/ALERTS.log")"

# ── r7: a 403 on the project's own config read ──────────────────────────────
reset; project-3_done
mkdir -p "$T/fx/example-org/project-5"; touch "$T/fx/example-org/project-5/403"
out=$(SCR project-5 2>&1); rc=$?
[ "$rc" -eq 1 ] && grep -q '^project-5 UNREADABLE .*HTTP 403' <<<"$out" && ok || bad "r7 a 403: rc=$rc $out"
[ -s "$T/trk.log" ] && bad "r7 the tracker was asked after a 403" || ok
[ "$(grep -c 'project-5' "$H/logs/ALERTS.log")" -eq 1 ] && ok || bad "r7 want one ALERTS line"

# ── r8: a 403 on the project-3 read, for a row that waits on project-3 ──────────
reset
mkdir -p "$T/fx/example-org/project-3"; touch "$T/fx/example-org/project-3/403"
out=$(SCR project-2 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok || bad "r8 rc=$rc, want 1: $out"
grep -q '^project-2 UNREADABLE .*project-3.*HTTP 403' <<<"$out" && ok || bad "r8 no UNREADABLE line naming project-3: $out"
grep -q 'WAITING' <<<"$out" && bad "r8 a 403 read as WAITING" || ok
[ -s "$T/trk.log" ] && bad "r8 the tracker was asked after a 403 on the after read" || ok

# ── r9: --dry-run ───────────────────────────────────────────────────────────
reset; project-3_done
out=$(SCR --dry-run --all 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok || bad "r9 rc=$rc: $out"
[ "$(grep -c '^[a-z-]* DRYRUN Add the schema check to CI$' <<<"$out")" -eq 6 ] && ok || bad "r9 want 6 DRYRUN lines: $out"
[ "$(creates)" -eq 0 ] && ok || bad "r9 a real create ran in a dry run"
ls "$T"/body-*.md >/dev/null 2>&1 && bad "r9 a body was sent" || ok

# ── r10: a marker in the template fails closed ──────────────────────────────
reset
cp "$TPL" "$T/tpl.keep"
sed -i '1s/$/ <!-- x -->/' "$TPL"
out=$(SCR project-3 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok || bad "r10 marker: rc=$rc, want 1: $out"
grep -q '^project-3 FAILED body holds an HTML comment marker$' <<<"$out" && ok || bad "r10 no FAILED marker line: $out"
[ "$(creates)" -eq 0 ] && ok || bad "r10 a create ran with a marker in the body"
cp "$T/tpl.keep" "$TPL"

# ── r11: the tree has no commit of bin/schema-check ─────────────────────────
reset
mv "$H/.git" "$T/git.keep"
G init -q; G commit -q --allow-empty -m "fixture: no schema-check"
out=$(SCR project-3 2>&1); rc=$?
[ "$rc" -eq 1 ] && grep -q '^project-3 FAILED no cromford sha for bin/schema-check$' <<<"$out" && ok || bad "r11 no sha: rc=$rc $out"
[ "$(creates)" -eq 0 ] && ok || bad "r11 a create ran with no sha"
[ "$(grep -c 'project-3' "$H/logs/ALERTS.log")" -eq 1 ] && ok || bad "r11 want one ALERTS line"
scratch_rm "$H/.git" || bad "r11 cannot restore the fixture repo"; mv "$T/git.keep" "$H/.git"

# ── r12: ticket-body.md is not a row; a bad row is rc 2 ─────────────────────
reset; project-3_done
out=$(SCR --dry-run --all 2>&1); rc=$?
[ "$(wc -l <<<"$out")" -eq 7 ] && ok || bad "r12 want 7 lines (7 rows): $out"
grep -q 'ticket-body' <<<"$out" && bad "r12 ticket-body.md was read as a row" || ok
cp "$H/catalog/schema-check-rollout.d/project-4.json" "$T/project-4.keep"
jq 'del(.order)' "$T/project-4.keep" > "$H/catalog/schema-check-rollout.d/project-4.json"
: > "$T/trk.log"; SCR --all >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ] && ok || bad "r12 a row with no order: rc=$rc, want 2"
[ -s "$T/trk.log" ] && bad "r12 the tracker was asked with a bad row" || ok
jq '.after = 5' "$T/project-4.keep" > "$H/catalog/schema-check-rollout.d/project-4.json"
SCR project-4 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ] && ok || bad "r12 a row with a number for after: rc=$rc, want 2"
cp "$T/project-4.keep" "$H/catalog/schema-check-rollout.d/project-4.json"

# ── r13: the create returns no URL ──────────────────────────────────────────
reset; touch "$T/trk/nourl"
out=$(SCR project-3 2>&1); rc=$?
[ "$rc" -eq 1 ] && grep -q '^project-3 FAILED the create returned no URL$' <<<"$out" && ok || bad "r13 no URL: rc=$rc $out"
grep -q 'FILED' <<<"$out" && bad "r13 FILED printed with no URL" || ok
[ "$(grep -c 'may exist' "$H/logs/ALERTS.log")" -eq 1 ] && ok || bad "r13 want one 'may exist' alert"

# ── r14: the real rows keep the order ───────────────────────────────────────
[ "$(ls "$ROWS_SRC"/*.json | wc -l)" -eq 7 ] && ok || bad "r14 want 7 rows"
first=$(jq -r 'select(has("after") | not) | .project' "$ROWS_SRC"/*.json)
[ "$first" = project-3 ] && ok || bad "r14 the rows with no after: '$first', want project-3 only"
for f in "$ROWS_SRC"/*.json; do
  p=$(jq -r .project "$f")
  [ "$p" = project-3 ] && continue
  [ "$(jq -r .after "$f")" = project-3 ] && ok || bad "r14 $p does not wait on project-3"
done

# ── usage ───────────────────────────────────────────────────────────────────
out=$(SCR 2>&1); rc=$?
[ "$rc" -eq 2 ] && grep -q 'schema-check-rollout-tickets.sh \[--dry-run\]' <<<"$out" && ok || bad "usage: no target: rc=$rc $out"
SCR nosuch-os >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "usage: a project with no row is not rc 2"
SCR --bogus project-3 >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "usage: an unknown flag is not rc 2"

echo "schema-check-rollout-tickets: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
