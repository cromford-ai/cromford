#!/bin/bash
# tests/repo-rule-section.bh-11260-test.sh — bin/repo-rule-section.sh, the
# operator tool that keeps one rule section in each project repo's committed
# CLAUDE.md (BH-11260, slice C3 of BH-9925).
#
# A scratch harness tree carries the tool, the real gh-rest, hold-push and
# git-identity libs, the topic file and a section conf. Four stubs:
#   gh                 on PATH. `gh api -i` answers repos/<slug> (default
#                      branch main, or 404 with fx/<slug>/invisible), the
#                      pulls list (fx/<slug>/openpr, or []), and
#                      contents/CLAUDE.md?ref=<ref>, read from the scratch bare
#                      origin $T/origins/<slug>.git, base64 in 60-column lines
#                      as GitHub sends it. fx/<slug>/mode picks a failure:
#                      403, html, nocontent, nostatus.
#   bin/fleet-conf.sh  <project> repo from $T/fleet.tsv
#   bin/alert-line.sh  appends its text to $HARNESS/logs/ALERTS.log
#   bin/lib/gh-pr-create.sh  gh_pr_create_ladder logs its args to $T/pr.log
#                      and prints a PR URL (nothing, rc 1, with STUB_PR_FAIL=1)
#   bin/lib/gh-repo-token.sh gh_repo_invisible_alert logs to $T/invisible.log
# RRS_CLONE_URL points the clone at the scratch bare origins.
#
#   c1 PRESENT   c2 PRESENT (CRLF)   c3 STALE   c4 UNREADABLE malformed markers
#   c5 HAND_ADDED (plain and fenced)   c6 MISSING (prose "hot file") and NO_FILE
#   c7 UNREADABLE: 403, HTML body, 200 with no content, no status, invisible repo
#   c8 the render holds every rule line of the topic file
#   c9 check --all on the real conf lists the 9 targets in file order; rc
#   o1 open without --push: a diff, no push, no PR call
#   o2 open --push on MISSING: one commit on the branch, main unchanged, one PR
#   o3-o5 the origin check: https, ssh, case go; another repo, a -fork refuse
#   o6 push refused by the origin: rc 1, one ALERTS line, no PR call
#   o7 round trip MISSING -> PRESENT -> STALE -> PRESENT, one marker pair
#   o8 an open PR on the branch: rc 3, no push;  o9 the branch exists: rc 3
#   o10 PRESENT / HAND_ADDED / NO_FILE: no push, no PR
#   o11 malformed markers: rc 3, no push;  o12 PR create fails after the push
# Run: HARNESS_TEST_SANDBOX=1 bash tests/repo-rule-section.bh-11260-test.sh
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/scratch.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

TOOL_SRC="$DIR/bin/repo-rule-section.sh"
TOPIC_SRC="$DIR/rules/topics/19-schema-and-hot-files.md"
CONF_SRC="$DIR/catalog/repo-rule-sections.d/schema-and-hot-files.conf"
for f in "$TOOL_SRC" "$TOPIC_SRC" "$CONF_SRC"; do [ -f "$f" ] && ok || bad "missing $f"; done
[ "$FAIL" -eq 0 ] || { echo "repo-rule-section: $PASS passed, $FAIL failed"; exit 1; }

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=seed GIT_AUTHOR_EMAIL=seed@example.invalid
export GIT_COMMITTER_NAME=seed GIT_COMMITTER_EMAIL=seed@example.invalid
export HARNESS_GIT_NAME=rule-bot HARNESS_GIT_EMAIL=rule-bot@example.invalid

# ── the scratch harness tree ────────────────────────────────────────────────
H="$T/h"
mkdir -p "$H/bin/lib" "$H/rules/topics" "$H/catalog/repo-rule-sections.d" "$H/logs" "$T/stub" "$T/fx" "$T/origins"
cp "$TOOL_SRC" "$H/bin/"
# scratch-closure-allow: the closure would also bring gh-pr-create.sh, gh-repo-token.sh, alert-line.sh and fleet-conf.sh, which this suite replaces with local stubs (no PR, no alert, no network); only these four real libs are copied
for l in gh-rest.sh hold-push.sh git-identity.sh deployment.sh; do cp "$DIR/bin/lib/$l" "$H/bin/lib/"; done
cp "$TOPIC_SRC" "$H/rules/topics/"
cat > "$H/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
[ "${2:-}" = repo ] || exit 1
awk -v p="${1:-}" '$1 == p { print $2; f=1 } END { exit !f }' "$STUB_DIR/fleet.tsv"
SH
cat > "$H/bin/alert-line.sh" <<'SH'
#!/bin/bash
mkdir -p "$HARNESS/logs"; printf 'ALERT %s\n' "$*" >> "$HARNESS/logs/ALERTS.log"
SH
cat > "$H/bin/lib/gh-pr-create.sh" <<'SH'
gh_pr_create_ladder() {
  printf '%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$PWD" >> "$STUB_DIR/pr.log"
  cp "$5" "$STUB_DIR/pr-body.md"
  [ "${STUB_PR_FAIL:-}" = 1 ] && return 1
  printf 'https://github.com/%s/pull/77\n' "$1"
}
SH
cat > "$H/bin/lib/gh-repo-token.sh" <<'SH'
gh_repo_invisible_alert() { printf '%s|%s\n' "$1" "$2" >> "$STUB_DIR/invisible.log"; }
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
    file="${path#repos/"$slug"/contents/}"; file="${file%%\?*}"; ref="${path##*ref=}"
    case "$(cat "$fx/mode" 2>/dev/null)" in
      403) answer 403 '{"message":"API rate limit exceeded for installation"}'; exit 1 ;;
      html) printf 'HTTP/2.0 200 OK\r\nContent-Type: text/html\r\n\r\n<html>busy</html>\n'; exit 0 ;;
      nocontent) answer 200 '{"type":"file","name":"CLAUDE.md"}'; exit 0 ;;
      nostatus) exit 1 ;;
    esac
    g="$STUB_DIR/origins/$slug.git"
    if ! git --git-dir="$g" cat-file -e "$ref:$file" 2>/dev/null; then answer 404 '{"message":"Not Found"}'; exit 1; fi
    answer 200 "$(jq -nc --arg c "$(git --git-dir="$g" show "$ref:$file" | base64 -w 60)" '{type:"file",encoding:"base64",content:$c}')" ;;
  repos/*/*/pulls)
    if [ -s "$fx/openpr" ]; then answer 200 "$(cat "$fx/openpr")"; else answer 200 '[]'; fi ;;
  repos/*/*)
    if [ -f "$fx/invisible" ]; then answer 404 '{"message":"Not Found"}'; exit 1; fi
    answer 200 '{"default_branch":"main"}' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$T/stub/gh" "$H/bin/fleet-conf.sh" "$H/bin/alert-line.sh" "$H/bin/repo-rule-section.sh"
mkdir -p "$T/tmp"
export STUB_DIR="$T" PATH="$T/stub:$PATH" HARNESS="$H" TMPDIR="$T/tmp"
export RRS_CLONE_URL="file://$T/origins/{slug}.git"
touch "$T/gh.log" "$T/pr.log" "$T/invisible.log" "$H/logs/ALERTS.log"

RRS() { bash "$H/bin/repo-rule-section.sh" "$@"; }
CONF="$H/catalog/repo-rule-sections.d/schema-and-hot-files.conf"
use_conf() { # use_conf <targets...> — the real conf with the targets line replaced
  sed "s/^targets=.*/targets=$*/" "$CONF_SRC" > "$CONF"
}
# fixture <project> <file-content|-> : a fleet row and a bare origin seeded on main
fixture() {
  local p="$1" slug="example-org/$1" s="$T/seed-$1"
  printf '%s %s\n' "$p" "$slug" >> "$T/fleet.tsv"
  mkdir -p "$T/fx/$slug" "$T/origins/example-org"
  git init -q --bare -b main "$T/origins/$slug.git"
  git init -q -b main "$s"
  echo "readme" > "$s/README.md"
  [ "$2" = - ] || printf '%s' "$2" > "$s/CLAUDE.md"
  git -C "$s" add -A && git -C "$s" commit -qm seed && git -C "$s" push -q "$T/origins/$slug.git" main
}
origin_ref() { git --git-dir="$T/origins/example-org/$1.git" rev-parse -q --verify "refs/heads/$2" 2>/dev/null; }
origin_file() { git --git-dir="$T/origins/example-org/$1.git" show "$2:CLAUDE.md" 2>/dev/null; }
merge_branch() { # what merging the PR does: main takes the branch, the branch goes
  local g="$T/origins/example-org/$1.git"
  git --git-dir="$g" update-ref refs/heads/main refs/heads/rules/bh-9925-schema-hot-files
  git --git-dir="$g" update-ref -d refs/heads/rules/bh-9925-schema-hot-files
}
BR=rules/bh-9925-schema-hot-files
BEGIN='<!-- cromford:rule-section schema-and-hot-files begin -->'
END='<!-- cromford:rule-section schema-and-hot-files end -->'

# ── c8 first: the render, which the PRESENT fixtures are built from ─────────
use_conf p-present
BLOCK=$(RRS render schema-and-hot-files); rc=$?
[ "$rc" -eq 0 ] && ok || bad "c8 render rc=$rc"
[ "$(head -n 1 <<<"$BLOCK")" = "$BEGIN" ] && ok || bad "c8 render does not start with the begin marker"
[ "$(tail -n 1 <<<"$BLOCK")" = "$END" ] && ok || bad "c8 render does not end with the end marker"
grep -qxF '## Iron law: schema and hot files (BH-9925)' <<<"$BLOCK" && ok || bad "c8 render has no heading"
grep -qF 'rules/topics/19-schema-and-hot-files.md' <<<"$BLOCK" && ok || bad "c8 render does not name its source file"
missing=0; n=0
while IFS= read -r line; do
  case "$line" in ''|stages:*|'## '*) continue ;; esac
  n=$((n+1))
  grep -qxF -- "$line" <<<"$BLOCK" || { missing=$((missing+1)); echo "  c8 not in render: ${line:0:80}"; }
done < "$TOPIC_SRC"
[ "$n" -gt 30 ] && [ "$missing" -eq 0 ] && ok || bad "c8 $missing of $n topic rule lines are not in the render"
grep -q '^stages:' <<<"$BLOCK" && bad "c8 the render carries the topic's front matter" || ok
[ "$(grep -c '^## ' <<<"$BLOCK")" -eq 1 ] && ok || bad "c8 the render has more than one ## heading"

# ── fixtures ─────────────────────────────────────────────────────────────────
: > "$T/fleet.tsv"
fixture p-present "$(printf '# P\n\nSome rules.\n\n%s\n' "$BLOCK")"
fixture p-crlf "$(printf '# P\n\n%s\n' "$BLOCK" | sed 's/$/\r/')"
fixture p-stale "$(printf '# P\n\n%s\n' "$BLOCK" | sed 's/^TABLES:$/TABLES (old):/')"
fixture p-malformed "$(printf '# P\n\n%s\nhalf a section\n' "$BEGIN")"
fixture p-hand "$(printf '# P\n\nSCHEMA AND HOT FILES (iron law, BH-9925, 2026-11-23). Parallel builds collide.\n')"
fixture p-fenced "$(printf '# P\n\n```\nSCHEMA AND HOT FILES (iron law, BH-9925, 2026-11-23).\n```\n')"
fixture p-missing "$(printf '# P\n\n## Schema\n\nKeep the hot file small. A hot file is bad.\n')"
fixture p-nofile -
fixture p-403 "x"; echo 403 > "$T/fx/example-org/p-403/mode"
fixture p-html "x"; echo html > "$T/fx/example-org/p-html/mode"
fixture p-nocontent "x"; echo nocontent > "$T/fx/example-org/p-nocontent/mode"
fixture p-nostatus "x"; echo nostatus > "$T/fx/example-org/p-nostatus/mode"
fixture p-invisible "x"; touch "$T/fx/example-org/p-invisible/invisible"
ALL="p-present p-crlf p-stale p-malformed p-hand p-fenced p-missing p-nofile p-403 p-html p-nocontent p-nostatus p-invisible"
use_conf "$ALL"

state_of() { RRS check "$1" 2>/dev/null | awk -v p="$1" '$1 == p { print $2 }'; }
expect_state() { # <case> <project> <STATE> <rc>
  local out rc st
  out=$(RRS check "$2" 2>&1); rc=$?
  st=$(awk -v p="$2" '$1 == p { print $2; exit }' <<<"$out")
  [ "$st" = "$3" ] && ok || bad "$1 check $2 -> '$st', want $3: $out"
  [ "$rc" -eq "$4" ] && ok || bad "$1 check $2 rc=$rc, want $4"
}
expect_state c1 p-present PRESENT 0
expect_state c2 p-crlf PRESENT 0
expect_state c3 p-stale STALE 1
expect_state c4 p-malformed UNREADABLE 1
out=$(RRS check p-malformed 2>&1); grep -q 'malformed markers' <<<"$out" && ok || bad "c4 no 'malformed markers' reason"
expect_state c5 p-hand HAND_ADDED 0
expect_state c5 p-fenced HAND_ADDED 0
expect_state c6 p-missing MISSING 1
expect_state c6 p-nofile NO_FILE 1
for p in p-403 p-html p-nocontent p-nostatus p-invisible; do expect_state c7 "$p" UNREADABLE 1; done
grep -q '|example-org/p-invisible$' "$T/invisible.log" && ok || bad "c7 the invisible repo did not go through gh_repo_invisible_alert"
grep -q 'p-403' "$T/invisible.log" && bad "c7 a 403 was reported as an invisible repo" || ok
out=$(RRS check p-403 2>&1); grep -q 'HTTP 403' <<<"$out" && ok || bad "c7 the 403 line does not name HTTP 403"
# the reads say why they are made (BH-10352): the stub sees GET only
grep -E 'gh api -i -X (POST|PUT|PATCH|DELETE)' "$T/gh.log" && bad "c1-c7 check wrote to GitHub" || ok
# a target outside every conf is a usage error, and nothing is read
: > "$T/gh.log"
out=$(RRS check not-a-target 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok || bad "c usage: an unknown project rc=$rc, want 2: $out"
[ -s "$T/gh.log" ] && bad "c usage: an unknown project made a GitHub call" || ok

# ── c9: --all on the real conf, in file order ───────────────────────────────
cp "$CONF_SRC" "$CONF"
REAL=$(sed -n 's/^targets=//p' "$CONF_SRC")
[ "$(wc -w <<<"$REAL")" -eq 9 ] && ok || bad "c9 the real conf has $(wc -w <<<"$REAL") targets, want 9"
for p in $REAL; do fixture "$p" - >/dev/null 2>&1; done
out=$(RRS check --all 2>/dev/null); rc=$?
[ "$(awk '{print $1}' <<<"$out" | tr '\n' ' ' | sed 's/ $//')" = "$REAL" ] && ok || bad "c9 --all order: $(awk '{print $1}' <<<"$out" | tr '\n' ' '), want $REAL"
[ "$rc" -eq 1 ] && ok || bad "c9 --all with NO_FILE targets rc=$rc, want 1"
use_conf "$ALL"
out=$(RRS check --all 2>/dev/null); rc=$?
[ "$(wc -l <<<"$out")" -eq 13 ] && ok || bad "c9 --all printed $(wc -l <<<"$out") lines, want 13"
use_conf "p-present p-hand"
RRS check --all >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok || bad "c9 --all over PRESENT + HAND_ADDED rc=$rc, want 0"
use_conf "$ALL"

# ── o1: open without --push is a dry run ────────────────────────────────────
: > "$T/pr.log"
M0=$(origin_ref p-missing main)
out=$(RRS open p-missing 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok || bad "o1 rc=$rc: $out"
grep -qF "+$BEGIN" <<<"$out" && ok || bad "o1 the dry run printed no diff with the begin marker: $out"
grep -q '^p-missing DRYRUN MISSING' <<<"$out" && ok || bad "o1 no 'p-missing DRYRUN MISSING' line"
[ -z "$(origin_ref p-missing "$BR")" ] && ok || bad "o1 the dry run pushed $BR"
[ "$(origin_ref p-missing main)" = "$M0" ] && ok || bad "o1 main moved"
[ -s "$T/pr.log" ] && bad "o1 the dry run made a PR call" || ok

# ── o2: open --push on MISSING ──────────────────────────────────────────────
out=$(RRS open p-missing --push 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok || bad "o2 rc=$rc: $out"
B=$(origin_ref p-missing "$BR")
[ -n "$B" ] && ok || bad "o2 no $BR on the origin"
[ "$(origin_ref p-missing main)" = "$M0" ] && ok || bad "o2 the default branch moved"
[ "$(git --git-dir="$T/origins/example-org/p-missing.git" rev-list --count "main..$BR" 2>/dev/null)" = 1 ] \
  && ok || bad "o2 the branch is not exactly one commit on main"
[ "$(git --git-dir="$T/origins/example-org/p-missing.git" for-each-ref --format='%(refname)' refs/heads | wc -l)" -eq 2 ] \
  && ok || bad "o2 a ref other than main and $BR exists on the origin"
[ "$(git --git-dir="$T/origins/example-org/p-missing.git" log -1 --format=%ae "$BR")" = rule-bot@example.invalid ] \
  && ok || bad "o2 the commit is not authored by the harness identity (gi_git)"
[ "$(git --git-dir="$T/origins/example-org/p-missing.git" log -1 --format=%s "$BR")" = 'docs(BH-9925): schema and hot files rule section' ] \
  && ok || bad "o2 commit subject: $(git --git-dir="$T/origins/example-org/p-missing.git" log -1 --format=%s "$BR")"
NEW=$(origin_file p-missing "$BR")
OLD=$(origin_file p-missing main)
[ "${NEW:0:${#OLD}}" = "$OLD" ] && ok || bad "o2 the old CLAUDE.md text is not kept as the prefix"
grep -qxF "$BEGIN" <<<"$NEW" && grep -qxF "$END" <<<"$NEW" && ok || bad "o2 the pushed file has no marker pair"
[ "$(wc -l < "$T/pr.log")" -eq 1 ] && ok || bad "o2 expected one PR call, got $(wc -l < "$T/pr.log")"
IFS='|' read -r s h b t _ < "$T/pr.log"
[ "$s|$h|$b" = "example-org/p-missing|$BR|main" ] && ok || bad "o2 PR call slug|head|base = $s|$h|$b"
grep -q '^p-missing PR https://github.com/example-org/p-missing/pull/77' <<<"$out" && ok || bad "o2 no 'PR <url>' line: $out"
grep -qF 'rules/topics/19-schema-and-hot-files.md' "$T/pr-body.md" && ok || bad "o2 the PR body does not name the source topic"
grep -q 'BH-9925' "$T/pr-body.md" && ok || bad "o2 the PR body does not link BH-9925"

# ── o3-o5: the origin check ─────────────────────────────────────────────────
oc() { RRS origin-check "$1" "$2" >/dev/null 2>&1; echo $?; }
[ "$(oc https://github.com/example-org/project-3.git example-org/project-3)" = 0 ] && ok || bad "o3 https origin refused"
[ "$(oc https://github.com/example-org/project-3 example-org/project-3)" = 0 ] && ok || bad "o3 https origin without .git refused"
[ "$(oc git@github.com:example-org/project-3.git example-org/project-3)" = 0 ] && ok || bad "o3 ssh origin refused"
[ "$(oc https://github.com/example-org/project-9.git example-org/project-9)" = 0 ] && ok || bad "o3 a case difference refused"
[ "$(oc https://github.com/example-org/project-4.git example-org/project-3)" = 3 ] && ok || bad "o4 another repo's origin was accepted"
[ "$(oc https://github.com/example-org/project-3-fork.git example-org/project-3)" = 3 ] && ok || bad "o5 a -fork origin was accepted"
[ "$(oc https://github.com/Other/project-3.git example-org/project-3)" = 3 ] && ok || bad "o5 another owner was accepted"
# the production path: a clone whose origin is another repo pushes nothing
fixture p-wrong "$(printf '# W\n')"
fixture p-other "$(printf '# O\n')"
use_conf "$ALL p-wrong"
: > "$T/pr.log"
out=$(RRS_CLONE_URL="file://$T/origins/example-org/p-other.git" RRS open p-wrong --push 2>&1); rc=$?
[ "$rc" -eq 3 ] && ok || bad "o4 open with another repo's origin rc=$rc, want 3: $out"
grep -q '^p-wrong REFUSED' <<<"$out" && ok || bad "o4 no REFUSED line: $out"
[ -z "$(origin_ref p-other "$BR")" ] && [ -z "$(origin_ref p-wrong "$BR")" ] && ok || bad "o4 a branch was pushed"
[ -s "$T/pr.log" ] && bad "o4 a PR call was made" || ok

# ── o6: the origin refuses the push ─────────────────────────────────────────
fixture p-reject "$(printf '# R\n')"
printf '#!/bin/sh\nexit 1\n' > "$T/origins/example-org/p-reject.git/hooks/pre-receive"
chmod +x "$T/origins/example-org/p-reject.git/hooks/pre-receive"
use_conf "$ALL p-reject"
: > "$T/pr.log"; : > "$H/logs/ALERTS.log"
out=$(RRS open p-reject --push 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok || bad "o6 rc=$rc, want 1: $out"
[ "$(grep -c 'p-reject' "$H/logs/ALERTS.log")" -eq 1 ] && ok || bad "o6 want one ALERTS line, got: $(cat "$H/logs/ALERTS.log")"
[ -s "$T/pr.log" ] && bad "o6 a PR call after a failed push" || ok
left=$(find "$T/tmp" -maxdepth 1 -name 'repo-rule-section.*' 2>/dev/null)
[ -z "$left" ] && ok || bad "o6 the clone dir was left behind: $left"

# ── o7: the round trip ──────────────────────────────────────────────────────
fixture p-rt "$(printf '# RT\n\nLocal rules.\n')"
use_conf "$ALL p-rt"
[ "$(state_of p-rt)" = MISSING ] && ok || bad "o7 start state $(state_of p-rt), want MISSING"
RRS open p-rt --push >/dev/null 2>&1 && ok || bad "o7 first open failed"
merge_branch p-rt
[ "$(state_of p-rt)" = PRESENT ] && ok || bad "o7 after merge: $(state_of p-rt), want PRESENT"
out=$(RRS open p-rt --push 2>&1); rc=$?
[ "$rc" -eq 0 ] && grep -q '^p-rt NOCHANGE PRESENT' <<<"$out" && ok || bad "o7 open on PRESENT: rc=$rc $out"
[ -z "$(origin_ref p-rt "$BR")" ] && ok || bad "o7 open on PRESENT pushed a branch"
printf -- '- A new rule line for the round trip.\n' >> "$H/rules/topics/19-schema-and-hot-files.md"
[ "$(state_of p-rt)" = STALE ] && ok || bad "o7 after a topic change: $(state_of p-rt), want STALE"
RRS open p-rt --push >/dev/null 2>&1 && ok || bad "o7 second open failed"
merge_branch p-rt
[ "$(state_of p-rt)" = PRESENT ] && ok || bad "o7 after the second merge: $(state_of p-rt), want PRESENT"
F=$(origin_file p-rt main)
[ "$(grep -cxF "$BEGIN" <<<"$F")" -eq 1 ] && [ "$(grep -cxF "$END" <<<"$F")" -eq 1 ] && ok || bad "o7 the file has more than one marker pair"
grep -qxF -- '- A new rule line for the round trip.' <<<"$F" && ok || bad "o7 the new topic line is not in the file"
[ "$(head -n 3 <<<"$F")" = "$(printf '# RT\n\nLocal rules.')" ] && ok || bad "o7 the repo's own text was not kept"
cp "$TOPIC_SRC" "$H/rules/topics/"

# ── o8 / o9: an open PR, or the branch already on the origin ────────────────
fixture p-openpr "$(printf '# O\n')"
echo '[{"html_url":"https://github.com/example-org/p-openpr/pull/5","number":5}]' > "$T/fx/example-org/p-openpr/openpr"
fixture p-branch "$(printf '# B\n')"
git --git-dir="$T/origins/example-org/p-branch.git" update-ref "refs/heads/$BR" refs/heads/main
use_conf "$ALL p-openpr p-branch"
: > "$T/pr.log"
out=$(RRS open p-openpr --push 2>&1); rc=$?
[ "$rc" -eq 3 ] && ok || bad "o8 rc=$rc, want 3: $out"
grep -q 'pull/5' <<<"$out" && ok || bad "o8 the refusal does not name the open PR"
[ -z "$(origin_ref p-openpr "$BR")" ] && ok || bad "o8 pushed with an open PR"
BB=$(origin_ref p-branch "$BR")
out=$(RRS open p-branch --push 2>&1); rc=$?
[ "$rc" -eq 3 ] && ok || bad "o9 rc=$rc, want 3: $out"
[ "$(origin_ref p-branch "$BR")" = "$BB" ] && ok || bad "o9 the existing branch moved"
[ -s "$T/pr.log" ] && bad "o8/o9 a PR call was made" || ok

# ── o10 / o11: nothing to do, and a malformed section ───────────────────────
for p in p-present p-hand p-nofile; do
  out=$(RRS open "$p" --push 2>&1); rc=$?
  [ "$rc" -eq 0 ] && grep -q "^$p NOCHANGE" <<<"$out" && ok || bad "o10 open $p: rc=$rc $out"
  [ -z "$(origin_ref "$p" "$BR")" ] && ok || bad "o10 open $p pushed a branch"
done
out=$(RRS open p-malformed --push 2>&1); rc=$?
[ "$rc" -eq 3 ] && ok || bad "o11 malformed rc=$rc, want 3: $out"
[ -z "$(origin_ref p-malformed "$BR")" ] && ok || bad "o11 a malformed file was pushed"
[ -s "$T/pr.log" ] && bad "o10/o11 a PR call was made" || ok

# ── o12: the PR create fails after the push ─────────────────────────────────
fixture p-nopr "$(printf '# N\n')"
use_conf "$ALL p-nopr"
: > "$H/logs/ALERTS.log"
out=$(STUB_PR_FAIL=1 RRS open p-nopr --push 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok || bad "o12 rc=$rc, want 1: $out"
grep -q "p-nopr.*$BR" "$H/logs/ALERTS.log" && ok || bad "o12 the ALERTS line does not name the branch: $(cat "$H/logs/ALERTS.log")"
[ -n "$(origin_ref p-nopr "$BR")" ] && ok || bad "o12 the branch is not on the origin"
# the next run refuses on the branch, it does not push again
out=$(RRS open p-nopr --push 2>&1); rc=$?
[ "$rc" -eq 3 ] && ok || bad "o12 the next run rc=$rc, want 3: $out"

# ── usage ───────────────────────────────────────────────────────────────────
RRS >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "usage: no verb is not rc 2"
RRS check >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "usage: check with no target is not rc 2"
RRS open p-missing --force >/dev/null 2>&1; [ $? -eq 2 ] && ok || bad "usage: an unknown flag is not rc 2"

echo "repo-rule-section: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
