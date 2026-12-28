# shellcheck shell=bash
# bin/lib/soak-static.sh — the static-check seam of the new-test soak gate
# (bin/soak-gate.sh, BH-11757). Sourced, never executed.
#
# owner: BH-11757.2
#
# Contract (the caller does not change):
#   soak_static_check <file> <base>
#     <file>  a repo-relative test path the gate selected
#     <base>  the base ref the gate diffs against
#   rc 0  clean (also: a tests/fixtures/ file, or no added line)
#   rc 1  a finding; one line per finding on stdout:
#         soak: static: <class> <file>:<line>
#   rc 2  the diff could not be read:
#         soak: static: could-not-read <file>
#
# Only the ADDED lines of <file> in <base>...HEAD are read. A line that holds
# `# soak-ok: <reason>` (or `// soak-ok: <reason>` in a .js/.ts file) is
# skipped. Comments are stripped before the match.
#
# Classes:
#   sleep     a `sleep` with a numeric literal: `sleep 2`, `sleep 0.5`,
#             `sleep(500)`. Not `sleep "$X"`, `--sleep 2`, `sleep_s 2`.
#   fixed-id  a literal /tmp/<name> on a line with no mktemp (not `/tmp/x.$$`,
#             not `${TMPDIR:-/tmp}/x`); a literal port on localhost,
#             127.0.0.1, 0.0.0.0, --port or PORT=; a literal BH-<n> on a line
#             that writes to the live jobs D1 (wrangler d1 execute --remote,
#             _jobs_req PUT|POST|PATCH|DELETE, jobs-client.sh put|post|set|delete).
#   vendor    the hosts api.github.com, api.anthropic.com, api.clerk.<tld>,
#             hooks.slack.com; a `gh api` in command position when the file
#             at HEAD installs no gh fake (writes a file named gh, defines
#             gh(), or sources a tests/lib/*gh* helper).
# The check makes 0 network calls and writes nothing.
soak_static_check() {
  local f="$1" base="$2" top diff ghfake=0 kind=sh
  case "$f" in tests/fixtures/*|*/tests/fixtures/*) return 0 ;; esac
  top=$(git rev-parse --show-toplevel 2>/dev/null) \
    && diff=$(git -C "$top" diff -U0 --no-color --no-ext-diff "$base...HEAD" -- "$f" 2>/dev/null) \
    || { echo "soak: static: could-not-read $f"; return 2; }
  [ -n "$diff" ] || return 0
  case "$f" in *.js|*.mjs|*.cjs|*.ts) kind=js ;; esac
  if grep -qE '>[[:space:]]*"?[^[:space:]"]*/gh"?([[:space:]]|;|$)|(^|[^A-Za-z0-9_])gh[[:space:]]*\(\)|^[[:space:]]*(\.|source)[[:space:]].*lib/[A-Za-z0-9_.-]*gh[A-Za-z0-9_.-]*' \
       <<<"$(git -C "$top" show "HEAD:$f" 2>/dev/null)"; then
    ghfake=1
  fi
  awk -v file="$f" -v kind="$kind" -v ghfake="$ghfake" '
    # strip: drop the comment part of a line (outside quotes).
    function strip(s,   i, c, q, out, n, prev) {
      n = length(s); q = ""; out = ""; prev = " "
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (q != "") {
          if (c == "\\" && q != "\x27") { out = out c substr(s, i + 1, 1); i++; prev = "x"; continue }
          if (c == q) q = ""
          out = out c; prev = c; continue
        }
        if (c == "\\") { out = out c substr(s, i + 1, 1); i++; prev = "x"; continue }
        if (c == "\"" || c == "\x27" || (kind == "js" && c == "`")) { q = c; out = out c; prev = c; continue }
        if (kind == "sh" && c == "#" && (prev == " " || prev == "\t")) return out
        if (kind == "js" && c == "/" && substr(s, i + 1, 1) == "/" && prev != ":") return out
        out = out c; prev = c
      }
      return out
    }
    function hit(cls) { if (!(cls in seen)) { seen[cls] = 1; printf "soak: static: %s %s:%d\n", cls, file, ln; found = 1 } }
    # fixed_tmp: a /tmp/<literal> on the line (no $ and no XXX in the name).
    function fixed_tmp(s,   seg, rest) {
      if (s ~ /mktemp/) return 0
      rest = " " s
      while (match(rest, /[^A-Za-z0-9_.}$-]\/tmp\/[^[:space:]"\x27;|&<>()]+/)) {
        seg = substr(rest, RSTART + 6, RLENGTH - 6)
        if (seg !~ /\$/ && seg !~ /XXX/) return 1
        rest = substr(rest, RSTART + RLENGTH)
      }
      return 0
    }
    function check(raw,   s) {
      if (raw ~ /#[ \t]*soak-ok:[ \t]*[^ \t]/) return
      if (kind == "js" && raw ~ /\/\/[ \t]*soak-ok:[ \t]*[^ \t]/) return
      s = (kind == "sh" && raw ~ /^[ \t]*#/) ? "" : strip(raw)
      if (s ~ /^[ \t]*$/) return
      if (s ~ /(^|[^A-Za-z0-9_.-])sleep([ \t]+|[ \t]*\([ \t]*)[0-9]+(\.[0-9]+)?[smhd]?([^A-Za-z0-9_.]|$)/) hit("sleep")
      if (fixed_tmp(s) \
          || s ~ /(localhost|127\.0\.0\.1|0\.0\.0\.0):[1-9][0-9]*/ \
          || s ~ /(--port[ \t=]+|PORT=[ \t]*)[1-9][0-9]*/ \
          || (s ~ /BH-[0-9]+/ && ((s ~ /wrangler[ \t]+d1[ \t]+execute/ && s ~ /--remote/) \
                                 || s ~ /_jobs_req[ \t]+(PUT|POST|PATCH|DELETE)/ \
                                 || (s ~ /jobs-client\.sh/ && s ~ /(^|[^A-Za-z0-9_-])(put|post|set|delete)([^A-Za-z0-9_-]|$)/)))) hit("fixed-id")
      if (s ~ /(^|[\/"\x27 \t@=`])(api\.github\.com|api\.anthropic\.com|api\.clerk\.[a-z]+|hooks\.slack\.com)([^A-Za-z0-9.-]|$)/ \
          || (ghfake == 0 && s ~ /(^|[;&|(`])[ \t]*gh[ \t]+api([ \t]|$)/)) hit("vendor")
    }
    /^@@ / {
      h = $0; sub(/^@@ -[0-9,]+ \+/, "", h); sub(/[ ,].*$/, "", h)
      ln = h + 0; inhunk = 1; next
    }
    !inhunk { next }
    /^\+/ { split("", seen); check(substr($0, 2)); ln++; next }
    END { exit found ? 1 : 0 }
  ' <<<"$diff"
}
