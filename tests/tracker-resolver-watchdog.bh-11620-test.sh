#!/bin/bash
# tests/tracker-resolver-watchdog.bh-11620-test.sh — BH-11620 (slice C2 of
# BH-11453): the blocked resolver, its bh-9282 decline-next fragment and the
# split watchdog read the tracker through the seam. fleet.conf column 4 goes
# through tracker_board_prefix (the resolver's br_board_prefix), the board's
# /boards list through trk_board_boards_raw, and the resolver's two GitHub
# PR-surface reads through bin/lib/tracker/gh-pr-reads.sh. Each request keeps
# its path and arguments.
#
#   H1-H6  trk_gh_pr_search / trk_gh_pr_comments: exact request, GH_REASON,
#          guards, rc pass-through, nothing at source time
#   K1-K5  br_board_prefix (bin/lib/br/keys.sh)
#   B1-B5  br_board_status (extracted from bin/blocked-resolver.sh)
#   F1-F3  br_findings: the PR thread read
#   M1-M3  br_merged_prs_for: the two merged-PR searches
#   D1     bdn_human: product board vs GitHub issues
#   W1-W6  bin/split-watchdog.sh inapp_families and run_project
#   R1-R2  the ratchet awk finds nothing in the three files; the allowlist
#          lost exactly them
#
# Zero network: gh_rest is a shell double; curl is a PATH double that records
# its argv and honours -f, -o and -w. Each case has its own scratch dirs.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/tracker-resolver-watchdog.bh-11620-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
ALLOW="$DIR/tests/fixtures/tracker-direct-allowlist.txt"
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2', wanted '$3'"; fi; }
export HARNESS_TEST_SANDBOX=1
unset GH_REASON TRK_LOG TRK_DRY HARNESS 2>/dev/null
ORIG_PATH="$PATH"
SEAM="$DIR/bin/lib/tracker/gh-pr-reads.sh"
RESOLVER="$DIR/bin/blocked-resolver.sh"
KEYS="$DIR/bin/lib/br/keys.sh"
DECLINE="$DIR/bin/blocked-resolver.d/bh-9282-decline-next.sh"
WATCHDOG="$DIR/bin/split-watchdog.sh"
TOK="tok-fixture-11620"

# extract <file> <fn>... — each function's text, `name() {` to the first `}` line.
# A one-line function (`knum() { ...; }`) ends on its own first line.
extract() {
  local f="$1" fn; shift
  for fn in "$@"; do
    awk -v F="^$fn\\(\\)" '$0~F{p=1; print; if ($0 ~ /}[[:space:]]*$/) exit; next} p{print} p&&/^}$/{exit}' "$f"
  done
}

# The curl double: one argv line per call in $FX/curl.argv; /boards answers
# boards.body + boards.code, /boards/<id>/tickets tickets.body + tickets.code;
# $FX/curl.rc makes every call exit with that rc and print nothing. -f with a
# code >= 400 prints nothing and exits 22, as real curl does.
mkdir -p "$T/fakebin"
cat > "$T/fakebin/curl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$FX/curl.argv"
OUT=""; WF=""; FAILF=0; URL=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) OUT="$2"; shift 2 ;;
    -w) WF="$2"; shift 2 ;;
    -f) FAILF=1; shift ;;
    -H|-m|--max-time|-K|-X|--data-binary) shift 2 ;;
    http*) URL="$1"; shift ;;
    *) shift ;;
  esac
done
[ -e "$FX/curl.rc" ] && exit "$(cat "$FX/curl.rc")"
case "$URL" in
  */boards/*/tickets) B=tickets ;;
  */boards) B=boards ;;
  *) B=none ;;
esac
BODY=$(cat "$FX/$B.body" 2>/dev/null); CODE=$(cat "$FX/$B.code" 2>/dev/null || echo 200)
[ "$FAILF" = 1 ] && [ "$CODE" -ge 400 ] && exit 22
if [ -n "$OUT" ]; then printf '%s' "$BODY" > "$OUT"; else printf '%s\n' "$BODY"; fi
[ -n "$WF" ] && printf '%s' "$CODE"
exit 0
SH
chmod +x "$T/fakebin/curl"
export PATH="$T/fakebin:$ORIG_PATH"

# mkh <dir> <prefix> — a scratch harness root: the keys module's closure (the
# tracker seam), a fleet-conf.sh that prints <prefix> for column 4 (an empty
# <prefix> prints nothing) and https://api.example.com for prod, and an
# internal-token-for.sh.
mkh() {
  mkdir -p "$1/bin"
  scratch_install_closure bin/lib/br/keys.sh "$1" >/dev/null || return 1
  printf '%s' "$2" > "$1/prefix"
  cat > "$1/bin/fleet-conf.sh" <<INNER
#!/bin/bash
case "\$2" in
  board_prefix) v=\$(cat "$1/prefix"); [ -n "\$v" ] && printf '%s\n' "\$v" ;;
  prod) echo "https://api.example.com" ;;
  repo) echo "o/r" ;;
  *) echo "-" ;;
esac
INNER
  printf '#!/bin/bash\necho %s\n' "$TOK" > "$1/bin/internal-token-for.sh"
  chmod +x "$1/bin/fleet-conf.sh" "$1/bin/internal-token-for.sh"
}

# ── H: the seam helpers ─────────────────────────────────────────────────────
# hrun <case> <shell code> — in a fresh bash with the seam sourced and a
# gh_rest double that records `[arg]...` and GH_REASON, and answers
# $C/gh.rc (default 0) with GH_REST_STATUS=$C/gh.status.
hrun() {
  local C="$T/h-$1"; mkdir -p "$C"; : > "$C/calls"
  C="$C" bash -c '
    . "$1" || exit 99
    gh_rest() { { printf "[%s]" "$@"; printf " reason=%s\n" "${GH_REASON-unset}"; } >> "$C/calls"
                GH_REST_STATUS=$(cat "$C/gh.status" 2>/dev/null || echo 200)
                echo "{\"answer\":1}"; return "$(cat "$C/gh.rc" 2>/dev/null || echo 0)"; }
    eval "$2"' _ "$SEAM" "$2" > "$C/out" 2>&1
  echo $? > "$C/rc"
}
hcalls() { cat "$T/h-$1/calls"; }

hrun H1 'trk_gh_pr_search "repo:o/r is:pr is:merged \"TK-12\" in:title"'
eq "H1 search request" "$(hcalls H1)" '[GET][search/issues][-f][q=repo:o/r is:pr is:merged "TK-12" in:title][-F][per_page=20] reason='
eq "H1 rc" "$(cat "$T/h-H1/rc")" 0
eq "H1 answer on stdout" "$(cat "$T/h-H1/out")" '{"answer":1}'
hrun H1b 'trk_gh_pr_search "repo:o/r is:pr is:merged head:ticket/TK-12"'
eq "H1b branch search request" "$(hcalls H1b)" '[GET][search/issues][-f][q=repo:o/r is:pr is:merged head:ticket/TK-12][-F][per_page=20] reason='
hrun H2 'GH_REASON=backstop trk_gh_pr_search q1; unset GH_REASON; TRK_SLUG=o/r trk_gh_pr_comments 3'
eq "H2 GH_REASON reaches gh_rest" "$(hcalls H2 | sed -n 1p | sed 's/.* reason=/reason=/')" "reason=backstop"
eq "H2 unset GH_REASON reaches it empty" "$(hcalls H2 | sed -n 2p | sed 's/.* reason=/reason=/')" "reason="
hrun H3 'TRK_SLUG=o/r trk_gh_pr_comments 12'
eq "H3 comments request" "$(hcalls H3)" '[GET][repos/o/r/issues/12/comments][-F][per_page=100] reason='
hrun H3b 'TRK_SLUG=example-org/cromford trk_gh_pr_comments 11620'
eq "H3b comments request" "$(hcalls H3b)" '[GET][repos/example-org/cromford/issues/11620/comments][-F][per_page=100] reason='
n=0
for args in 'trk_gh_pr_search ""' 'trk_gh_pr_search' \
            'TRK_SLUG=o trk_gh_pr_comments 12' 'TRK_SLUG=o/r/x trk_gh_pr_comments 12' \
            'TRK_SLUG= trk_gh_pr_comments 12' 'TRK_SLUG=o/r trk_gh_pr_comments 12a' \
            'TRK_SLUG=o/r trk_gh_pr_comments ""' 'TRK_SLUG=o/r trk_gh_pr_comments -1' \
            'unset -f gh_rest; trk_gh_pr_search q' 'unset -f gh_rest; TRK_SLUG=o/r trk_gh_pr_comments 12'; do
  n=$((n + 1))
  hrun "H4-$n" "$args"
  eq "H4 '$args' rc" "$(cat "$T/h-H4-$n/rc")" 1
  eq "H4 '$args' sends nothing" "$(hcalls "H4-$n")" ""
done
for r in 44 75; do
  mkdir -p "$T/h-H5-$r"; echo "$r" > "$T/h-H5-$r/gh.rc"; echo 503 > "$T/h-H5-$r/gh.status"
  hrun "H5-$r" 'TRK_SLUG=o/r trk_gh_pr_comments 7 >/dev/null; rc=$?; echo "rc=$rc status=$GH_REST_STATUS"; exit $rc'
  eq "H5 rc $r passes through" "$(cat "$T/h-H5-$r/rc")" "$r"
  eq "H5 GH_REST_STATUS visible to the caller (rc $r)" "$(cat "$T/h-H5-$r/out")" "rc=$r status=503"
done
mkdir -p "$T/h-H6"
out=$(bash -c '. "$1"; . "$1"; command -v gh_rest || echo none' _ "$SEAM" 2>&1)
eq "H6 sourcing twice prints nothing and defines no gh_rest" "$out" "none"

# ── K: br_board_prefix ─────────────────────────────────────────────────────
# krun <root> <project> [HARNESS] — br_board_prefix in a fresh bash, H=<root>.
krun() { H="$1" HARNESS="${3:-}" bash -c '. "$0"; out=$(br_board_prefix "$1"); rc=$?; printf "%s|%s" "$out" "$rc"' "$KEYS" "$2"; }
mkh "$T/k1" "-";                              eq "K1 a GitHub-issues project" "$(krun "$T/k1" p)" "-|0"
mkh "$T/k2" "/api/board";                     eq "K2 a product board" "$(krun "$T/k2" p)" "/api/board|0"
mkh "$T/k3" "/api/accounting/requests-board"; eq "K3 a long prefix, verbatim" "$(krun "$T/k3" p)" "/api/accounting/requests-board|0"
mkh "$T/k4" "";                               eq "K4 an empty value" "$(krun "$T/k4" p)" "|1"
mkh "$T/k4b" "/api/board"; rm -f "$T/k4b/bin/fleet-conf.sh"
eq "K4 no fleet-conf.sh" "$(krun "$T/k4b" p)" "|1"
mkh "$T/k4c" "/api/board"; rm -f "$T/k4c/bin/lib/tracker.sh"
eq "K4 no tracker.sh under H" "$(krun "$T/k4c" p)" "|1"
mkh "$T/k5" "/api/board"; mkh "$T/k5other" "/wrong"
eq "K5 HARNESS elsewhere still reads H's fleet-conf" "$(krun "$T/k5" p "$T/k5other")" "/api/board|0"

# ── B: br_board_status ─────────────────────────────────────────────────────
{ extract "$RESOLVER" br_board_status; extract "$KEYS" br_trk br_board_prefix; } > "$T/bs.sh"
eq "B0 extracted br_board_status, br_trk, br_board_prefix" "$(grep -c '^br_.*() {' "$T/bs.sh")" 3
# brun <case> <prefix> [tickets code] — br_board_status fproj TK-231 against
# its own root and board fixture dir; prints "<out>|<rc>".
brun() {
  local R="$T/b-$1"
  mkh "$R" "$2"
  export FX="$R/fx"; mkdir -p "$FX"; : > "$FX/curl.argv"
  printf '[{"id":"b1"}]' > "$FX/boards.body"
  printf '[{"id":"t1","key":"TK-231","status":"done"}]' > "$FX/tickets.body"
  [ -n "${3:-}" ] && printf '%s' "$3" > "$FX/boards.code"
  [ -n "${4:-}" ] && rm -f "$R/bin/lib/tracker/board.sh" "$R/bin/lib/tracker.sh"
  H="$R" bash -c '. "$0"; out=$(br_board_status "$@"); rc=$?; printf "%s|%s" "$out" "$rc"' "$T/bs.sh" fproj TK-231
}
eq "B1 a listed done ticket" "$(brun B1 /api/board)" "done|0"
b2=$(sed -n 1p "$T/b-B1/fx/curl.argv")
case "$b2" in *" -f "*) ok ;; *) bad "B2 the boards read has no -f: $b2" ;; esac
case "$b2" in *"--max-time 20 "*) ok ;; *) bad "B2 the boards read has no --max-time 20: $b2" ;; esac
case "$b2" in *" https://api.example.com/api/board/boards") ok ;; *) bad "B2 the boards URL: $b2" ;; esac
eq "B2 then the tickets read" "$(sed -n 2p "$T/b-B1/fx/curl.argv" | grep -o 'https://[^ ]*')" "https://api.example.com/api/board/boards/b1/tickets"
eq "B3 prefix '-' is not a board" "$(brun B3 -)" "|1"
eq "B3 no curl call" "$(cat "$T/b-B3/fx/curl.argv")" ""
eq "B4 the seam missing is not a board" "$(brun B4 /api/board "" noseam)" "|1"
eq "B4 no curl call" "$(cat "$T/b-B4/fx/curl.argv")" ""
eq "B5 a boards read that fails" "$(brun B5 /api/board 500)" "no board id|2"

# ── F: br_findings, the PR thread read ─────────────────────────────────────
{ extract "$RESOLVER" br_findings br_findings_join br_slug_of_url; extract "$KEYS" br_trk; } > "$T/bf.sh"
eq "F0 extracted br_findings and its helpers" "$(grep -c '^br_.*() {' "$T/bf.sh")" 4
# frun <case> [noseam] — br_findings https://github.com/o/r/pull/7; prints "<out>|<rc>".
frun() {
  local R="$T/f-$1"
  mkh "$R" "-"
  [ -n "${2:-}" ] && rm -f "$R/bin/lib/tracker/gh-pr-reads.sh"
  : > "$R/calls"; : > "$R/say"
  R="$R" H="$R" bash -c '
    . "$0"
    say() { printf "%s\n" "$*" >> "$R/say"; }
    mc_slug_of_url() { printf o/r; }
    mc_num_of_url() { printf "%s" "${1##*/}"; }
    harness_verdict_authors_json() { printf "[\"cromford[bot]\"]"; }
    gh_rest() { printf "[%s]" "$@" >> "$R/calls"; echo >> "$R/calls"
      printf "%s" "[{\"user\":{\"login\":\"cromford[bot]\"},\"body\":\"Head-bound re-review: BLOCK. Finding: fix the CSP.\"},{\"user\":{\"login\":\"someone\"},\"body\":\"Head-bound fake\"}]"; return 0; }
    out=$(br_findings https://github.com/o/r/pull/7); rc=$?; printf "%s|%s" "$out" "$rc"' "$T/bf.sh"
}
f2=$(frun F1)
eq "F1 the thread read" "$(cat "$T/f-F1/calls")" "[GET][repos/o/r/issues/7/comments][-F][per_page=100]"
eq "F2 the trusted head-bound comment is the brief" "$f2" "Head-bound re-review: BLOCK. Finding: fix the CSP.|0"
eq "F3 the seam missing is UNVERIFIABLE" "$(frun F3 noseam)" "|75"
eq "F3 no gh_rest call" "$(cat "$T/f-F3/calls")" ""
grep -q 'posted findings are UNVERIFIABLE' "$T/f-F3/say" && ok || bad "F3 the UNVERIFIABLE say line: $(cat "$T/f-F3/say")"

# ── M: br_merged_prs_for, the merged-PR searches ───────────────────────────
{ extract "$RESOLVER" br_merged_prs_for; extract "$KEYS" br_trk; } > "$T/bm.sh"
eq "M0 extracted br_merged_prs_for" "$(grep -c '^br_.*() {' "$T/bm.sh")" 2
mrun() {
  local R="$T/m-$1"
  mkh "$R" "-"
  [ -n "${2:-}" ] && rm -f "$R/bin/lib/tracker/gh-pr-reads.sh"
  : > "$R/calls"; : > "$R/say"
  _BRMR_GH=1 R="$R" H="$R" bash -c '
    . "$0"
    say() { printf "%s\n" "$*" >> "$R/say"; }
    mc_num_of_url() { printf "%s" "${1##*/}"; }
    gh_rest() { printf "[%s]" "$@" >> "$R/calls"; echo >> "$R/calls"
      case "$2" in
        search/issues) case "$4" in *in:title) echo "{\"items\":[{\"html_url\":\"https://github.com/o/r/pull/5\"}]}" ;; *) echo "{\"items\":[]}" ;; esac ;;
        repos/o/r/pulls/5) echo "{\"merged_at\":\"2026-12-01T00:00:00Z\",\"head\":{\"ref\":\"ticket/TK-12\"},\"title\":\"TK-12: x\"}" ;;
      esac; return 0; }
    out=$(br_merged_prs_for o/r TK-12); rc=$?; printf "%s|%s" "$out" "$rc"' "$T/bm.sh"
}
m2=$(mrun M1)
eq "M1 the two searches" "$(grep 'search/issues' "$T/m-M1/calls")" '[GET][search/issues][-f][q=repo:o/r is:pr is:merged "TK-12" in:title][-F][per_page=20]
[GET][search/issues][-f][q=repo:o/r is:pr is:merged head:ticket/TK-12][-F][per_page=20]'
eq "M2 a merged hit prints its TSV row" "$m2" "$(printf 'https://github.com/o/r/pull/5\t2026-12-01T00:00:00Z\tticket/TK-12|0')"
eq "M3 the seam missing is rc 75" "$(mrun M3 noseam)" "|75"
eq "M3 no gh_rest call" "$(cat "$T/m-M3/calls")" ""

# ── D1: bdn_human ──────────────────────────────────────────────────────────
{ extract "$DECLINE" bdn_human; extract "$KEYS" br_trk br_board_prefix; } > "$T/bd.sh"
eq "D0 extracted bdn_human" "$(grep -c '^b[dr][a-z_]*() {' "$T/bd.sh")" 3
drun() { # drun <case> <prefix>
  local R="$T/d-$1"
  mkh "$R" "$2"
  : > "$R/calls"; mkdir -p "$R/st"
  printf '#!/bin/bash\necho "lane-alert $1" >> "%s/calls"\n' "$R" > "$R/bin/lane-alert.sh"; chmod +x "$R/bin/lane-alert.sh"
  R="$R" H="$R" ST="$R/st" bash -c '
    . "$0"
    say() { :; }
    br_load() { echo "{\"decline_next\":{\"since\":1}}"; }
    br_sup_write() { return 0; }
    cm_has() { return 1; }
    cm_put() { return 1; }
    br_issue_comment() { echo "issue-comment $1#$2" >> "$R/calls"; return 0; }
    br_pr_comment() { echo "pr-comment $1" >> "$R/calls"; return 0; }
    bdn_human dproj dproj-TK-12 dproj-TK-12 ci-red https://github.com/o/r/pull/9 o/r 9 abcdef1234567890 3 BLOCK' "$T/bd.sh"
}
drun board /api/board
eq "D1 a product board: one lane alert, no comment" "$(cat "$T/d-board/calls")" "lane-alert blocked-resolver"
drun issues -
eq "D1 GitHub issues: the issue comment" "$(cat "$T/d-issues/calls")" "issue-comment o/r#12"

# ── W: the split watchdog ──────────────────────────────────────────────────
{ extract "$WATCHDOG" inapp_families run_project knum; } > "$T/sw.sh"
eq "W0 extracted inapp_families, run_project, knum" "$(grep -cE '^(inapp_families|run_project|knum)\(\)' "$T/sw.sh")" 3
# wrun <case> <shell code> — in a fresh bash: SELF=$R/bin (fleet-conf.sh and
# internal-token-for.sh doubles), the seam libs the lane sources out of the
# repo, a TMP and an env dir.
wrun() {
  local R="$T/w-$1"
  mkh "$R" "${3:-/api/board}"
  export FX="$R/fx"; mkdir -p "$FX" "$R/tmp" "$R/env"; : > "$FX/curl.argv"; : > "$R/calls"
  printf '[{"id":"b1"}]' > "$FX/boards.body"
  printf '[]' > "$FX/tickets.body"
  R="$R" H="$R" SELF="$R/bin" TMP="$R/tmp" HENV="$R/env" TAB=$'\t' bash -c '
    . "$1"/bin/lib/tracker.sh || exit 98
    . "$1"/bin/lib/tracker/board.sh || exit 98
    . "$1"/bin/lib/curl-auth.sh || exit 98
    . "$0"
    eval "$2"' "$T/sw.sh" "$DIR" "$2"
}
wcase() { # wcase <case> <boards body> <boards code|-> [curl rc] — prints inapp_families' deferred count
  wrun "$1" '
    printf "%s" "$W_BODY" > "$FX/boards.body"
    [ "$W_CODE" = - ] || printf "%s" "$W_CODE" > "$FX/boards.code"
    [ -n "$W_RC" ] && printf "%s" "$W_RC" > "$FX/curl.rc"
    inapp_families wproj /api/board'
}
W_BODY='[{"id":"b1"}]' W_CODE=- W_RC= ; export W_BODY W_CODE W_RC
eq "W1 a 200 list proceeds (0 deferred)" "$(wcase W1)" 0
w1=$(sed -n 1p "$T/w-W1/fx/curl.argv")
case "$w1" in *"-f --max-time 30 "*" https://api.example.com/api/board/boards") ok ;; *) bad "W1 the boards read: $w1" ;; esac
eq "W1 then the tickets of b1" "$(sed -n 2p "$T/w-W1/fx/curl.argv" | grep -o 'https://[^ ]*')" "https://api.example.com/api/board/boards/b1/tickets"
export W_BODY='{"boards":[{"id":"b1"}]}'
eq "W2 a 200 {boards:[...]} proceeds" "$(wcase W2)" 0
eq "W2 the tickets of b1 read" "$(grep -c '/boards/b1/tickets' "$T/w-W2/fx/curl.argv")" 1
export W_BODY='[{"id":"b1"}]' W_CODE=500
eq "W3 a 500 is deferred" "$(wcase W3)" 1
export W_CODE=401
eq "W3 a 401 is deferred" "$(wcase W3b)" 1
export W_BODY='{"error":"x"}' W_CODE=-
eq "W4 a 200 error object is deferred" "$(wcase W4)" 1
eq "W4 no tickets read" "$(grep -c '/tickets' "$T/w-W4/fx/curl.argv")" 0
export W_BODY=''
eq "W4 a 200 empty body is deferred" "$(wcase W4b)" 1
export W_BODY='[{"id":"b1"}]' W_RC=7
eq "W5 a curl that cannot connect is deferred" "$(wcase W5)" 1
export W_RC=
# W6: run_project picks the GitHub path on prefix '-' and sends no board curl.
W6CODE='
  lane_env_apply() { :; }; routing_builder() { echo box; }
  gh_families() { echo "gh $*" >> "$R/calls"; : > "$TMP/fam.list"; echo 0; }
  inapp_families() { echo "inapp $*" >> "$R/calls"; : > "$TMP/fam.list"; echo 0; }
  run_project wproj 0'
eq "W6 prefix '-': the count line" "$(wrun W6 "$W6CODE" -)" "0 0 0 0 0"
eq "W6 prefix '-': the GitHub path" "$(cat "$T/w-W6/calls")" "gh wproj o/r 25"
eq "W6 prefix '-': no board curl" "$(cat "$T/w-W6/fx/curl.argv")" ""
wrun W6b "$W6CODE" /api/board >/dev/null
eq "W6 a product board: the in-app path with its prefix" "$(cat "$T/w-W6b/calls")" "inapp wproj /api/board"

# ── R: the ratchet ─────────────────────────────────────────────────────────
THREE="bin/blocked-resolver.d/bh-9282-decline-next.sh bin/blocked-resolver.sh bin/split-watchdog.sh"
for f in $THREE; do
  eq "R1 $f on the allowlist" "$(grep -cxF "$f" "$ALLOW")" 0
  # The direct-call awk of tdc_scan (tests/tracker-direct-calls-ratchet.bh-7919-test.sh).
  hits=$(awk '
      /^[[:space:]]*#/ { next }
      /(^|[^A-Za-z0-9_])board_prefix([^A-Za-z0-9_]|$)/ ||
      (/gh_rest|gh api|gh-rest-shim/ && /\/issues/) ||
      /(^|[^A-Za-z0-9_-])gh issue([^A-Za-z0-9_]|$)/ ||
      (/curl/ && (/\/tickets/ || /\/boards/)) { print }
    ' "$DIR/$f")
  eq "R1 direct calls left in $f" "$hits" ""
done
# R2, the rest of the list: this ticket's own diff of the allowlist only
# deletes the three lines. Scoped to the PR: once it merges, the range holds
# no BH-11620 commit and the check is skipped (D57).
base=$(git -C "$DIR" merge-base HEAD origin/main 2>/dev/null) || base=""
# pr-scoped: ok skipped when the range holds no BH-11620 commit
own=$( [ -n "$base" ] && git -C "$DIR" log --format=%h --grep='BH-11620' "$base..HEAD" 2>/dev/null)
if [ -z "$own" ]; then
  echo "R2: no BH-11620 commit after the merge base, allowlist diff check skipped"
else
  # pr-scoped: ok runs only while the range holds this ticket's commits
  d=$(git -C "$DIR" diff "$base" HEAD -- tests/fixtures/tracker-direct-allowlist.txt | grep -E '^[-+][^-+]')
  eq "R2 the allowlist diff adds nothing" "$(grep '^+' <<<"$d")" ""
  eq "R2 the allowlist diff deletes only the three" "$(grep '^-' <<<"$d" | sed 's/^-//' | LC_ALL=C sort | paste -sd' ' -)" \
    "$(printf '%s\n' $THREE | LC_ALL=C sort | paste -sd' ' -)"
fi

# No fixture token reached a terminal line.
leak=$(grep -rl -- "$TOK" "$T"/h-*/out 2>/dev/null)
eq "X1 no token value on a helper's stdout" "$leak" ""

echo "tracker-resolver-watchdog: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
