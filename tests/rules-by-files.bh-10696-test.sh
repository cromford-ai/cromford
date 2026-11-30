#!/bin/bash
# tests/rules-by-files.bh-10696-test.sh — bin/lib/rules-by-files.sh gives a stage only the
# build-discipline sections its files need, and never fewer than the `always` set (BH-10696).
#   S1   worker/jobs/src/x.js: every always section and the worker sections; no sql-only or
#        console-ui-only section (real dir, and a 4-fragment fixture dir)
#   S2   one .sql file: the sql sections (fixture, and D20/D28 on the real dir)
#   S3   EXECUTE with 2 shell files: included bytes under 60% of the full bytes; left-out names
#        d1- and d23-; the selected file minus its first line is the included bytes
#   S4   selected mode: the prompt points at $BUILD/rules/build-discipline.execute.md, which is
#        line 1 (the full path) plus exactly the included bodies
#   S5   no list file, a blank-only list: prompt unchanged, mode=all:no-files
#   S6   a selector that exits 1: prompt unchanged, mode=all:selector-rc1
#   S7   $BUILD/rules cannot be made: prompt unchanged, mode=all:write-failed
#   S8   the log line fields parse; n + count(left-out) = m
#   S9   the production blocks in bin/lib/rb/execute.sh (execute, resume) and
#        bin/lib/rb/review.sh run against stubs and call the selector with the right files
#   S10  a selection that misses an always section: all sections; a CRLF list keeps the always set
#   S11  RULES_BY_FILES=0: the rendered execute prompt keeps its bytes (and equals the merge
#        base's render), no log line
#   S12  rbf_glob_re: includes and near misses; header grammar
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

LIB="$DIR/bin/lib/rules-by-files.sh"
# shellcheck source=../bin/lib/rules-by-files.sh
. "$LIB" || { echo "FAIL: cannot source $LIB"; exit 1; }
REALD="$DIR/prompts/build-discipline.d"
STAMP() { echo 2026-11-29T00:00:00Z; }
RESULT() { :; }
PROJECT=fixture-proj; KEY=FX-1

# A harness root with the real fragments and render (copied: the selector reads $HARNESS).
H="$T/h"; mkdir -p "$H/prompts"
cp -R "$REALD" "$H/prompts/build-discipline.d"
cp "$DIR/prompts/build-discipline.md" "$H/prompts/build-discipline.md"
export HARNESS="$H"; unset H_ 2>/dev/null || :

# frag_of <dir> <slug-prefix> -> the one fragment whose slug starts with <prefix>
frag_of() { local f; for f in "$1"/[0-9][0-9][0-9][0-9]-"$2"*.md; do [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }; done; return 1; }
in_sel()  { grep -qxF -- "$2" <<<"$1"; }
always_of() { local f h; for f in "$1"/[0-9][0-9][0-9][0-9]-*.md; do IFS= read -r h < "$f"; [ "$h" = 'applies: always' ] && printf '%s\n' "$f"; done; }
body() { tail -n +2 -- "$1"; }

newbuild() { BUILD="$T/build-$1"; scratch_rm "$BUILD"; mkdir -p "$BUILD"; export BUILD; }
logline() { grep -h 'RULES_BY_FILES ' "$BUILD/pipeline.log" 2>/dev/null | tail -n 1; }
field() { sed -n "s/.* $2=\\([^ ]*\\).*/\\1/p" <<<"$1"; }
PFULL='Read /root/harness/prompts/build-discipline.md and self-check against it.'

# A 4-fragment fixture dir.
FX="$T/fx"; mkdir -p "$FX"
printf 'applies: always\nALWAYS\n' > "$FX/0100-always.md"
printf 'applies: worker/**\nWORKER\n' > "$FX/0200-worker.md"
printf 'applies: **/*.sql\nSQL\n' > "$FX/0300-sql.md"
printf 'applies: console-ui/**\nCONSOLE\n' > "$FX/0400-console.md"
printf 'not a fragment\n' > "$FX/README.md"

# ================================ S1 ================================
printf 'worker/jobs/src/x.js\n' > "$T/l-worker"
SEL=$(rbf_select "$FX" "$T/l-worker"); rc=$?
[ "$rc" = 0 ] && ok || bad "S1: rbf_select rc=$rc"
[ "$SEL" = "$FX/0100-always.md"$'\n'"$FX/0200-worker.md" ] && ok || bad "S1: fixture selection must be always+worker, got [$SEL]"
SEL=$(rbf_select "$REALD" "$T/l-worker"); rc=$?
[ "$rc" = 0 ] && ok || bad "S1: real rbf_select rc=$rc"
miss=0; while IFS= read -r f; do in_sel "$SEL" "$f" || { miss=1; bad "S1: always fragment $f missing"; }; done < <(always_of "$REALD")
[ "$miss" = 0 ] && ok
for s in d14- d16- d20- d28-; do f=$(frag_of "$REALD" "$s") && in_sel "$SEL" "$f" && ok || bad "S1: worker file must include $s"; done
for s in d22- d23- d24- d39- d40- d1- d43-; do f=$(frag_of "$REALD" "$s") && ! in_sel "$SEL" "$f" && ok || bad "S1: worker file must leave out $s"; done
# No fragment whose globs are all sql-type or console-ui-type sneaks in.
for f in "$REALD"/[0-9][0-9][0-9][0-9]-*.md; do
  IFS= read -r h < "$f"; [ "$h" = 'applies: always' ] && continue
  read -r -a gl <<<"${h#applies: }"
  only=1; for g in "${gl[@]}"; do case "$g" in '**/*.sql'|console-ui/**|'**/*.tsx'|'**/*.jsx'|'**/*.css'|components/**|src/app/**|src/components/**|app/**) ;; *) only=0 ;; esac; done
  [ "$only" = 1 ] && in_sel "$SEL" "$f" && bad "S1: sql/console-only fragment $f selected for a worker file"
done
ok

# ================================ S2 ================================
printf 'migrations/0001_x.sql\n' > "$T/l-sql"
SEL=$(rbf_select "$FX" "$T/l-sql")
[ "$SEL" = "$FX/0100-always.md"$'\n'"$FX/0300-sql.md" ] && ok || bad "S2: fixture selection must be always+sql, got [$SEL]"
SEL=$(rbf_select "$REALD" "$T/l-sql")
for s in d20- d28-; do f=$(frag_of "$REALD" "$s") && in_sel "$SEL" "$f" && ok || bad "S2: a .sql file must include $s"; done
f=$(frag_of "$REALD" d23-) && ! in_sel "$SEL" "$f" && ok || bad "S2: a .sql file must leave out d23-"

# ============================ S3 + S4 + S8 ============================
newbuild s3
printf 'bin/x-alpha.sh\nbin/x-beta.sh\n' > "$BUILD/planned-files.txt"
P="$PFULL"
rbf_apply execute P "$BUILD/planned-files.txt"; rc=$?
[ "$rc" = 0 ] && ok || bad "S3: rbf_apply rc=$rc"
L=$(logline)
[ -n "$L" ] && ok || bad "S3: no RULES_BY_FILES line in pipeline.log"
[ "$(field "$L" mode)" = selected ] && ok || bad "S3: mode must be selected, line [$L]"
B=$(field "$L" bytes); inc=${B%/*}; full=${B#*/}
[ -n "$inc" ] && [ "$full" = "$(wc -c < "$H/prompts/build-discipline.md" | tr -d ' ')" ] && ok || bad "S3: full bytes must equal the render size, got [$B]"
[ -n "$inc" ] && [ $((inc * 100)) -lt $((full * 60)) ] && ok || bad "S3: included bytes must be under 60% of full, got $B"
echo "S3: included $B bytes ($((inc * 100 / full))%)"
LO=$(field "$L" left-out)
grep -qE '(^|,)d1-' <<<"$LO" && ok || bad "S3: left-out must name a d1- slug, got [$LO]"
grep -qE '(^|,)d23-' <<<"$LO" && ok || bad "S3: left-out must name a d23- slug, got [$LO]"
OUTF="$BUILD/rules/build-discipline.execute.md"
[ "$(tail -n +2 "$OUTF" | wc -c | tr -d ' ')" = "$inc" ] && ok || bad "S3: the selected file minus line 1 must be $inc bytes"
# S4
case "$P" in *"/root/harness/prompts/build-discipline.md"*) bad "S4: the prompt still names the full path [$P]" ;; *) ok ;; esac
[ "$P" = "Read $OUTF and self-check against it." ] && ok || bad "S4: the prompt must point at $OUTF, got [$P]"
head -n1 "$OUTF" | grep -qF "$H/prompts/build-discipline.md" && ok || bad "S4: line 1 must name the full file"
SEL=$(rbf_select "$H/prompts/build-discipline.d" "$BUILD/planned-files.txt")
{ head -n1 "$OUTF"; while IFS= read -r f; do body "$f"; done <<<"$SEL"; } > "$T/expect-s4"
cmp -s "$T/expect-s4" "$OUTF" && ok || bad "S4: the selected file must be line 1 plus exactly the included bodies"
grep -qF -- '- **D1 Mutation-check' "$OUTF" && bad "S4: an excluded body (D1) is in the selected file" || ok
grep -qF -- '- **D2 At least one test' "$OUTF" && ok || bad "S4: an included body (D2) is missing"
# S8
S=$(field "$L" sections); n=${S%/*}; m=${S#*/}
[ "$(field "$L" stage)" = execute ] && ok || bad "S8: stage= must be execute"
[ "$(field "$L" files)" = 2 ] && ok || bad "S8: files= must be 2"
cnt=$(tr ',' '\n' <<<"$LO" | grep -c .)
[ -n "$n" ] && [ $((n + cnt)) = "$m" ] && ok || bad "S8: n + count(left-out) must be m, got n=$n left=$cnt m=$m"
[ "$m" = "$(ls "$H/prompts/build-discipline.d"/[0-9]*.md | wc -l | tr -d ' ')" ] && ok || bad "S8: m must count every fragment"

# ================================ S5 ================================
newbuild s5a; P="$PFULL"
rbf_apply execute P "$BUILD/no-such-file"
[ "$P" = "$PFULL" ] && ok || bad "S5: a missing list must leave the prompt unchanged"
[ "$(field "$(logline)" mode)" = all:no-files ] && ok || bad "S5: missing list mode, got [$(logline)]"
[ ! -e "$BUILD/rules/build-discipline.execute.md" ] && ok || bad "S5: no selected file on a missing list"
newbuild s5b; P="$PFULL"; printf '\n   \n\n' > "$BUILD/planned-files.txt"
rbf_apply execute P "$BUILD/planned-files.txt"
[ "$P" = "$PFULL" ] && ok || bad "S5: a blank list must leave the prompt unchanged"
L=$(logline)
[ "$(field "$L" mode)" = all:no-files ] && ok || bad "S5: blank list mode, got [$L]"
S=$(field "$L" sections); [ "${S%/*}" = "${S#*/}" ] && ok || bad "S5: all sections must be counted in, got [$S]"

# ================================ S6 ================================
newbuild s6; P="$PFULL"; printf 'bin/x-alpha.sh\n' > "$BUILD/planned-files.txt"
rbf_select() { return 1; }
rbf_apply execute P "$BUILD/planned-files.txt"
[ "$P" = "$PFULL" ] && ok || bad "S6: a failing selector must leave the prompt unchanged"
[ "$(field "$(logline)" mode)" = all:selector-rc1 ] && ok || bad "S6: mode, got [$(logline)]"

# ================================ S10 ================================
newbuild s10; P="$PFULL"; printf 'bin/x-alpha.sh\n' > "$BUILD/planned-files.txt"
DROP=$(frag_of "$H/prompts/build-discipline.d" d2-)
rbf_select() { local f; for f in "$1"/[0-9][0-9][0-9][0-9]-*.md; do [ "$f" = "$DROP" ] || printf '%s\n' "$f"; done; }
rbf_apply execute P "$BUILD/planned-files.txt"
[ "$P" = "$PFULL" ] && ok || bad "S10: a selection without an always section must leave the prompt unchanged"
[ "$(field "$(logline)" mode)" = all:missing-always ] && ok || bad "S10: mode, got [$(logline)]"
. "$LIB" || bad "re-source $LIB"
printf 'db/0003_z.sql\r\n\r\n' > "$T/l-crlf"
SEL=$(rbf_select "$REALD" "$T/l-crlf")
miss=0; while IFS= read -r f; do in_sel "$SEL" "$f" || miss=1; done < <(always_of "$REALD")
[ "$miss" = 0 ] && ok || bad "S10: a CRLF list must keep every always section"
f=$(frag_of "$REALD" d20-) && in_sel "$SEL" "$f" && ok || bad "S10: a CRLF list must still match **/*.sql (CR stripped)"

# ================================ S7 ================================
newbuild s7; P="$PFULL"; printf 'bin/x-alpha.sh\n' > "$BUILD/planned-files.txt"
printf 'a file, so mkdir -p rules fails even as root\n' > "$BUILD/rules"
rbf_apply execute P "$BUILD/planned-files.txt"
[ "$P" = "$PFULL" ] && ok || bad "S7: a failed write must leave the prompt unchanged"
[ "$(field "$(logline)" mode)" = all:write-failed ] && ok || bad "S7: mode, got [$(logline)]"

# not-named and all-match: the prompt stays as it was.
newbuild s7b; P='a prompt that names no rules file'; printf 'bin/x-alpha.sh\n' > "$BUILD/planned-files.txt"
rbf_apply execute P "$BUILD/planned-files.txt"
[ "$P" = 'a prompt that names no rules file' ] && [ "$(field "$(logline)" mode)" = all:not-named ] && ok || bad "S7: not-named, got [$(logline)]"
newbuild s7c; P="$PFULL"
printf 'tests/a.bh-1-test.sh\nconsole-ui/a.tsx\nworker/a.js\ndocs/a.md\nbin/lib/a.sh\ncatalog/ci-suite-durations.tsv\n' > "$BUILD/planned-files.txt"
rbf_apply execute P "$BUILD/planned-files.txt"
[ "$P" = "$PFULL" ] && [ "$(field "$(logline)" mode)" = all:all-match ] && ok || bad "S7: all-match, got [$(logline)]"

# ================================ S9 ================================
xb() { awk -v s="# >>> $2" -v e="# <<< $2" 'index($0,s)==1{f=1;next} index($0,e)==1{exit} f' "$1" > "$3"; }
# execute: the real block, with sp_render and CC stubbed.
newbuild s9e; printf 'bin/x-alpha.sh\nbin/x-beta.sh\n' > "$BUILD/planned-files.txt"
xb "$DIR/bin/lib/rb/execute.sh" 'execute prompt' "$T/exec-block.sh"
grep -q . "$T/exec-block.sh" && ok || bad "S9: no execute prompt block in bin/lib/rb/execute.sh"
(
  sp_render() { printf -v "$2" '%s' "$PFULL"; }
  CC() { printf '%s' "$5" > "$BUILD/cc-prompt.txt"; }
  EXECUTE_MODEL=m
  # shellcheck disable=SC1090
  . "$T/exec-block.sh"
)
[ "$(cat "$BUILD/cc-prompt.txt" 2>/dev/null)" = "Read $BUILD/rules/build-discipline.execute.md and self-check against it." ] \
  && ok || bad "S9: CC execute must get the selected path, got [$(cat "$BUILD/cc-prompt.txt" 2>/dev/null)]"
[ -s "$BUILD/rules/build-discipline.execute.md" ] && ok || bad "S9: the execute block must write the selected file"
# resume: the real lines from ecb_render_resume to ecb_resume_sid, run once in a loop.
newbuild s9r; printf 'bin/x-alpha.sh\n' > "$BUILD/planned-files.txt"
awk '/ecb_render_resume SP_PROMPT_RESUME/{f=1} /EX_SID=\$\(ecb_resume_sid/{exit} f' "$DIR/bin/lib/rb/execute.sh" > "$T/resume-region.sh"
grep -q . "$T/resume-region.sh" && ok || bad "S9: no resume region in bin/lib/rb/execute.sh"
(
  ecb_render_resume() { printf -v "$1" '%s' "$PFULL"; }
  while :; do
    # shellcheck disable=SC1090
    . "$T/resume-region.sh"
    break
  done
  printf '%s' "$SP_PROMPT_RESUME" > "$BUILD/resume-prompt.txt"
)
[ "$(cat "$BUILD/resume-prompt.txt")" = "Read $BUILD/rules/build-discipline.execute-resume.md and self-check against it." ] \
  && ok || bad "S9: the resume prompt must get the selected path, got [$(cat "$BUILD/resume-prompt.txt")]"
grep -q 'stage=execute-resume ' "$BUILD/pipeline.log" && ok || bad "S9: no execute-resume log line"
# review: the real block, with a stub git that prints two names.
newbuild s9v
xb "$DIR/bin/lib/rb/review.sh" 'rules by files' "$T/review-block.sh"
grep -q . "$T/review-block.sh" && ok || bad "S9: no rules by files block in bin/lib/rb/review.sh"
(
  git() { [ "$1" = diff ] && [ "$2" = --name-only ] && [ "$3" = "base-fixture...HEAD" ] && printf 'migrations/0002_y.sql\nworker/jobs/src/y.js\n'; }
  BASE=base-fixture; REVIEW_PROMPT="$PFULL"
  # shellcheck disable=SC1090
  . "$T/review-block.sh"
  printf '%s' "$REVIEW_PROMPT" > "$BUILD/review-prompt.txt"
)
[ "$(cat "$BUILD/rules-review-files.txt")" = $'migrations/0002_y.sql\nworker/jobs/src/y.js' ] && ok || bad "S9: review must list the diff names"
[ "$(cat "$BUILD/review-prompt.txt")" = "Read $BUILD/rules/build-discipline.review.md and self-check against it." ] \
  && ok || bad "S9: the review prompt must get the selected path, got [$(cat "$BUILD/review-prompt.txt")]"
f=$(frag_of "$H/prompts/build-discipline.d" d20-) && grep -qF -- "$(body "$f" | head -n1)" "$BUILD/rules/build-discipline.review.md" \
  && ok || bad "S9: the review selection must hold the sql rule D20"
# review with a failing diff: an empty list, all sections.
newbuild s9f
( git() { return 128; }; BASE=x; REVIEW_PROMPT="$PFULL"; . "$T/review-block.sh"; printf '%s' "$REVIEW_PROMPT" > "$BUILD/review-prompt.txt" )
[ "$(cat "$BUILD/review-prompt.txt")" = "$PFULL" ] && [ "$(field "$(logline)" mode)" = all:no-files ] && ok || bad "S9: a failed diff must give all sections, got [$(logline)]"

# ================================ S11 ================================
newbuild s11; printf 'bin/x-alpha.sh\n' > "$BUILD/planned-files.txt"
. "$DIR/bin/lib/stage-prompt.sh" || bad "S11: source stage-prompt.sh"
KEY=FX-1; TICKET=1; BRANCH=ticket/fx-1; BASE=origin/main
CKPT_RESUME_NOTE=; KIND_EXEC_NOTE=; REROUTE_EXEC_NOTE=
( unset HARNESS; PROJECT=; SP_STAGES_DIR="$DIR/prompts/stages" sp_render execute P0 && printf '%s' "$P0" ) > "$T/p0" || bad "S11: sp_render execute"
P1=$(cat "$T/p0"; printf x); P1=${P1%x}
RULES_BY_FILES=0 rbf_apply execute P1 "$BUILD/planned-files.txt"
printf '%s' "$P1" > "$T/p1"
cmp -s "$T/p0" "$T/p1" && ok || bad "S11: RULES_BY_FILES=0 must leave the execute prompt byte-identical"
[ ! -e "$BUILD/pipeline.log" ] && ok || bad "S11: RULES_BY_FILES=0 must write no log line"
grep -qF /root/harness/prompts/build-discipline.md "$T/p0" && ok || bad "S11: the execute template must name the full rules file"
MB=$(git -C "$DIR" merge-base HEAD origin/main 2>/dev/null) || MB=
if [ -n "$MB" ] && git -C "$DIR" cat-file -e "$MB:prompts/stages/execute.md" 2>/dev/null; then
  mkdir -p "$T/base-stages"; git -C "$DIR" show "$MB:prompts/stages/execute.md" > "$T/base-stages/execute.md"
  ( unset HARNESS; PROJECT=; SP_STAGES_DIR="$T/base-stages" sp_render execute PB && printf '%s' "$PB" ) > "$T/pb"
  cmp -s "$T/p0" "$T/pb" && ok || bad "S11: the knob-off prompt must equal the merge base's render"
else
  echo "S11: note: no merge base with origin/main here; the base-render cmp is skipped"
fi

# ================================ S12 ================================
gm() { local re; re=$(rbf_glob_re "$2"); [[ "$1" =~ $re ]]; }
yes() { gm "$1" "$2" && ok || bad "S12: '$1' must match '$2' (re $(rbf_glob_re "$2"))"; }
no()  { gm "$1" "$2" && bad "S12: '$1' must NOT match '$2' (re $(rbf_glob_re "$2"))" || ok; }
yes worker/jobs/src/x.js 'worker/**'
yes a/b/c.sql '**/*.sql'
yes x.sql '**/*.sql'
yes tests/a.bh-1-test.sh 'tests/**'
yes console-ui-old/a.tsx '**/*.tsx'
yes 'docs/a b/c d.md' '**/*.md'
yes .gitignore '**/.*ignore'
yes a/b.test.ts '**/*.test.*'
no worker 'worker/**'
no bin/x.sh '**/*.sql'
no x.sql.bak '**/*.sql'
no console-ui-old/a.tsx 'console-ui/**'
no bin/lib/a.sh 'bin/*.sh'
no TESTS/a.sh 'tests/**'
no xsql '*.sql'
no a/x.sql '?.sql'
yes x.sql '?.sql'
no axb 'a.b'
yes 'a(b)+c' 'a(b)+c'
no 'abbc' 'a(b)+c'
# A file on line 300 of the list is still read.
{ for i in $(seq 1 299); do printf 'bin/f%s.sh\n' "$i"; done; printf 'console-ui/late.tsx\n'; } > "$T/l-300"
SEL=$(rbf_select "$FX" "$T/l-300")
in_sel "$SEL" "$FX/0400-console.md" && ok || bad "S12: a file on line 300 must still select its section"
# Header grammar.
for h in 'applies: always' 'applies: tests/** **/*.sql'; do rbf_header_ok "$h" && ok || bad "S12: header '$h' must be valid"; done
for h in 'applies:' 'applies: ' 'applies: always tests/**' 'Applies: always' 'applies:  tests/**' '- **D1 rule' $'applies: always\r' 'applies: tests/** '; do
  rbf_header_ok "$h" && bad "S12: header '$h' must be refused" || ok
done
printf 'no header\n' > "$T/fxbad-1"; mkdir -p "$T/fxbad"; cp "$T/fxbad-1" "$T/fxbad/0100-x.md"
rbf_select "$T/fxbad" "$T/l-worker" >/dev/null; rc=$?
[ "$rc" = 2 ] && ok || bad "S12: a bad header must make rbf_select rc 2, got $rc"
mkdir -p "$T/fxempty"; rbf_select "$T/fxempty" "$T/l-worker" >/dev/null; rc=$?
[ "$rc" = 2 ] && ok || bad "S12: a dir with no fragment must be rc 2, got $rc"

echo "rules-by-files.bh-10696: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
