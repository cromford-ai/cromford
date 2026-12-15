#!/bin/bash
# tests/gh-thread-cmd.bh-11452-test.sh — the 4 exact-argv GitHub calls that
# bin/lib/tracker/gh-thread.sh adds for the console command libs (BH-11452,
# slice C3 of #7923): trk_gh_cli_issue, trk_gh_cli_comment_stdin,
# trk_gh_cli_label_add, trk_gh_cli_label_delete.
# Each one must send exactly the argv and stdin the command libs sent before
# (ticket-hold-cmd, issue-comment-cmd, steer-deliver), so their gh stubs see no
# change. A stubbed gh on PATH records every call; no network.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got [$2] want [$3]"; }

W="$T/w"; mkdir -p "$W/bin"
CALLS="$W/calls"; STDIN="$W/stdin"
# The stub: one line per call (argv joined by '|'), stdin saved when the argv
# carries `--input -`, prints GH_STUB_OUT, exits GH_STUB_RC.
cat > "$W/bin/gh" <<'STUB'
#!/bin/bash
( IFS='|'; printf '%s\n' "$*" ) >> "$GH_STUB_CALLS"
case " $* " in *" --input - "*) cat > "$GH_STUB_STDIN" ;; esac
printf '%s' "${GH_STUB_OUT:-}"
printf 'stub-stderr\n' >&2
exit "${GH_STUB_RC:-0}"
STUB
chmod +x "$W/bin/gh"
export PATH="$W/bin:$PATH" GH_STUB_CALLS="$CALLS" GH_STUB_STDIN="$STDIN"

. "$ROOT/bin/lib/tracker/gh-thread.sh" || { echo "FAIL: gh-thread.sh did not source"; exit 1; }
for f in trk_gh_cli_issue trk_gh_cli_comment_stdin trk_gh_cli_label_add trk_gh_cli_label_delete; do
  declare -F "$f" >/dev/null && ok || bad "$f is not defined"
done

reset() { : > "$CALLS"; rm -f "$STDIN"; unset GH_STUB_OUT GH_STUB_RC TRK_DRY TRK_LOG TRK_GH_CLI; }
ncalls() { wc -l < "$CALLS" | tr -d ' '; }
export TRK_SLUG=acme/widgets

# 1. trk_gh_cli_issue: argv, stdout and rc passed through, stderr untouched.
reset; export GH_STUB_OUT='{"number":5}'
out=$(trk_gh_cli_issue 5 2>"$W/err" </dev/null); rc=$?
eq "issue rc" "$rc" 0
eq "issue stdout" "$out" '{"number":5}'
eq "issue argv" "$(cat "$CALLS")" "api|repos/acme/widgets/issues/5"
eq "issue stderr" "$(cat "$W/err")" "stub-stderr"
reset; export GH_STUB_RC=7
trk_gh_cli_issue 5 >/dev/null 2>&1 </dev/null; eq "issue rc passthrough" "$?" 7
# a read is always sent, even in a dry run
reset; TRK_DRY=1 trk_gh_cli_issue 9 >/dev/null 2>&1 </dev/null
eq "issue dry-run still reads" "$(cat "$CALLS")" "api|repos/acme/widgets/issues/9"

# 2. trk_gh_cli_comment_stdin: argv and the body on stdin, byte for byte.
reset; body='{"body":"Held from Mission Control by operator: x"}'
trk_gh_cli_comment_stdin 12 >/dev/null 2>&1 <<<"$body"; rc=$?
eq "comment rc" "$rc" 0
eq "comment argv" "$(cat "$CALLS")" "api|-X|POST|repos/acme/widgets/issues/12/comments|--input|-"
eq "comment stdin" "$(cat "$STDIN")" "$body"
cmp -s "$STDIN" <(printf '%s\n' "$body") && ok || bad "comment stdin is not byte-identical"
reset; export GH_STUB_RC=4
trk_gh_cli_comment_stdin 12 >/dev/null 2>&1 <<<"$body"; eq "comment rc passthrough" "$?" 4

# 3. trk_gh_cli_label_add: the same bytes as today's jq -nc '{labels:["hold"]}'.
reset
trk_gh_cli_label_add 12 hold >/dev/null 2>&1 </dev/null; rc=$?
eq "label add rc" "$rc" 0
eq "label add argv" "$(cat "$CALLS")" "api|-X|POST|repos/acme/widgets/issues/12/labels|--input|-"
cmp -s "$STDIN" <(jq -nc '{labels:["hold"]}') && ok || bad "label add stdin [$(cat "$STDIN" 2>/dev/null)] is not jq -nc '{labels:[\"hold\"]}'"
reset; trk_gh_cli_label_add 3 needs.review_2 >/dev/null 2>&1 </dev/null
eq "label add other label" "$(cat "$STDIN")" '{"labels":["needs.review_2"]}'

# 4. trk_gh_cli_label_delete: argv.
reset; trk_gh_cli_label_delete 12 hold >/dev/null 2>&1 </dev/null; rc=$?
eq "label delete rc" "$rc" 0
eq "label delete argv" "$(cat "$CALLS")" "api|-X|DELETE|repos/acme/widgets/issues/12/labels/hold"
reset; export GH_STUB_RC=1
trk_gh_cli_label_delete 12 hold >/dev/null 2>&1 </dev/null; eq "label delete rc passthrough" "$?" 1

# 5. bad input: rc 1 and 0 calls.
for slug in "" "acme" "acme/wid gets" "acme/w;rm" "a/b/c"; do
  reset
  TRK_SLUG="$slug" trk_gh_cli_issue 5 >/dev/null 2>&1 </dev/null; eq "bad slug [$slug] issue rc" "$?" 1
  TRK_SLUG="$slug" trk_gh_cli_comment_stdin 5 >/dev/null 2>&1 <<<"x"; eq "bad slug [$slug] comment rc" "$?" 1
  TRK_SLUG="$slug" trk_gh_cli_label_add 5 hold >/dev/null 2>&1 </dev/null; eq "bad slug [$slug] add rc" "$?" 1
  TRK_SLUG="$slug" trk_gh_cli_label_delete 5 hold >/dev/null 2>&1 </dev/null; eq "bad slug [$slug] delete rc" "$?" 1
  eq "bad slug [$slug] calls" "$(ncalls)" 0
done
for n in "" "x" "5x" "-1" "1 2" "../1"; do
  reset
  trk_gh_cli_issue "$n" >/dev/null 2>&1 </dev/null; eq "bad n [$n] issue rc" "$?" 1
  trk_gh_cli_comment_stdin "$n" >/dev/null 2>&1 <<<"x"; eq "bad n [$n] comment rc" "$?" 1
  trk_gh_cli_label_add "$n" hold >/dev/null 2>&1 </dev/null; eq "bad n [$n] add rc" "$?" 1
  trk_gh_cli_label_delete "$n" hold >/dev/null 2>&1 </dev/null; eq "bad n [$n] delete rc" "$?" 1
  eq "bad n [$n] calls" "$(ncalls)" 0
done
long=$(printf 'a%.0s' $(seq 1 51))
for l in "" "a b" "x/y" "../hold" "ho;ld" "$long"; do
  reset
  trk_gh_cli_label_add 5 "$l" >/dev/null 2>&1 </dev/null; eq "bad label [${l:0:12}] add rc" "$?" 1
  trk_gh_cli_label_delete 5 "$l" >/dev/null 2>&1 </dev/null; eq "bad label [${l:0:12}] delete rc" "$?" 1
  eq "bad label [${l:0:12}] calls" "$(ncalls)" 0
done
reset; trk_gh_cli_label_add 5 "$(printf 'a%.0s' $(seq 1 50))" >/dev/null 2>&1 </dev/null
eq "50-char label is accepted" "$(ncalls)" 1

# 6. TRK_DRY=1: a write prints DRYRUN <line>, logs it, calls nothing, rc 0.
reset; export TRK_DRY=1 TRK_LOG="$W/trk.log"; : > "$TRK_LOG"
o1=$(trk_gh_cli_comment_stdin 12 <<<"$body"); r1=$?
o2=$(trk_gh_cli_label_add 12 hold </dev/null); r2=$?
o3=$(trk_gh_cli_label_delete 12 hold </dev/null); r3=$?
eq "dry rc" "$r1$r2$r3" 000
eq "dry calls" "$(ncalls)" 0
eq "dry comment line" "$o1" "DRYRUN gh api -X POST repos/acme/widgets/issues/12/comments --input -"
eq "dry add line" "$o2" "DRYRUN gh api -X POST repos/acme/widgets/issues/12/labels --input - (labels: hold)"
eq "dry delete line" "$o3" "DRYRUN gh api -X DELETE repos/acme/widgets/issues/12/labels/hold"
eq "dry log lines" "$(wc -l < "$TRK_LOG" | tr -d ' ')" 3
# a live write logs its line too
reset; export TRK_LOG="$W/trk2.log"; : > "$TRK_LOG"
trk_gh_cli_label_delete 12 hold >/dev/null 2>&1 </dev/null
eq "live write logged" "$(cat "$TRK_LOG")" "gh api -X DELETE repos/acme/widgets/issues/12/labels/hold"

# 7. TRK_GH_CLI=<function> is the command run; gh is not called.
fncalls="$W/fn"; : > "$fncalls"
myfn() { ( IFS='|'; printf '%s\n' "$*" ) >> "$fncalls"; case " $* " in *" --input - "*) cat >> "$fncalls" ;; esac; return 0; }
reset; export TRK_GH_CLI=myfn
trk_gh_cli_issue 5 >/dev/null 2>&1 </dev/null
trk_gh_cli_comment_stdin 5 >/dev/null 2>&1 <<<'{"body":"b"}'
trk_gh_cli_label_add 5 hold >/dev/null 2>&1 </dev/null
trk_gh_cli_label_delete 5 hold >/dev/null 2>&1 </dev/null
eq "TRK_GH_CLI gh calls" "$(ncalls)" 0
want='api|repos/acme/widgets/issues/5
api|-X|POST|repos/acme/widgets/issues/5/comments|--input|-
{"body":"b"}
api|-X|POST|repos/acme/widgets/issues/5/labels|--input|-
{"labels":["hold"]}
api|-X|DELETE|repos/acme/widgets/issues/5/labels/hold'
eq "TRK_GH_CLI function argv and stdin" "$(cat "$fncalls")" "$want"
# a TRK_GH_CLI that is neither gh nor a function: rc 1, no call
reset; export TRK_GH_CLI=no_such_fn_11452
trk_gh_cli_issue 5 >/dev/null 2>&1 </dev/null; eq "bad TRK_GH_CLI issue rc" "$?" 1
trk_gh_cli_comment_stdin 5 >/dev/null 2>&1 <<<x; eq "bad TRK_GH_CLI comment rc" "$?" 1
trk_gh_cli_label_add 5 hold >/dev/null 2>&1 </dev/null; eq "bad TRK_GH_CLI add rc" "$?" 1
trk_gh_cli_label_delete 5 hold >/dev/null 2>&1 </dev/null; eq "bad TRK_GH_CLI delete rc" "$?" 1
eq "bad TRK_GH_CLI calls" "$(ncalls)" 0
unset TRK_GH_CLI

# 8. the existing functions are unchanged by the new ones (still defined, a
# second source is inert).
. "$ROOT/bin/lib/tracker/gh-thread.sh"
for f in trk_gh_comment_text trk_gh_cli_comments trk_gh_cli_comment; do
  declare -F "$f" >/dev/null && ok || bad "$f lost"
done

echo "gh-thread-cmd.bh-11452: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
