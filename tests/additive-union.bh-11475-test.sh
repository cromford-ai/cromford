#!/bin/bash
# tests/additive-union.bh-11475-test.sh — BH-11475 (C1 of BH-11156, item 5 of
# BH-10004): a fix round keeps both sides of an add-only conflict on a path of
# the additive list, and calls no agent when that conflict was its only work.
#
#   U1-U3   docs/API.md, changelog.d/a.md, docs/DATABASE.md (3+1 lines): both
#           sides kept, one merge commit, rc 0, the sha on stdout
#   U4-U10  refused, markers kept: a.txt (not listed), prisma/schema.prisma,
#           a changed line, a deleted line, a mixed set (nothing written),
#           add/add, binary
#   U11     both sides add the same line: kept (once, as git merges it);
#           a line one side adds twice: both copies kept
#   U12     BR_ADDITIVE_UNION=0 and a bad value: off
#   U13     PLAN_OVERLAP_ADDITIVE_FILES drives the list (custom entry; `off`)
#   U14     brau_skip_agent: rc 0 only for HEAD == union sha and an empty brief
#   U15     the merge commit fails (hook): rc 1, the conflict and markers back
#   U16     a conflicted set that is not the tree's own: refused
#   U17-U18 no merge in progress, an empty set: refused
#   N1      docs/API.md.bak and docs/APIs.md are not docs/API.md
#   P1      the merge commit carries the author pin the caller exports
#   K1      the knob row default 1 == the code fallback; read_in names the fragment
#   S1      the driver: 8555 lines, one guarded brau_union call, render in sync
#   S2      the skip arm passes "$brief" and is the first arm of the brvb_agent_done if
#   D1      the empty-brief terminal is spared only when brau_head is set
#   E1-E6   the REAL bin/blocked-resolver.sh --fix-here over a real local git:
#           E1 add-only docs/API.md conflict, empty brief: no agent call, pushed,
#              both lines on origin, record `fix-round-conflict ok`
#           E2 the same with a posted review finding: the agent runs, its prompt
#              has the finding and no conflict paragraph
#           E3 a union round whose verify is red: not pushed, `failed` row
#           E4 a conflict on a path not on the list: the agent gets the
#              conflict paragraph, as before
#           E5 a red-checks brief part on the head: the agent runs with
#              RED ON THIS HEAD and no conflict paragraph
#           E6 the last round's CI-local findings: the agent runs with them
# Run from anywhere (exit 0 = all pass). No network: the remote is a bare repo
# under $T and agent-call.sh is a stub.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
FRAG="$DIR/bin/blocked-resolver.d/bh-11475-additive-union.sh"
DRIVER="$DIR/bin/blocked-resolver.sh"
DFRAG="$DIR/config/blocked-resolver.d/5200-br-preflight-after-push.txt"
KNOB="$DIR/catalog/lanes.d/blocked-resolver.knobs.d/BR_ADDITIVE_UNION.json"
if [ ! -f "$FRAG" ] || ! bash -n "$FRAG" 2>/dev/null; then
  echo "FAIL: additive-union: bin/blocked-resolver.d/bh-11475-additive-union.sh does not exist or does not parse"
  exit 1
fi
unset BR_ADDITIVE_UNION PLAN_OVERLAP_ADDITIVE_FILES _AO_LIST_SET _AO_LIST
export HARNESS_ENV_DIR="$T/env"; mkdir -p "$HARNESS_ENV_DIR"
export GIT_CONFIG_GLOBAL="$T/gitconfig"; printf '[user]\n\tname = t\n\temail = t@t\n' > "$GIT_CONFIG_GLOBAL"
export GIT_CONFIG_NOSYSTEM=1

# ── U: brau_union on scratch repos ──────────────────────────────────────────
# MK <name> — reads `path|base|ours|theirs` lines (printf %b; `-` = absent),
# commits base, ours on main, theirs on `other`, and merges other into main.
MK() {
  R="$T/u/$1"; scratch_rm "$R" || exit 1; git init -q -b main "$R"
  local f b o t spec; spec=$(cat)
  while IFS='|' read -r f b o t; do
    [ -n "$f" ] || continue; mkdir -p "$R/$(dirname "$f")"
    [ "$b" = - ] || printf '%b' "$b" > "$R/$f"
  done <<<"$spec"
  printf 'seed\n' > "$R/seed.txt"; git -C "$R" add -A; git -C "$R" commit -qm base
  git -C "$R" branch other
  while IFS='|' read -r f b o t; do
    [ -n "$f" ] || continue
    if [ "$o" = - ]; then git -C "$R" rm -q "$f"; else mkdir -p "$R/$(dirname "$f")"; printf '%b' "$o" > "$R/$f"; fi
  done <<<"$spec"
  git -C "$R" add -A; git -C "$R" commit -qm ours
  git -C "$R" checkout -q other
  while IFS='|' read -r f b o t; do
    [ -n "$f" ] || continue
    if [ "$t" = - ]; then git -C "$R" rm -q "$f"; else mkdir -p "$R/$(dirname "$f")"; printf '%b' "$t" > "$R/$f"; fi
  done <<<"$spec"
  git -C "$R" add -A; git -C "$R" commit -qm theirs
  git -C "$R" checkout -q main
  git -C "$R" merge --no-edit other >/dev/null 2>&1 && echo "note: $1 merged clean"
  return 0
}
UC() { git -C "$R" diff --name-only --diff-filter=U; }
# BU [<conflicts>] — the real fragment in a clean subshell; stdout = its stdout, rc = its rc
BU() {
  local c; if [ "$#" -gt 0 ]; then c="$1"; else c=$(UC); fi
  ( H="$DIR"; say() { printf '%s\n' "$*" >> "$T/say.log"; }
    . "$FRAG" || exit 9
    brau_union tproj k1 conflict-unresolvable "$R" "$c" )
}
UNIONED() { # UNIONED <rc> <out> — merged, HEAD is a 2-parent commit == out, no unmerged path
  [ "$1" = 0 ] && [ "$2" = "$(git -C "$R" rev-parse HEAD)" ] && [ -z "$(UC)" ] \
    && [ "$(git -C "$R" rev-list --parents -1 HEAD | wc -w)" = 3 ]
}
KEPT() { # KEPT <rc> <out> <path> — refused: rc 1, no stdout, the path still unmerged with markers
  [ "$1" = 1 ] && [ -z "$2" ] && UC | grep -qxF "$3" && grep -q '^<<<<<<<' "$R/$3" \
    && git -C "$R" rev-parse -q --verify MERGE_HEAD >/dev/null
}

MK u1 <<'EOF'
docs/API.md|# API\n- GET /a\n|# API\n- GET /a\n- GET /ours\n|# API\n- GET /a\n- GET /theirs\n
EOF
out=$(BU); rc=$?
UNIONED "$rc" "$out" && [ "$(cat "$R/docs/API.md")" = "$(printf '# API\n- GET /a\n- GET /ours\n- GET /theirs')" ] \
  && ok || bad "U1 docs/API.md both append: rc=$rc out=$out; $(cat "$R/docs/API.md")"
grep -q 'kept both sides of docs/API.md' "$T/say.log" && ok || bad "U1 the say line names the path"

MK u2 <<'EOF'
changelog.d/a.md|one\n|one\nours\n|one\ntheirs\n
EOF
out=$(BU); rc=$?
UNIONED "$rc" "$out" && grep -qx ours "$R/changelog.d/a.md" && grep -qx theirs "$R/changelog.d/a.md" && ok || bad "U2 changelog.d/a.md: rc=$rc"

MK u3 <<'EOF'
docs/DATABASE.md|# DB\n|# DB\no1\no2\no3\n|# DB\nt1\n
EOF
out=$(BU); rc=$?
UNIONED "$rc" "$out" && [ "$(wc -l < "$R/docs/DATABASE.md")" = 5 ] && ok || bad "U3 docs/DATABASE.md 3+1 lines: rc=$rc; $(cat "$R/docs/DATABASE.md")"

MK u4 <<'EOF'
a.txt|one\n|one\nours\n|one\ntheirs\n
EOF
out=$(BU); rc=$?; KEPT "$rc" "$out" a.txt && ok || bad "U4 a.txt (not on the list) refused: rc=$rc"

MK u5 <<'EOF'
prisma/schema.prisma|model A {\n}\n|model A {\n}\nmodel B {\n}\n|model A {\n}\nmodel C {\n}\n
EOF
out=$(BU); rc=$?; KEPT "$rc" "$out" prisma/schema.prisma && ok || bad "U5 schema.prisma refused: rc=$rc"

MK u6 <<'EOF'
docs/API.md|a\nb\n|a\nB changed\nours\n|a\nb\ntheirs\n
EOF
: > "$T/say.log"; out=$(BU); rc=$?; KEPT "$rc" "$out" docs/API.md && grep -q 'this branch changed or deleted a line' "$T/say.log" && ok || bad "U6 a changed line refused by the add-only check: rc=$rc; $(cat "$T/say.log")"

MK u7 <<'EOF'
docs/API.md|a\nb\n|a\n|a\nb\ntheirs\n
EOF
: > "$T/say.log"; out=$(BU); rc=$?; KEPT "$rc" "$out" docs/API.md && grep -q 'this branch changed or deleted a line' "$T/say.log" && ok || bad "U7 a deleted line refused by the add-only check: rc=$rc; $(cat "$T/say.log")"

MK u8 <<'EOF'
docs/API.md|a\n|a\nours\n|a\ntheirs\n
a.txt|one\n|one\nours\n|one\ntheirs\n
EOF
out=$(BU); rc=$?
KEPT "$rc" "$out" docs/API.md && KEPT "$rc" "$out" a.txt && ok || bad "U8 a mixed set: nothing written, both still conflicted: rc=$rc"

: > "$T/ALERTS.log"
MK u9 <<'EOF'
docs/API.md|-|ours\n|theirs\n
EOF
out=$(BU); rc=$?
[ "$rc" = 1 ] && [ -z "$out" ] && UC | grep -qxF docs/API.md && ok || bad "U9 add/add refused: rc=$rc"
[ ! -s "$T/ALERTS.log" ] && grep -q 'not a 3-stage conflict' "$T/say.log" && ok || bad "U9 a refusal is one say line, no alert"

MK u10 <<'EOF'
docs/API.md|a\0b\n|a\0b\nours\n|a\0b\ntheirs\n
EOF
out=$(BU); rc=$?
[ "$rc" = 1 ] && [ -z "$out" ] && UC | grep -qxF docs/API.md && ok || bad "U10 binary refused: rc=$rc"

# U11: both sides add the same line, then each its own. git's diff3 sees the
# identical add as common (git's own clean merge keeps one copy too), so the
# union keeps it once and keeps both own lines: nothing lost, nothing invented.
MK u11 <<'EOF'
docs/API.md|a\n|a\nsame\nours\n|a\nsame\ntheirs\n
EOF
out=$(BU); rc=$?
UNIONED "$rc" "$out" && [ "$(grep -cx same "$R/docs/API.md")" -ge 1 ] && grep -qx ours "$R/docs/API.md" && grep -qx theirs "$R/docs/API.md" \
  && ok || bad "U11 the same line added on both sides is kept: rc=$rc; $(cat "$R/docs/API.md")"
# U11b: one side adds a line twice: both copies kept (the count check).
MK u11b <<'EOF'
docs/API.md|a\n|a\ndup\ndup\n|a\ntheirs\n
EOF
out=$(BU); rc=$?
UNIONED "$rc" "$out" && [ "$(grep -cx dup "$R/docs/API.md")" = 2 ] && grep -qx theirs "$R/docs/API.md" \
  && ok || bad "U11b a line one side adds twice is kept twice: rc=$rc; $(cat "$R/docs/API.md")"

MK u12 <<'EOF'
docs/API.md|a\n|a\nours\n|a\ntheirs\n
EOF
out=$(BR_ADDITIVE_UNION=0 BU); rc=$?; KEPT "$rc" "$out" docs/API.md && ok || bad "U12 BR_ADDITIVE_UNION=0 is off: rc=$rc"
out=$(BR_ADDITIVE_UNION=yes BU); rc=$?; KEPT "$rc" "$out" docs/API.md && ok || bad "U12 a bad knob value is off: rc=$rc"
out=$(BR_ADDITIVE_UNION=1 BU); rc=$?; UNIONED "$rc" "$out" && ok || bad "U12 BR_ADDITIVE_UNION=1 is on: rc=$rc"

MK u13 <<'EOF'
docs/x.md|a\n|a\nours\n|a\ntheirs\n
EOF
out=$(BU); rc=$?; KEPT "$rc" "$out" docs/x.md && ok || bad "U13 docs/x.md is not on the default list: rc=$rc"
out=$(PLAN_OVERLAP_ADDITIVE_FILES='docs/x.md' BU); rc=$?; UNIONED "$rc" "$out" && ok || bad "U13 the list knob adds docs/x.md: rc=$rc"
MK u13b <<'EOF'
docs/API.md|a\n|a\nours\n|a\ntheirs\n
EOF
out=$(PLAN_OVERLAP_ADDITIVE_FILES='docs/x.md' BU); rc=$?; KEPT "$rc" "$out" docs/API.md && ok || bad "U13 a custom list drops docs/API.md: rc=$rc"
out=$(PLAN_OVERLAP_ADDITIVE_FILES=off BU); rc=$?; KEPT "$rc" "$out" docs/API.md && ok || bad "U13 list off: rc=$rc"

# U14 — brau_skip_agent
SK() { ( say() { :; }; . "$FRAG"; brau_skip_agent tproj k1 "$1" "$2" "$3" "$4" ); }
MK u14 <<'EOF'
docs/API.md|a\n|a\nours\n|a\ntheirs\n
EOF
U14H=$(BU); U14R=$R
SK conflict-unresolvable "$U14R" "$U14H" "" && ok || bad "U14 union sha == HEAD, empty brief: skip (conflict-unresolvable)"
SK rebase-gate-red "$U14R" "$U14H" "" && ok || bad "U14 union sha == HEAD, empty brief: skip (rebase-gate-red)"
SK conflict-unresolvable "$U14R" "$U14H" $'\n\n  \t\n' && ok || bad "U14 a white-space brief is empty: skip"
! SK conflict-unresolvable "$U14R" "$U14H" $'\n\nREVIEW FINDINGS AS POSTED ON THE PR:\nfix x' && ok || bad "U14 a review finding: no skip"
! SK conflict-unresolvable "$U14R" "$U14H" $'\n\nRED ON THIS HEAD AND ON THE HEAD BEFORE IT. THE CHECKS THAT FAILED ON THIS HEAD:\nlint' && ok || bad "U14 a red-checks part alone: no skip"
! SK conflict-unresolvable "$U14R" "$(git -C "$T/u/u13b" rev-parse HEAD)" "" && ok || bad "U14 a sha from another tree: no skip"
! SK conflict-unresolvable "$U14R" "" "" && ok || bad "U14 an empty sha: no skip"
! SK conflict-unresolvable "" "$U14H" "" && ok || bad "U14 an empty wt: no skip"

# U15 — the merge commit fails: the conflict comes back
MK u15 <<'EOF'
docs/API.md|a\n|a\nours\n|a\ntheirs\n
EOF
printf '#!/bin/sh\nexit 1\n' > "$R/.git/hooks/pre-commit"; chmod +x "$R/.git/hooks/pre-commit"
printf '#!/bin/sh\nexit 1\n' > "$R/.git/hooks/pre-merge-commit"; chmod +x "$R/.git/hooks/pre-merge-commit"
H0=$(git -C "$R" rev-parse HEAD)
out=$(BU); rc=$?
KEPT "$rc" "$out" docs/API.md && [ "$(git -C "$R" rev-parse HEAD)" = "$H0" ] && ok || bad "U15 a failed commit restores the conflict and markers: rc=$rc; $(UC); $(head -3 "$R/docs/API.md")"

# U16 — the set handed in is not the tree's
MK u16 <<'EOF'
docs/API.md|a\n|a\nours\n|a\ntheirs\n
a.txt|one\n|one\nours\n|one\ntheirs\n
EOF
out=$(BU docs/API.md); rc=$?; KEPT "$rc" "$out" docs/API.md && ok || bad "U16 a partial set handed in: refused: rc=$rc"

# U17 / U18
MK u17 <<'EOF'
docs/API.md|a\n|a\nours\n|a\ntheirs\n
EOF
git -C "$R" merge --abort
out=$(BU docs/API.md); rc=$?; [ "$rc" = 1 ] && [ -z "$out" ] && ok || bad "U17 no merge in progress: refused"
MK u18 <<'EOF'
docs/API.md|a\n|a\nours\n|a\ntheirs\n
EOF
out=$(BU ""); rc=$?; KEPT "$rc" "$out" docs/API.md && ok || bad "U18 an empty set: refused"

# N1
MK n1 <<'EOF'
docs/API.md.bak|a\n|a\nours\n|a\ntheirs\n
EOF
out=$(BU); rc=$?; KEPT "$rc" "$out" docs/API.md.bak && ok || bad "N1 docs/API.md.bak is not docs/API.md"
MK n1b <<'EOF'
docs/APIs.md|a\n|a\nours\n|a\ntheirs\n
EOF
out=$(BU); rc=$?; KEPT "$rc" "$out" docs/APIs.md && ok || bad "N1 docs/APIs.md is not docs/API.md"

# P1 — the author pin the caller exports is the merge commit's author and committer
MK p1 <<'EOF'
docs/API.md|a\n|a\nours\n|a\ntheirs\n
EOF
out=$(GIT_AUTHOR_NAME=pin GIT_AUTHOR_EMAIL=pin@box GIT_COMMITTER_NAME=pin GIT_COMMITTER_EMAIL=pin@box BU); rc=$?
[ "$rc" = 0 ] && [ "$(git -C "$R" log -1 --format='%ae %ce')" = "pin@box pin@box" ] && ok || bad "P1 the merge commit carries the pin: $(git -C "$R" log -1 --format='%ae %ce')"

# ── K / S / D: the knob row and the wiring ──────────────────────────────────
jq -e '.env == "BR_ADDITIVE_UNION" and .default == 1 and .min == 0 and .max == 1 and .read_in == "bin/blocked-resolver.d/bh-11475-additive-union.sh"' "$KNOB" >/dev/null 2>&1 \
  && grep -qF '"${BR_ADDITIVE_UNION:-1}"' "$FRAG" && ok || bad "K1 the knob row (default 1) and the code fallback 1"
[ "$(wc -l < "$DRIVER")" -le 8555 ] && ok || bad "S1 the driver is over its 8555-line cap: $(wc -l < "$DRIVER")"
[ "$(grep -c 'command -v brau_union >/dev/null 2>&1 && brau_head=' "$DRIVER")" = 1 ] \
  && [ "$(grep -c 'command -v brau_union >/dev/null 2>&1 && brau_head=' "$DFRAG")" = 1 ] && ok || bad "S1 one guarded brau_union call, in the fragment and the render"
grep -qF 'command -v brau_skip_agent >/dev/null 2>&1 && brau_skip_agent "$p" "$rkey" "$reason" "$wt" "${brau_head:-}" "$brief"; then :; elif command -v brvb_agent_done' "$DRIVER" \
  && ! grep -q 'brau_skip_agent.*"\$findings"' "$DRIVER" && ok || bad "S2 the skip arm passes \"\$brief\" and is the first arm of the brvb_agent_done if"
grep -qF 'if [ -z "$brief" ] && [ -z "$brau_head" ]; then' "$DRIVER" && ok || bad "D1 the empty-brief terminal is spared only by a union commit"

# ── E: the real --fix-here ──────────────────────────────────────────────────
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
H="$T/h"
mkdir -p "$H/bin" "$H/prompts/fix-round.d"
cp "$DIR/bin/blocked-resolver.sh" "$DIR/bin/fly-pool.sh" "$DIR/bin/merge-sweep.sh" \
   "$DIR/bin/merge-conductor.sh" "$DIR/bin/fleet-conf.sh" "$DIR/bin/project-of.sh" \
   "$DIR/bin/box-for.sh" "$H/bin/" || exit 1
fx_br_harness "$DIR" "$T" || exit 1
# fx_br_harness runs br_modules_install, so bin/lib/br/ travels with the copy.
[ -d "$H/bin/lib/br" ] || { echo "FAIL: setup: bin/lib/br/ was not installed beside the copied lane"; exit 1; }
for lib in bin/lib/hub-box.sh bin/lib/heartbeat.sh bin/lib/lane-gate.sh bin/lib/mc-stuck-timers.sh bin/lib/additive-overlap.sh; do
  scratch_install_closure "$lib" "$H" >/dev/null || { echo "FAIL: closure of $lib"; exit 1; }
done
cp "$FRAG" "$H/bin/blocked-resolver.d/" || exit 1
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
mrs_fixture "$H" tproj
[ -f "$DIR/prompts/fix-round.d/conflict.md" ] && cp "$DIR/prompts/fix-round.d/conflict.md" "$H/prompts/fix-round.d/"
fx_br_ladder_git "$DIR" "$T" || exit 1
unset HARNESS_ENV_DIR
export GIT_CONFIG_GLOBAL="$T/gitconfig"

# The scenario repo: docs/API.md on main, branches off it, then main appends.
S="$T/seed"
git -C "$S" checkout -q main; git -C "$S" pull -q origin main 2>/dev/null
mkdir -p "$S/docs"; printf '# API\n- GET /base\n' > "$S/docs/API.md"
git -C "$S" add -A; git -C "$S" commit -qm "docs: API"; git -C "$S" push -q origin main
AB() { # AB <branch> <api line> [<extra file> <content>]
  git -C "$S" checkout -q -b "$1" main
  printf '%s\n' "$2" >> "$S/docs/API.md"
  [ -n "${3:-}" ] && printf '%b' "$4" > "$S/$3"
  git -C "$S" add -A; git -C "$S" commit -qm "work on $1"; git -C "$S" push -q origin "$1"
  git -C "$S" checkout -q main
}
AB ticket/au-1 '- GET /e1-branch'
AB ticket/au-2 '- GET /e2-branch'
AB ticket/au-3 '- GET /e3-branch' package.json '{"scripts":{"typecheck":"exit 1"}}\n'
git -C "$S" checkout -q -b ticket/au-4 main; printf 'au-4 branch line\n' >> "$S/a.txt"
git -C "$S" commit -qam "work on au-4"; git -C "$S" push -q origin ticket/au-4; git -C "$S" checkout -q main
AB ticket/au-5 '- GET /e5-branch'
AB ticket/au-6 '- GET /e6-branch'
printf -- '- GET /main-line\n' >> "$S/docs/API.md"; printf 'main line for au-4\n' >> "$S/a.txt"
git -C "$S" commit -qam "main appends"; git -C "$S" push -q origin main
git -C "$T/repos/tproj" fetch -q origin

cat > "$H/bin/agent-call.sh" <<AGENT
#!/bin/bash
printf 'call\n' >> "$T/agent-calls"
printf '%s' "\$6" > "$T/prompt.txt"
exit 0
AGENT
chmod +x "$H/bin/agent-call.sh"

PR91="https://github.com/o/tproj/pull/91"
LOGF="$H/logs/blocked-resolver.log"
FIXHERE() { # FIXHERE <reason> — one round; stdout to $T/out.txt, the record back to $T/rec-in.json
  ( HARNESS="$H" FLEET_CONF="$H/fleet.conf" REPOS_ROOT="$T/repos" BOX_NAME=box-tproj \
    bash "$H/bin/blocked-resolver.sh" --fix-here tproj au-1 "$1" "$PR91" - - < "$T/rec-in.json" ) >"$T/out.txt" 2>>"$T/run.log"
  local r; r=$(sed -n 's/^FIX_RECORD //p' "$T/out.txt" | base64 -d 2>/dev/null)
  [ -n "$r" ] && printf '%s' "$r" > "$T/rec-in.json"
}
RESET() { # RESET <branch> [<findings>]
  scratch_rm "$H/state/blocked-resolver"; scratch_rm "$H/tmp/brfix"; scratch_rm "$H/state/merge-conductor/red-checks"
  : > "$LOGF"; rm -f "$T/prompt.txt" "$T/out.txt" "$T/agent-calls"
  git -C "$T/repos/tproj" worktree prune >/dev/null 2>&1
  git -C "$T/repos/tproj" for-each-ref --format='%(refname:short)' refs/heads/brfix/ \
    | while read -r b; do git -C "$T/repos/tproj" branch -D "$b" >/dev/null 2>&1; done
  printf '%s\n' "$1" > "$T/prbranch"; osha "$1" | tr -d '\n' > "$T/prhead"; printf 'main\n' > "$T/prbase"
  printf '%s\n' "${2:-conductor: conflict-unresolvable}" > "$T/findings"
  jq -nc '{project:"tproj",rkey:"au-1",fixrounds:0,rebuilds:0,mechanicals:1,outcome:"",attempts:[]}' > "$T/rec-in.json"
}
details() { jq -r '.attempts[] | select(.action == "fix-round" or .action == "fix-round-noop") | .detail' "$T/rec-in.json" 2>/dev/null; }
calls() { [ -f "$T/agent-calls" ] && grep -c . "$T/agent-calls" || echo 0; }
result() { sed -n 's/^FIX_RESULT //p' "$T/out.txt" | tail -1; }
ORIGIN_API() { git -C "$T/origin.git" show "$1:docs/API.md" 2>/dev/null; }

# E1 — empty brief: no agent call, pushed, both lines on origin
RESET ticket/au-1
C0=$(osha ticket/au-1)
FIXHERE conflict-unresolvable
[ "$(calls)" = 0 ] && ok || bad "E1 no agent call (calls=$(calls); log: $(tail -5 "$LOGF"))"
[ "$(osha ticket/au-1)" != "$C0" ] && ORIGIN_API ticket/au-1 | grep -qx -- '- GET /e1-branch' && ORIGIN_API ticket/au-1 | grep -qx -- '- GET /main-line' \
  && ok || bad "E1 the union is pushed with both lines (log: $(tail -5 "$LOGF"))"
[ "$(git -C "$T/origin.git" rev-list --parents -1 ticket/au-1 | wc -w)" = 3 ] && ok || bad "E1 the pushed head is the merge commit"
details | grep -q 'fix-round-conflict ok' && [ "$(result)" = done ] && ok || bad "E1 the record says fix-round-conflict ok, result done (details: $(details | tr '\n' '|'); result $(result))"
grep -q 'no agent call' "$LOGF" && grep -q 'kept both sides of docs/API.md' "$LOGF" && ok || bad "E1 the log says why"

# E2 — a posted review finding: the agent runs on top of the union
RESET ticket/au-2 'Head-bound harness re-review: BLOCK. Finding: the E2 route is unauthenticated.'
FIXHERE conflict-unresolvable
[ "$(calls)" = 1 ] && grep -qF 'the E2 route is unauthenticated' "$T/prompt.txt" 2>/dev/null && ! grep -qF 'THESE PATHS ARE CONFLICTED' "$T/prompt.txt" \
  && ok || bad "E2 the agent runs with the finding and no conflict paragraph (calls=$(calls); log: $(tail -4 "$LOGF"))"
ORIGIN_API ticket/au-2 | grep -qx -- '- GET /main-line' && ok || bad "E2 the union commit under the agent's round is pushed"

# E3 — a red verify on a union round: not pushed
RESET ticket/au-3
C0=$(osha ticket/au-3)
FIXHERE conflict-unresolvable
[ "$(calls)" = 0 ] && [ "$(osha ticket/au-3)" = "$C0" ] && details | grep -q 'fix-round-conflict failed' \
  && ok || bad "E3 a red verify does not push: calls=$(calls); details: $(details | tr '\n' '|')"

# E4 — not on the list: the agent gets the conflict as before
RESET ticket/au-4
FIXHERE conflict-unresolvable
[ "$(calls)" = 1 ] && grep -qF 'THESE PATHS ARE CONFLICTED' "$T/prompt.txt" 2>/dev/null && grep -qx 'a.txt' "$T/prompt.txt" \
  && ok || bad "E4 a.txt goes to the agent with the conflict paragraph (calls=$(calls))"

# E5 — red checks on the head: the agent runs with that part
RESET ticket/au-5
mkdir -p "$H/state/merge-conductor/red-checks"
printf '%s\nlint (shellcheck)\n' "$(osha ticket/au-5)" > "$H/state/merge-conductor/red-checks/o_tproj_91"
FIXHERE conflict-unresolvable
[ "$(calls)" = 1 ] && grep -qF 'RED ON THIS HEAD' "$T/prompt.txt" 2>/dev/null && ! grep -qF 'THESE PATHS ARE CONFLICTED' "$T/prompt.txt" \
  && ok || bad "E5 a red-checks part keeps the agent call (calls=$(calls); log: $(tail -4 "$LOGF"))"
[ "$(git -C "$T/origin.git" rev-list --parents -1 ticket/au-5 | wc -w)" = 3 ] && ORIGIN_API ticket/au-5 | grep -qx -- '- GET /e5-branch' \
  && ORIGIN_API ticket/au-5 | grep -qx -- '- GET /main-line' && ok || bad "E5 the branch holds the union merge with both lines"

# E6 — the last round's CI-local findings: the agent runs with them
RESET ticket/au-6
mkdir -p "$H/state/blocked-resolver/tproj/au-1.ci-local"
printf 'CI-LOCAL shellcheck: bin/x.sh:3 E6-LINT-LINE\n' > "$H/state/blocked-resolver/tproj/au-1.ci-local/findings.txt"
FIXHERE conflict-unresolvable
[ "$(calls)" = 1 ] && grep -qF 'E6-LINT-LINE' "$T/prompt.txt" 2>/dev/null && ok || bad "E6 a CI-local lint part keeps the agent call (calls=$(calls))"

echo "additive-union.bh-11475: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
