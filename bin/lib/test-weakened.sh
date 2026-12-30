#!/bin/bash
# shellcheck shell=bash
# bin/lib/test-weakened.sh — BH-11926: find a weakened test in a diff, and a
# test file with no assertion. Sourced, never run. Text only: no network, no
# state, no git. Readers: bin/test-proof.sh (a git diff) and
# rt_weakened_apply in bin/lib/risk-tier.sh (a GitHub compare answer).
#
# tw_scan   stdin: a unified diff (`git diff -M`). Prints one line per finding,
#   `<kind>\t<path>\t<detail>`, always rc 0:
#     deleted-test       a runnable test is deleted, or renamed to a name that
#                        does not run. Not reported when a line it loses names
#                        a product file that the same diff deletes.
#     removed-assertion  a test file loses more assertion lines than it gains.
#                        Comments and helper definitions are not counted.
#     skip               a test file gains more skip marks than it loses:
#                        it.skip( test.todo( xit( `skip: true`, pytest and
#                        unittest skips, or an unconditional `exit 0` at
#                        column 0 of a shell suite with more suite after it.
#                        A `t.skip()` inside a test is a run-time condition
#                        (no sqlite on this node) and is not reported.
#     bypass             a file that is no test and no document gains the git
#                        flag that turns the hooks off, outside a comment.
# tw_compare_diff <compare.json>   the files[] of a GitHub compare answer as a
#   unified diff for tw_scan. A file with no .patch gives its header only.
# tw_has_assertion <file>   rc 0 when the test file can fail on an assertion.
#   A shell suite: a line outside its helper functions calls a function that
#   reports a failure, or reports one itself. Helper definitions, counters, the
#   summary, `source` lines and comments are not assertions.
#   An unreadable file is rc 1.
# tw_is_test <path>        rc 0 for a test file, a test helper or a fixture.
# tw_is_runnable <path>    rc 0 for a file a test runner starts by itself.
# awk here is POSIX (mawk on the boxes).

# The flag is split, so this file does not report itself.
_TW_FLAG='--no-'"verify"
# A call that asserts, by language: used on diff lines, where the definition of
# a helper is not in view. The shell words are this repo's own helper names.
_TW_SH='(^|[^A-Za-z0-9_.$"-])(ok|bad|eq|ne|check|want|same|fail|pass|has|hasnt|assert[A-Za-z_]*|expect[A-Za-z_]*|[A-Za-z_]*_(ok|bad|eq|fail))([ ;)]|$)|(^|[^A-Za-z_$])FAIL:'
_TW_JS='(^|[^A-Za-z0-9_])(assert|expect)[A-Za-z0-9_]*(\.[A-Za-z]+)*\(|(^|[^A-Za-z0-9_.])t\.(assert(\.[A-Za-z]+)?|ok|equal|is|like|same|throws|rejects|deepEqual|notEqual|fail)\('
_TW_PY='(^|[^A-Za-z0-9_])(assert|pytest\.raises|self\.assert[A-Za-z]*)([ (]|$)'

# An assertion in the python or node program that a shell suite feeds from a heredoc.
_TW_PROG='(^|[^A-Za-z_])assert[ (.]|AssertionError|sys[.]exit[(]["1]|process[.]exit[(]1|(^|[ \t])(check|bad|fail|eq|ok)[(]'

tw_is_runnable() {
  case "${1##*/}" in
    *-test.sh|*.bats|*.test.js|*.test.mjs|*.test.cjs|*.test.jsx|*.test.ts|*.test.tsx|*.spec.js|*.spec.mjs|*.spec.ts|*.spec.tsx|test_*.py|*_test.py|*_test.go) return 0 ;;
  esac
  return 1
}

tw_is_test() {
  tw_is_runnable "$1" && return 0
  case "/$1" in */tests/*|*/test/*|*/__tests__/*|*/e2e/*|*/fixtures/*) return 0 ;; esac
  return 1
}

tw_compare_diff() {
  jq -r '.files[]? | (.previous_filename // .filename) as $o
    | "diff --git a/\($o) b/\(.filename)",
      (if .status == "removed" then "deleted file mode 100644" elif .status == "added" then "new file mode 100644"
       elif .status == "renamed" then "rename from \($o)", "rename to \(.filename)" else empty end),
      "--- \(if .status == "added" then "/dev/null" else "a/\($o)" end)",
      "+++ \(if .status == "removed" then "/dev/null" else "b/\(.filename)" end)",
      (.patch // empty)' "$1" 2>/dev/null
}

# The scanner. A hunk header gives the number of lines of each side, so a
# removed line that starts with `-- a/` is content and never a file header.
_TW_AWK='
function lang(p) {
  if (p ~ /\.(sh|bash|bats)$/) return "sh"
  if (p ~ /\.(js|mjs|cjs|jsx|ts|tsx)$/) return "js"
  if (p ~ /\.py$/) return "py"
  return ""
}
function base(p) { sub(/^.*\//, "", p); return p }
function runnable(p,  b) {
  b = base(p)
  return b ~ /-test\.sh$|\.bats$|\.(test|spec)\.(js|mjs|cjs|jsx|ts|tsx)$|^test_.*\.py$|_test\.(py|go)$/
}
function istest(p) { return runnable(p) || ("/" p) ~ /\/(tests|test|__tests__|e2e|fixtures)\// }
function isdoc(p) { return p ~ /\.(md|mdx|txt)$/ || p ~ /^docs\// }
function comment(s) { return s ~ /^[ \t]*(#|\/\/|\/?\*|<!--|--[ \t])/ }
function asserts(l, s) {
  if (comment(s)) return 0
  if (l == "sh") return s !~ /^[ \t]*(function[ \t]+)?[A-Za-z_][A-Za-z0-9_]*[ \t]*\(\)/ && s !~ /^[ \t]*(\.|source)[ \t]/ && s !~ /PASS=\$/ && s ~ SH
  if (l == "js") return s !~ /^[ \t]*import[ \t]/ && s !~ /=[ \t]*require\(/ && s ~ JS
  if (l == "py") return s ~ PY
  return 0
}
function skips(l, s) {
  if (comment(s)) return 0
  if (l == "js") return s ~ /(^|[^A-Za-z0-9_.])(it|test|describe|suite)\.(skip|todo)(\.[a-z]+)?\(/ || s ~ /(^|[^A-Za-z0-9_.])x(it|test|describe)\(/ || s ~ /[{,][ \t]*(skip|todo):[ \t]*(true|1|["\047])/
  if (l == "py") return s ~ /@?(pytest\.mark\.(skip|xfail)|unittest\.skip)|pytest\.skip\(|self\.skipTest\(/
  return 0
}
function exit_done() { if (pend && saw) { sk[new]++ }; pend = 0; saw = 0 }
# One line of the new side of a shell suite: is an added `exit 0` the end of it?
function shell_line(s, added) {
  if (heredoc != "") { if (s == heredoc) heredoc = ""; return }
  if (pend) {
    if (s ~ /^[A-Z][A-Z0-9_]*$/) { pend = 0; saw = 0 }
    else if (s !~ /^[ \t]*(#.*)?$/) {
      if (!saw && s ~ /^[ \t]*(fi|else|elif|done|esac|;;|\})/) pend = 0
      else saw = 1
    }
  }
  if (added && !pend && s ~ /^exit 0[ \t]*(;|#.*)?$/ && last !~ /(then|do|else|\{|\\|\)|&&|\|\|)[ \t]*$/) { pend = 1; saw = 0 }
  if (s ~ /<<-?[ \t]*["\047\\]?[A-Za-z_]/ && s !~ /<<</) {
    heredoc = s; sub(/^.*<<-?[ \t]*["\047\\]?/, "", heredoc); sub(/[^A-Za-z0-9_].*$/, "", heredoc)
  }
  if (s !~ /^[ \t]*(#.*)?$/) last = s
}
function file_end() {
  exit_done()
  if (new == "" && old == "") return
  if (seen[old "\t" new]++) return
  n++; O[n] = old; N[n] = new; D[n] = deleted
  if (deleted && !istest(old)) gone[old] = 1
}
/^diff --git / && oleft <= 0 && nleft <= 0 {
  file_end(); old = $0; new = ""; deleted = 0; renamed = 0; heredoc = ""; last = ""
  # git quotes nothing here (core.quotePath=false); a/X b/X with X = X.
  s = substr($0, 12); k = (length(s) - 1) / 2
  old = substr(s, 3, k - 2); new = substr(s, k + 4)
  next
}
oleft <= 0 && nleft <= 0 {
  if ($0 ~ /^deleted file mode/) { deleted = 1; next }
  if ($0 ~ /^rename from /) { old = substr($0, 13); next }
  if ($0 ~ /^rename to /) { new = substr($0, 11); next }
  if ($0 ~ /^--- a\//) { old = substr($0, 7); sub(/\t$/, "", old); next }
  if ($0 ~ /^\+\+\+ b\//) { new = substr($0, 7); sub(/\t$/, "", new); next }
  if ($0 ~ /^@@ /) {
    exit_done(); heredoc = ""; last = ""
    nc = split($2, hc, ","); oleft = (nc < 2 ? 1 : hc[2] + 0)
    nc = split($3, hc, ","); nleft = (nc < 2 ? 1 : hc[2] + 0)
    if (new == "" || deleted) new = old
    L = lang(new); T = istest(new) || istest(old)
  }
  next
}
{
  c = substr($0, 1, 1); s = substr($0, 2); sub(/\r$/, "", s)
  if (c == "\\") next
  if (c == "-") oleft--; else if (c == "+") nleft--; else { oleft--; nleft-- }
  if (c == "-" && T) { lost[new] += asserts(L, s); sk[new] -= skips(L, s); if (deleted && !comment(s)) text[old] = text[old] "\n" s }
  if (c == "+" && T) { lost[new] -= asserts(L, s); if (skips(L, s)) { sk[new]++; at[new] = s } }
  if (c != "-" && T && L == "sh") shell_line(s, c == "+")
  if (!T && c != " " && index(s, FLAG) && !comment(s)) by[new] += (c == "+" ? 1 : -1)
}
END {
  file_end()
  for (i = 1; i <= n; i++) {
    o = O[i]; w = N[i]
    if (runnable(o) && (D[i] || !runnable(w))) {
      why = ""
      if (D[i]) for (g in gone) { b = base(g); if (index(text[o], g) || index(text[o], "/" b)) why = g }
      if (why == "") printf "deleted-test\t%s\t%s\n", o, (D[i] ? "deleted; the files it names stay" : "renamed to " w ", which no runner starts")
      continue
    }
    if (D[i]) continue
    if (lost[w] > 0) printf "removed-assertion\t%s\t%d assertion line(s) fewer\n", w, lost[w]
    if (sk[w] > 0) printf "skip\t%s\t%d new skip(s)\n", w, sk[w]
    if (by[w] > 0 && !isdoc(w)) printf "bypass\t%s\t%d new use(s) of %s\n", w, by[w], FLAG
  }
}'

tw_scan() {
  LC_ALL=C awk -v SH="$(printf '%s' "$_TW_SH" | sed 's/\\/\\\\/g')" -v JS="$(printf '%s' "$_TW_JS" | sed 's/\\/\\\\/g')" \
    -v PY="$(printf '%s' "$_TW_PY" | sed 's/\\/\\\\/g')" -v FLAG="$_TW_FLAG" "$_TW_AWK"
  return 0
}

# A shell suite, in two steps. (1) Every function is stored with its body; one
# is a REPORTER when its body reports a failure, or calls a reporter. (2) The
# suite has an assertion when a line outside every function calls a reporter,
# reports a failure itself, or calls an assertion word it does not define (a
# sourced helper). A line about the FAIL counter alone is the summary.
_TW_HAS_SH='
function strip(s) { if (s ~ /^[ \t]*#/) return ""; sub(/[ \t]#[^"\047]*$/, "", s); return s }
function reports(s) {
  if (s ~ /(^|[ \t(])(node +--test|npx +vitest|vitest +run|pytest)([ \t]|$)/) return 1
  if (s ~ /^[ \t]*(\.|source|cd|command|for [a-z]+ in .*command)[ \t]/ || s ~ /mktemp|command -v|jq missing/) return 0
  if (s ~ /echo +"?[A-Za-z0-9_.: -]*(PASS|pass|\$PASS|\$pass|\$\{PASS)[^A-Za-z]/ && s !~ /FAIL:/) return 0
  if (s ~ /^[ \t]*\[+ +"?\$\{?(FAIL|fail|FAILED|failed|FAILS|fails|bad|BAD|rc|RC|n_fail|errors)[^=]*[ "](=|-eq|-gt|-ne|==|!=) *"?0/ && s !~ /FAIL:/) return 0
  return s ~ /FAIL([:! ]|ED)|not ok|(^|[^A-Za-z_$])(fail|FAIL|failed|fails|FAILS|errors|bad)=(1|\$\(\()|\(\( *(fail|FAIL|FAILED|failed|fails|FAILS|errors)(\+\+| *\+=)|(\]|\)|"|[a-z]) *\|\| *\{? *(exit|return) +[1-9]|(^|;|then|\{)[ \t]*(exit|return) 1|&& *\{? *exit 1/
}
function closes(s,  o) { while (sub(/\$\{[^{}]*\}/, "", s)) o = 1; gsub(/"[^"]*"|\047[^\047]*\047/, "", s); o = gsub(/\{/, "", s); return gsub(/\}/, "", s) > o }
function calls(s, f) { return s ~ ("(^|[^A-Za-z0-9_.$/-])" f "([ ;)\"]|$)") }
{
  s = strip($0)
  if (heredoc != "") {
    t = s; sub(/^\t+/, "", t)
    if (t == heredoc) heredoc = ""; else if (code && $0 !~ /^[ \t]*(#|\/\/|def |function )/ && $0 ~ PROG) top[++m] = "exit 1"
    next
  }
  if (s ~ /<<-?[ \t]*["\047\\]?[A-Za-z_]/ && s !~ /<<</) { heredoc = s; sub(/^.*<<-?[ \t]*["\047\\]?/, "", heredoc); sub(/[^A-Za-z0-9_].*$/, "", heredoc); code = (fn == "" && s ~ /(python3?|node)[ "]/) }
  if (fn == "" && s ~ /^[ \t]*(function[ \t]+)?[A-Za-z_][A-Za-z0-9_]*[ \t]*\(\)/) {
    fn = s; sub(/^[ \t]*(function[ \t]+)?/, "", fn); sub(/[ \t]*\(\).*$/, "", fn)
    ind = s; sub(/[^ \t].*$/, "", ind)
    if (!(fn in body)) names[++k] = fn
    rest = s; sub(/^[^(]*\(\)[ \t]*/, "", rest); body[fn] = body[fn] "\n" rest
    if (rest ~ /[})][ \t]*(;.*|[0-9]?[<>].*)?$/) fn = ""
    next
  }
  if (fn != "") { body[fn] = body[fn] "\n" s; if (s ~ ("^" ind "[})]") || closes(s)) fn = ""; next }
  if (s != "") top[++m] = s
}
END {
  for (i = 1; i <= k; i++) { x = split(body[names[i]], a, "\n"); for (j = 1; j <= x; j++) if (reports(a[j])) rep[names[i]] = 1 }
  do { ch = 0
    for (i = 1; i <= k; i++) if (!(names[i] in rep)) for (f in rep) if (calls(body[names[i]], f)) { rep[names[i]] = 1; ch = 1; break }
  } while (ch)
  for (i = 1; i <= m; i++) {
    if (reports(top[i])) exit 0
    for (f in rep) if (calls(top[i], f)) exit 0
    if (top[i] ~ SH) { hit = top[i]; for (f in body) if (calls(hit, f)) hit = ""; if (hit != "" && hit !~ /PASS=|FAIL=/) exit 0 }
  }
  exit 1
}'

tw_has_assertion() {
  [ -r "${1:-}" ] || return 1
  case "$1" in
    *.sh|*.bash|*.bats)
      LC_ALL=C awk -v SH="$(printf '%s' "$_TW_SH" | sed 's/\\/\\\\/g')" -v PROG="$_TW_PROG" "$_TW_HAS_SH" "$1" ;;
    *.py) LC_ALL=C awk -v RE="$(printf '%s' "$_TW_PY" | sed 's/\\/\\\\/g')" '/^[ \t]*#/ {next} $0 ~ RE {f = 1; exit} END {exit !f}' "$1" ;;
    *.js|*.mjs|*.cjs|*.jsx|*.ts|*.tsx)
      # Block comments, line comments and imports are cut before the match.
      LC_ALL=C awk -v RE="$(printf '%s' "$_TW_JS" | sed 's/\\/\\\\/g')" '
        c { if (!sub(/^.*\*\//, "")) next; c = 0 }
        { while (match($0, /\/\*[^*]*\*+([^\/*][^*]*\*+)*\//)) $0 = substr($0, 1, RSTART - 1) substr($0, RSTART + RLENGTH) }
        /^[ \t]*\/\*/ { c = 1; next }
        /^[ \t]*(\/\/|\*|import[ \t{])/ { next }
        $0 ~ RE { f = 1; exit } END { exit !f }' "$1" ;;
    *) return 0 ;;   # a language with no rule here is not judged
  esac
}
