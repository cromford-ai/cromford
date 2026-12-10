#!/bin/bash
# bin/suite-loads.sh — what each suite really loaded, read from its xtrace (BH-11459).
#
#   suite-loads.sh extract <trace-file> <root> [<tracked-list>]
#   suite-loads.sh post --repo R --ctx C --fingerprints FP --rows ROWS
#
# extract reads ONE suite's trace as bin/test-trace-safety.sh takes it (fd 199,
# PS4='+ ${BASH_SOURCE-}:${LINENO}|${PWD}| ', every traced child bash in the
# same file) and prints the repo files that suite loaded, one per line, sorted
# and unique (LC_ALL=C):
#   - the <src> field (BASH_SOURCE) of every trace line: a file that ran a line;
#   - the first argument of every `source` / `.` command (also after `builtin`
#     or `command`), resolved against the line's <pwd> when relative: a file
#     that was sourced, even one that only defines functions and never runs one.
# Then the HOLES, the children the trace cannot see:
#   - `@closure<TAB><repo file>` for each repo file named on a traced line that
#     starts an untraced child: `env -i`, `env -u BASH_ENV`, `BASH_ENV=…`,
#     `sh`, `dash`, `bash --posix`, `bash -p`, `bash -x` (any flag word with
#     x or p);
#     xtrace prints a `BASH_ENV=…` prefix on its own line with the same
#     <src>:<lineno>|<pwd> stamp as the command line after it, so that next
#     line is the hole;
#   - `@partial<TAB><why>` for such a line that names no repo file, for a
#     traced `set +x` (`set+x`) and for a `BASH_ENV=…` line that no command
#     line follows (`bash-env`: the shell's own BASH_ENV changed): what ran
#     after it is not in the trace.
# A path is a row only when it is, or its longest suffix with at least one `/`
# is, a file in `git -C <root> ls-files` (or in <tracked-list>, one path a
# line). So a scratch copy `/tmp/x/bin/lib/a.sh` is `bin/lib/a.sh`, and
# /usr/lib/x.sh or a fixture with no repo suffix is no row. The suffix rule can
# only add rows, never drop one. rc 0 on success; rc 2 on a bad argument, an
# unreadable trace or a tracked list that could not be read.
#
# post joins a rows file (`<suite>\t<row>`, what bin/test-trace-safety.sh
# --loads writes) to the suites' fingerprints (`<suite>\t<fp>\t…`, the
# suite-fp.tsv of bin/lib/suite-fingerprint.sh) and PUTs one item per suite to
# /api/suite-results/loads: {suite, fingerprint, loads}, where loads is the
# suite's rows newline-joined: the paths sorted, then the @closure lines
# sorted, then the @partial lines sorted. A suite with no fingerprint (absent,
# or `-`) is not sent. Batches: the first holds SL_FIRST_BATCH items (fallback
# 100, the server's knob is the settings row lib.suite-loads.put_max_items);
# every later batch takes the server's `max_items` answer. curl --max-time is
# the server's `timeout_s` answer (fallback 30, the settings row
# lib.suite-loads.post_timeout_s). Prints one line:
#   suite-loads: <n> suites, <u> updated, <m> missing, <b> too big, <k> no fingerprint
# where every count after <n> is the server's own. rc 0 on every ledger
# answer or failure (a ledger problem never turns a night red); rc 2 only on
# an unknown argument: no credential prints
# `suite-loads: post skipped (no credential)`; a non-200 batch prints one
# `::warning::suite-loads: …` line and the next batch is still sent; a 413 that
# names max_items re-splits that batch once.
#
# Transport: SUITE_LEDGER_URL + SUITE_LEDGER_TOKEN (header x-suite-ledger-token,
# class ci; the route refuses any other class). Test seam: SUITE_LOADS_CURL is
# run as `$SUITE_LOADS_CURL <method> <path> <body-file> <timeout-s>` instead and
# prints the body, then a final line holding the HTTP code. No token is printed.
set -uo pipefail

usage() { awk 'NR > 1 { if ($0 !~ /^#/) exit; print }' "$0" >&2; exit 2; }

# ── extract ─────────────────────────────────────────────────────────────────
# One awk pass. mawk-safe: no interval quantifiers, no gensub, no length(arr).
# tokenize() is bin/test-trace-safety.sh's xtrace tokenizer (single quotes,
# $'…' spellings, backslash escapes outside quotes), so a quoted path with a
# space is one argument here exactly as it is there.
# shellcheck disable=SC2016 # awk program text
SL_AWK='
# MAXN > 0 stops after MAXN tokens (the caller checks n == MAXN and asks
# again with 0 when it needs the rest): most lines only need their first few.
function tokenize(s, ARR, MAXN,   n, i, c, nc, cur, inq, started, L) {
  split("", ARR)
  n = 0; cur = ""; inq = 0; started = 0
  L = length(s)
  for (i = 1; i <= L; i++) {
    c = substr(s, i, 1)
    if (inq) {
      if (c == "\\") {
        nc = substr(s, i + 1, 1)
        if (nc == Q) { cur = cur Q; i++ } else { cur = cur c }
        started = 1
        continue
      }
      if (c == Q) { inq = 0; started = 1; continue }
      cur = cur c; started = 1
      continue
    }
    if (c == "$" && substr(s, i + 1, 1) == Q) { inq = 1; started = 1; i++; continue }
    if (c == "\\") {
      nc = substr(s, i + 1, 1)
      if (nc != "") { cur = cur nc; i++ } else { cur = cur c }
      started = 1
      continue
    }
    if (c == Q) { inq = 1; started = 1; continue }
    if (c == " " || c == "\t") {
      if (started) { n++; ARR[n] = cur; cur = ""; started = 0; if (MAXN > 0 && n >= MAXN) return n }
      continue
    }
    cur = cur c; started = 1
  }
  if (started) { n++; ARR[n] = cur }
  return n
}
function basename(p) { sub(/^.*\//, "", p); return p }

# An absolute path with ".", ".." and "//" folded away.
function normalize(p,   parts, n, i, out, k, st) {
  n = split(p, parts, "/")
  k = 0
  for (i = 1; i <= n; i++) {
    if (parts[i] == "" || parts[i] == ".") continue
    if (parts[i] == "..") { if (k > 0) k--; continue }
    k++; st[k] = parts[i]
  }
  out = ""
  for (i = 1; i <= k; i++) out = out "/" st[i]
  return (out == "" ? "/" : out)
}

# The repo path a traced path names, or "". Tried in order: the path as given
# when it is repo-relative, the path resolved against the line cwd under ROOT,
# then the longest suffix with at least one "/" that is a tracked file.
function repo_path(p, cwd,   key, abs, rest, i, L) {
  if (p == "") return ""
  key = cwd SUBSEP p
  if (key in MEMO) return MEMO[key]
  MEMO[key] = ""
  if (substr(p, 1, 1) != "/" && (p in TRACKED)) { MEMO[key] = p; return p }
  if (substr(p, 1, 1) == "/") abs = normalize(p)
  else if (cwd != "" && cwd != "-") abs = normalize(cwd "/" p)
  else return ""
  if (substr(abs, 1, length(ROOT) + 1) == ROOT "/") {
    rest = substr(abs, length(ROOT) + 2)
    if (rest in TRACKED) { MEMO[key] = rest; return rest }
  }
  rest = substr(abs, 2)
  L = length(rest)
  for (i = 1; i <= L; i++) {
    if (substr(rest, i, 1) != "/") continue
    # the suffix after this slash must itself hold a slash
    if (index(substr(rest, i + 1), "/") == 0) break
    if (substr(rest, i + 1) in TRACKED) { MEMO[key] = substr(rest, i + 1); return MEMO[key] }
  }
  return ""
}

function row(p) { if (p != "" && !(p in OUT)) { OUT[p] = 1; print p } }

# The command of a traced line: skip NAME=value assignments and the wrappers in
# front of the real command. Sets HOLE to why the child it starts is not
# traced ("" when it is), and returns the index of the command word.
function command_word(ARR, n,   i, t, b) {
  HOLE = ""
  i = 1
  while (i <= n) {
    t = ARR[i]
    if (t ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
      if (t ~ /^BASH_ENV=/) HOLE = "bash-env"
      i++; continue
    }
    b = basename(t)
    if (b == "builtin" || b == "command" || b == "exec" || b == "nohup" || b == "sudo") { i++; continue }
    if (b == "env") {
      i++
      while (i <= n) {
        if (ARR[i] == "-i" || ARR[i] == "--ignore-environment" || ARR[i] == "-") { HOLE = "env-i"; i++; continue }
        if (ARR[i] == "-u" || ARR[i] == "--unset") { if (ARR[i + 1] == "BASH_ENV") HOLE = "env-u"; i += 2; continue }
        if (ARR[i] == "-uBASH_ENV" || ARR[i] == "--unset=BASH_ENV") { HOLE = "env-u"; i++; continue }
        if (ARR[i] ~ /^-/) { if (ARR[i] ~ /^-[a-zA-Z]*i/ && ARR[i] !~ /^--/) HOLE = "env-i"; i++; continue }
        if (ARR[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/) { if (ARR[i] ~ /^BASH_ENV=/) HOLE = "bash-env"; i++; continue }
        break
      }
      continue
    }
    if (b == "timeout") {
      i++
      while (i <= n) {
        if (ARR[i] == "-k" || ARR[i] == "--kill-after" || ARR[i] == "-s" || ARR[i] == "--signal") { i += 2; continue }
        if (ARR[i] ~ /^-/) { i++; continue }
        break
      }
      if (i <= n && ARR[i] ~ /^[0-9]/) i++
      continue
    }
    break
  }
  return i
}

# A hole: each repo file named on the line is a @closure row; none is @partial.
function hole(ARR, n, st, why,   j, p, got) {
  got = 0
  for (j = st; j <= n; j++) {
    p = repo_path(ARR[j], CWD)
    if (p != "") { got = 1; if (!(("@closure\t" p) in OUT)) { OUT["@closure\t" p] = 1; print "@closure\t" p } }
  }
  if (!got && !(("@partial\t" why) in OUT)) { OUT["@partial\t" why] = 1; print "@partial\t" why }
}

function partial(why) { if (!(("@partial\t" why) in OUT)) { OUT["@partial\t" why] = 1; print "@partial\t" why } }

function scan(cmd,   ARR, n, st, v, j, a) {
  # First pass on the first TOKCAP tokens only: tokenize() walks the line one
  # byte at a time, and a traced line can be megabytes long. The whole line is
  # read again only when the answer needs a token past the cap.
  n = tokenize(cmd, ARR, TOKCAP)
  if (n == 0) return
  st = command_word(ARR, n)
  if (n == TOKCAP && (st + 2 > n || HOLE != "" || FORCEHOLE != "" || ARR[st] == "set" || basename(ARR[st]) == "sh" || basename(ARR[st]) == "dash" || basename(ARR[st]) == "bash")) {
    n = tokenize(cmd, ARR, 0)
    st = command_word(ARR, n)
  }
  if (FORCEHOLE != "" && HOLE == "") HOLE = FORCEHOLE
  if (st > n) { if (HOLE != "") hole(ARR, n, st, HOLE); return }
  v = ARR[st]
  if (v == "source" || v == ".") {
    j = st + 1
    if (ARR[j] == "--") j++
    if (j <= n) row(repo_path(ARR[j], CWD))
    return
  }
  if (v == "set") {
    for (j = st + 1; j <= n; j++) if (ARR[j] ~ /^\+[a-zA-Z]*x/) { hole(ARR, n, n + 1, "set+x"); return }
    return
  }
  v = basename(v)
  if (v == "sh" || v == "dash") { hole(ARR, n, st + 1, v); return }
  if (v == "bash") {
    for (j = st + 1; j <= n; j++) {
      a = ARR[j]
      if (a == "--posix") { HOLE = "bash-posix"; break }
      if (a ~ /^--/) continue
      if (a ~ /^-[a-zA-Z]+$/) { if (a ~ /x/) { HOLE = "bash-x"; break } if (a ~ /p/) { HOLE = "bash-p"; break } continue }
      break
    }
  }
  if (HOLE != "") hole(ARR, n, st, HOLE)
}

BEGIN {
  Q = sprintf("%c", 39)
  TOKCAP = 16
  split("source . builtin command exec nohup sudo env timeout sh dash bash set", VW, " ")
  for (i in VW) VERB[VW[i]] = 1
}
FILENAME == TRK { TRACKED[$0] = 1; next }
{
  if ($0 !~ /^\+\+* /) next
  rest = $0
  sub(/^\+\+* /, "", rest)
  p = index(rest, "|"); if (p == 0) next
  srcline = substr(rest, 1, p - 1)
  rest = substr(rest, p + 1)
  p = index(rest, "|"); if (p == 0) next
  CWD = substr(rest, 1, p - 1)
  cmd = substr(rest, p + 1)
  sub(/^ /, "", cmd)
  c = 0
  for (i = length(srcline); i > 0; i--) if (substr(srcline, i, 1) == ":") { c = i; break }
  if (c > 1 && !((CWD SUBSEP substr(srcline, 1, c - 1)) in SEEN)) {
    SEEN[CWD SUBSEP substr(srcline, 1, c - 1)] = 1
    row(repo_path(substr(srcline, 1, c - 1), CWD))
  }
  if (cmd == "") next
  # xtrace prints each NAME=value in front of a command on its own line, with
  # the same <src>:<lineno>|<pwd> stamp as the command line after it. So an
  # assignment line runs nothing. A BASH_ENV= one starts a hole: the next
  # command line with the same stamp runs with that BASH_ENV, so its child is
  # untraced. A BASH_ENV= line that no command line follows changed the
  # exported BASH_ENV of this shell: @partial bash-env.
  stamp = srcline "|" CWD
  if (cmd ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
    if (PBE != "" && PBE != stamp) partial("bash-env")
    if (cmd ~ /^BASH_ENV=/) PBE = stamp
    else if (PBE != stamp) PBE = ""
    next
  }
  if (PBE != "") {
    pbe = PBE; PBE = ""
    if (pbe == stamp) { FORCEHOLE = "bash-env"; scan(cmd); FORCEHOLE = ""; next }
    partial("bash-env")
  }
  # Most traced lines are none of the commands this reads; tokenize only a
  # line that can be one. xtrace prints the command word first, so the first
  # word decides.
  p = index(cmd, " "); w = (p ? substr(cmd, 1, p - 1) : cmd)
  sub(/^.*\//, "", w)
  if (!(w in VERB)) next
  scan(cmd)
}
END { if (PBE != "") partial("bash-env") }
'

cmd_extract() {
  local trace="${1:-}" root="${2:-}" list="${3:-}" w rc
  [ -n "$trace" ] && [ -n "$root" ] || { echo "suite-loads: usage: extract <trace-file> <root> [<tracked-list>]" >&2; return 2; }
  [ -r "$trace" ] || { echo "suite-loads: cannot read the trace '$trace'" >&2; return 2; }
  root=$(cd "$root" 2>/dev/null && pwd -P) || { echo "suite-loads: no such root '$2'" >&2; return 2; }
  w=$(mktemp -d "${TMPDIR:-/tmp}/suite-loads.XXXXXX") || { echo "suite-loads: mktemp failed" >&2; return 2; }
  if [ -n "$list" ]; then
    [ -r "$list" ] || { rm -rf "$w"; echo "suite-loads: cannot read the tracked list '$list'" >&2; return 2; }
    cp "$list" "$w/tracked"
  else
    git -C "$root" ls-files > "$w/tracked" 2>/dev/null \
      || { rm -rf "$w"; echo "suite-loads: git ls-files failed in '$root'" >&2; return 2; }
  fi
  LC_ALL=C awk -v ROOT="$root" -v TRK="$w/tracked" "$SL_AWK" "$w/tracked" "$trace" > "$w/rows"; rc=$?
  if [ "$rc" -ne 0 ]; then rm -rf "$w"; echo "suite-loads: the extract pass exited $rc" >&2; return 2; fi
  { grep -v '^@' "$w/rows" | LC_ALL=C sort -u
    grep '^@closure	' "$w/rows" | LC_ALL=C sort -u
    grep '^@partial	' "$w/rows" | LC_ALL=C sort -u; } || true
  rm -rf "$w"
  return 0
}

# ── post ────────────────────────────────────────────────────────────────────
SL_W=""
# sl_call <method> <path> <body-file> <timeout-s> — rc 0 with SL_HTTP/SL_BODY
# set when the ledger answered (any status), rc 1 when it did not answer.
sl_call() {
  local method="$1" path="$2" bodyf="$3" tmo="$4" out rc
  SL_HTTP="" SL_BODY=""
  if [ -n "${SUITE_LOADS_CURL:-}" ]; then
    out=$("$SUITE_LOADS_CURL" "$method" "$path" "$bodyf" "$tmo" 2>/dev/null); rc=$?
  else
    out=$(curl -sS --max-time "$tmo" -w $'\n%{http_code}' -X "$method" \
      -H "x-suite-ledger-token: $SUITE_LEDGER_TOKEN" -H "content-type: application/json" \
      --data-binary "@$bodyf" "${SUITE_LEDGER_URL%/}$path" 2>/dev/null); rc=$?
  fi
  [ "$rc" -eq 0 ] || return 1
  SL_HTTP="${out##*$'\n'}"
  SL_BODY="${out%$'\n'*}"
  [ "$out" != "$SL_HTTP" ] || SL_BODY=""
  case "$SL_HTTP" in [0-9][0-9][0-9]) return 0 ;; *) return 1 ;; esac
}

# A positive integer field of the last answer, or the fallback.
sl_num() { # sl_num <field> <fallback>
  local v
  v=$(jq -r --arg f "$1" '.[$f] // empty' <<<"$SL_BODY" 2>/dev/null)
  case "$v" in ''|*[!0-9]*|0) echo "$2" ;; *) echo "$v" ;; esac
}

cmd_post() {
  local repo="" ctx="" fp="" rows=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="${2:-}"; shift ;;
      --ctx) ctx="${2:-}"; shift ;;
      --fingerprints) fp="${2:-}"; shift ;;
      --rows) rows="${2:-}"; shift ;;
      *) echo "suite-loads: post: unknown argument '$1'" >&2; usage ;;
    esac
    shift
  done
  if [ -z "$repo" ] || [ -z "$ctx" ] || [ -z "$fp" ] || [ -z "$rows" ]; then
    echo "suite-loads: post skipped (needs --repo, --ctx, --fingerprints and --rows)"; return 0
  fi
  if [ -z "${SUITE_LEDGER_URL:-}" ] || [ -z "${SUITE_LEDGER_TOKEN:-}" ]; then
    echo "suite-loads: post skipped (no credential)"; return 0
  fi
  if [ ! -s "$rows" ] || [ ! -r "$fp" ]; then
    echo "suite-loads: post skipped (no rows file or no fingerprints)"; return 0
  fi
  command -v jq >/dev/null 2>&1 || { echo "::warning::suite-loads: post skipped (no jq)"; return 0; }
  SL_W=$(mktemp -d "${TMPDIR:-/tmp}/suite-loads.XXXXXX") || { echo "::warning::suite-loads: post skipped (mktemp failed)"; return 0; }
  # The items, one per suite with a fingerprint, in suite order.
  if ! jq -Rn --rawfile fps "$fp" '
      ($fps | split("\n") | map(select(. != "") | split("\t")) | map({(.[0]): .[1]}) | add // {}) as $fp
      | [inputs | select(. != "") | split("\t") | {s: .[0], r: (.[1:] | join("\t"))}]
      | group_by(.s)
      | map((.[0].s) as $s | (map(.r) | unique) as $u
          | {suite: $s, fingerprint: ($fp[$s] // "-"),
             loads: (($u | map(select(startswith("@") | not)))
                   + ($u | map(select(startswith("@closure\t"))))
                   + ($u | map(select(startswith("@partial\t"))))) | join("\n")})' \
      "$rows" > "$SL_W/all.json" 2>"$SL_W/jq.err"; then
    echo "::warning::suite-loads: post skipped (the rows file did not parse: $(head -c 200 "$SL_W/jq.err"))"; return 0
  fi
  jq '[.[] | select(.fingerprint | test("^[0-9a-f]{64}$"))]' "$SL_W/all.json" > "$SL_W/items.json"
  local total nofp n off=0 i=0 size tmo upd=0 mis=0 big=0 b=0 resplit sent cap
  total=$(jq length "$SL_W/all.json"); n=$(jq length "$SL_W/items.json"); nofp=$((total - n))
  # Fallbacks for the first request only; the settings rows
  # lib.suite-loads.put_max_items and lib.suite-loads.post_timeout_s win once
  # the server answers.
  size="${SL_FIRST_BATCH:-100}"; tmo="${SL_FIRST_TIMEOUT_S:-30}"
  while [ "$i" -lt "$n" ] && [ "$off" = 0 ]; do
    b=$((b + 1)); resplit=0
    while :; do
      sent=$size
      jq -c --arg repo "$repo" --arg ctx "$ctx" --argjson a "$i" --argjson z "$((i + sent))" \
        '{repo: $repo, ctx: $ctx, items: .[$a:$z]}' "$SL_W/items.json" > "$SL_W/body.json"
      if ! sl_call PUT /api/suite-results/loads "$SL_W/body.json" "$tmo"; then
        echo "::warning::suite-loads: batch $b got no answer from the ledger"; break
      fi
      if [ "$SL_HTTP" = 413 ] && [ "$resplit" = 0 ]; then
        cap=$(sl_num max_items 0)
        if [ "$cap" -gt 0 ] && [ "$cap" -lt "$size" ]; then size=$cap; resplit=1; continue; fi
      fi
      break
    done
    if [ "$SL_HTTP" = 200 ]; then
      if [ "$(jq -r '.off // false' <<<"$SL_BODY" 2>/dev/null)" = true ]; then
        off=1; echo "suite-loads: recording off (settings row lib.suite-loads.record)"; break
      fi
      upd=$((upd + $(sl_num updated 0) )); mis=$((mis + $(sl_num missing 0) )); big=$((big + $(sl_num too_big 0) ))
      size=$(sl_num max_items "$size"); tmo=$(sl_num timeout_s "$tmo")
    elif [ -n "$SL_HTTP" ]; then
      echo "::warning::suite-loads: batch $b HTTP $SL_HTTP: $(head -c 200 <<<"$SL_BODY")"
    fi
    i=$((i + sent))
  done
  echo "suite-loads: $n suites, $upd updated, $mis missing, $big too big, $nofp no fingerprint"
  return 0
}

cleanup() { [ -z "$SL_W" ] || rm -rf "$SL_W"; }
trap cleanup EXIT

case "${1:-}" in
  extract) shift; cmd_extract "$@"; exit $? ;;
  post) shift; cmd_post "$@"; exit 0 ;;
  -h|--help|'') usage ;;
  *) echo "suite-loads: unknown verb '$1'" >&2; usage ;;
esac
