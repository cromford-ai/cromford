#!/bin/bash
# tests/tracker-thread-readers.bh-11453-test.sh — BH-11453 (slice C4 of
# BH-7923, slice C0): six thread readers move onto the tracker contract. The
# GitHub reads of bin/lib/plan-thread.sh, untrusted-input.sh, spec-repos.sh,
# perf-ticket.sh, gate-self-comments.sh and stall-alerts.sh go through the
# GitHub adapter (bin/lib/tracker/github-issues.sh), and the board prefix of
# plan-thread and untrusted-input through tracker_board_prefix. Each request
# keeps its path and argument list, so the ETag cache key does not change.
#
#   H1-H6  the two new adapter helpers: exact request, GH_REASON, guards, rc
#   P1-P5  ptg_check: the GitHub arm, the in-app arm, near misses, unreadable,
#          no adapter, and the prefix comes from tracker_board_prefix
#   U1-U6  ui_check: the same for untrusted-input (an empty prefix is the
#          no-board rc 0 it was before)
#   S1-S4  spec_repos_load: token, cache, rc 44, no adapter
#   T1-T4  pt_classify_issue: request, label, rc 44, no adapter
#   G1-G3  gate_self_absorb: the since read, rc 75, no adapter
#   A1-A5  stall_hold_candidates and stall_parent_judge
#   R1-R2  the ratchet awk finds nothing in the six; the allowlist lost them
#   X1     no real gh or curl call; no token value on stdout or stderr
#
# Zero network: gh_rest is a shell double, gh and curl are PATH doubles that
# record and fail. Every case writes its own call log under its own dir.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/tracker-thread-readers.bh-11453-test.sh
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
unset GH_TOKEN GH_REASON GH_ISSUES_REPO JOBS_URL HARNESS_SECRET SPEC_REPOS_GH_TOKEN \
      GATE_SELF_ABSORB GATE_SELF_MAX_ROWS GATE_SELF_SLACK_S PERF_TICKET_CATALOG 2>/dev/null
export HARNESS_SELF_APPS="cromford"
TOK="tok-fixture-x"
SIXLIBS="bin/lib/gate-self-comments.sh bin/lib/perf-ticket.sh bin/lib/plan-thread.sh bin/lib/spec-repos.sh bin/lib/stall-alerts.sh bin/lib/untrusted-input.sh"

# ── the trees: H has every closure, M is H without the GitHub adapter ──────
mkdir -p "$T/fakebin" "$T/tmp"
for b in gh curl; do
  printf '#!/bin/bash\nprintf "%%s %%s\\n" "%s" "$*" >> "%s/fake.calls"\nexit 1\n' "$b" "$T" > "$T/fakebin/$b"
done
chmod +x "$T/fakebin/gh" "$T/fakebin/curl"
: > "$T/fake.calls"
export PATH="$T/fakebin:$PATH" TMPDIR="$T/tmp"

mktree() { # mktree <dir>
  local d="$1" l
  mkdir -p "$d/bin/lib" "$d/state" "$d/logs" "$d/flags" "$d/env"
  : > "$d/env/global.env"
  for l in $SIXLIBS; do
    scratch_install_closure "$l" "$d" > /dev/null || bad "setup: the closure of $l did not install in $d"
  done
  # fleet-conf double: board_prefix from FC_PREFIX (empty = refusal, rc 1).
  cat > "$d/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$2" in
  board_prefix) [ -n "${FC_PREFIX-}" ] || exit 1; printf '%s\n' "$FC_PREFIX" ;;
  repo) echo o/r ;;
  prod) echo - ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$d/bin/fleet-conf.sh"
}
H="$T/h"; mktree "$H"
M="$T/m"; mktree "$M"; rm -f "$M/bin/lib/tracker/github-issues.sh"
[ ! -e "$M/bin/lib/tracker/github-issues.sh" ] && ok || bad "setup: M still has the adapter"

# The doubles every case sources before the lib. gh_rest logs
# `<GH_REASON>|<GH_TOKEN>|<args>` and answers from $FX (path TAB rc TAB body),
# an unknown path is 44. gh_rest_comment, setting_get and lane_switch are
# defined so no lib sources the real ones over the double.
cat > "$T/stubs.sh" <<'SH'
gh_rest() {
  printf '%s|%s|%s\n' "${GH_REASON-<unset>}" "${GH_TOKEN-<unset>}" "$*" >> "$CALLS"
  local line rc
  line=$(awk -F'\t' -v p="${2:-}" '$1 == p {print; exit}' "$FX" 2>/dev/null)
  [ -n "$line" ] || { GH_REST_STATUS=404; return 44; }
  rc=$(cut -f2 <<<"$line")
  if [ "$rc" = 0 ]; then GH_REST_STATUS=200; else GH_REST_STATUS=503; fi
  cut -f3- <<<"$line"
  return "$rc"
}
gh_rest_comment() { echo "gh_rest_comment $*" >> "$CALLS"; return 1; }
setting_get() { return 2; }
lane_switch() { return 1; }
ui_probe() { local rc; ui_check "$@"; rc=$?; printf 'NOTE=%s\nSRC=%s\n' "$UI_NOTE" "$UI_SRC"; return "$rc"; }
spec_twice() { local rc; spec_repos_load "$@"; spec_repos_load "$@"; rc=$?; printf 'SPEC=%s\n' "$SPEC_REPOS"; return "$rc"; }
SH

# A fresh case dir $C with its own call log and fixture file.
newcase() { C="$T/case-$1"; scratch_rm "$C"; mkdir -p "$C"; : > "$C/calls"; : > "$C/fx"; }
fx() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$C/fx"; }
calls() { cut -d'|' -f3- "$C/calls"; }
# run <tree> <lib-rel> <cmd...> — the stubs, then the lib from <tree>, then the
# command; stdout in $C/out, stderr in $C/err; prints the rc.
run() {
  local tree="$1" lib="$2"; shift 2
  HARNESS="$tree" CALLS="$C/calls" FX="$C/fx" STUBS="$T/stubs.sh" \
    bash -c '. "$STUBS" || exit 98; . "$1" || exit 99; shift; "$@"' _ "$tree/$lib" "$@" > "$C/out" 2> "$C/err"
  echo "$?"
}
# adapter <cmd...> — the adapter alone, with the stubs.
adapter() { run "$H" bin/lib/tracker/github-issues.sh "$@"; }

# ── H: the two adapter helpers ─────────────────────────────────────────────
newcase H1
rc=$(TRK_SLUG=o/r GH_REASON=triage-gate adapter trk_gh_comments_since_form 12 2026-12-01T00:00:00Z 2)
eq "H1 rc" "$rc" 44
eq "H1 request" "$(calls)" "GET repos/o/r/issues/12/comments -f since=2026-12-01T00:00:00Z -F per_page=100 -F page=2"
eq "H1 reason" "$(cut -d'|' -f1 "$C/calls")" "triage-gate"

newcase H2
fx "repos/o/r/issues/12/comments" 0 '[{"id":1}]'
rc=$(TRK_SLUG=o/r adapter trk_gh_comments_since_form 12 2026-12-01T00:00:00.123Z 3)
eq "H2 rc" "$rc" 0
eq "H2 request keeps the fraction" "$(calls)" "GET repos/o/r/issues/12/comments -f since=2026-12-01T00:00:00.123Z -F per_page=100 -F page=3"
eq "H2 body" "$(cat "$C/out")" '[{"id":1}]'

newcase H3
HOLDP='search/issues?q=repo:o/r+is:issue+is:open+label:ai-build+HOLD+in:comments&sort=updated&order=asc&per_page=100'
fx "$HOLDP" 0 '{"total_count":0,"items":[]}'
rc=$(TRK_SLUG=o/r GH_REASON=issue-comment-text adapter trk_gh_hold_search_raw)
eq "H3 rc" "$rc" 0
eq "H3 request" "$(calls)" "GET $HOLDP"
eq "H3 reason" "$(cut -d'|' -f1 "$C/calls")" "issue-comment-text"

newcase H4
h4() { # h4 <label> <slug> <args...> — rc 1 and no call
  local label="$1" slug="$2" rc; shift 2
  : > "$C/calls"
  rc=$(TRK_SLUG="$slug" adapter trk_gh_comments_since_form "$@")
  [ "$rc" = 1 ] && [ ! -s "$C/calls" ] && ok || bad "H4 $label: rc $rc, calls '$(calls)', wanted rc 1 and no call"
}
h4 "slug o" o 12 2026-12-01T00:00:00Z 1
h4 "slug o/r/x" o/r/x 12 2026-12-01T00:00:00Z 1
h4 "number 12a" o/r 12a 2026-12-01T00:00:00Z 1
h4 "page 0" o/r 12 2026-12-01T00:00:00Z 0
h4 "page 10000" o/r 12 2026-12-01T00:00:00Z 10000
h4 "page empty" o/r 12 2026-12-01T00:00:00Z ''
h4 "since with a space" o/r 12 '2026-12-01 00:00' 1
h4 "since empty" o/r 12 '' 1
h4 "since injected" o/r 12 'x&page=9' 1
h4 "since injected after a date" o/r 12 '2026-12-01&page=9' 1

newcase H5
for s in o o/r/x '' 'o/r x'; do
  : > "$C/calls"
  rc=$(TRK_SLUG="$s" adapter trk_gh_hold_search_raw)
  [ "$rc" = 1 ] && [ ! -s "$C/calls" ] && ok || bad "H5 slug '$s': rc $rc, calls '$(calls)', wanted rc 1 and no call"
done

newcase H6
fx "repos/o/r/issues/12/comments" 75 ''
fx "$HOLDP" 75 ''
eq "H6 since_form rc 75 passes" "$(TRK_SLUG=o/r adapter trk_gh_comments_since_form 12 2026-12-01T00:00:00Z 1)" 75
eq "H6 hold search rc 75 passes" "$(TRK_SLUG=o/r adapter trk_gh_hold_search_raw)" 75
eq "H6 unset reason is sent empty" "$(cut -d'|' -f1 "$C/calls" | paste -sd, -)" ","

# ── P: ptg_check (bin/lib/plan-thread.sh) ──────────────────────────────────
# Page 1 holds 100 old comments, page 2 three: two reads, then the classify.
page_json() { jq -nc --argjson n "$1" '[range($n) | {id: (1000 + .), user: {login: "alice", type: "User"}, created_at: "2026-01-01T00:00:00Z", updated_at: "2026-01-01T00:00:00Z", body: "old"}]'; }
ptg() { run "$1" bin/lib/plan-thread.sh ptg_check proj BH-12 "$C/plan.md" 2026-12-01T00:00:00Z; }

newcase P1
echo "# plan" > "$C/plan.md"
fx "repos/o/r/issues/12/comments?per_page=100&page=1" 0 "$(page_json 100)"
fx "repos/o/r/issues/12/comments?per_page=100&page=2" 0 "$(page_json 3)"
rc=$(FC_PREFIX=- ptg "$H")
eq "P1 rc" "$rc" 0
eq "P1 requests" "$(calls | paste -sd' ' -)" "GET repos/o/r/issues/12/comments?per_page=100&page=1 GET repos/o/r/issues/12/comments?per_page=100&page=2"
eq "P1 verdict" "$(cut -f1 "$C/out")" ok

newcase P2
echo "# plan" > "$C/plan.md"
for pf in /api/board ' - ' '--'; do
  : > "$C/calls"
  rc=$(FC_PREFIX="$pf" ptg "$H")
  [ "$rc" = 0 ] && [ "$(cut -f1 "$C/out")" = n/a ] && [ ! -s "$C/calls" ] && ok \
    || bad "P2 prefix '$pf': rc $rc out '$(cat "$C/out")' calls '$(calls)', wanted n/a rc 0 and no call"
done

newcase P3
echo "# plan" > "$C/plan.md"
rc=$(FC_PREFIX='' ptg "$H")
eq "P3 rc" "$rc" 2
eq "P3 verdict" "$(cut -f1 "$C/out")" unreadable
eq "P3 calls" "$(calls)" ""

newcase P4
echo "# plan" > "$C/plan.md"
fx "repos/o/r/issues/12/comments?per_page=100&page=1" 0 '[]'
rc=$(FC_PREFIX=- ptg "$M")
eq "P4 no adapter rc" "$rc" 2
eq "P4 no adapter verdict" "$(cut -f1 "$C/out")" unreadable
eq "P4 no adapter calls" "$(calls)" ""

newcase P5
# The prefix comes from tracker_board_prefix: a double that says `-` wins
# over a fleet-conf that says in-app.
echo "# plan" > "$C/plan.md"
fx "repos/o/r/issues/12/comments?per_page=100&page=1" 0 '[]'
printf 'tracker_board_prefix() { echo -; }\n' >> "$C/tbp.sh"
rc=$(HARNESS="$H" CALLS="$C/calls" FX="$C/fx" STUBS="$T/stubs.sh" FC_PREFIX=/api/board \
  bash -c '. "$STUBS"; . "$1"; . "$2"; ptg_check proj BH-12 "$3" 2026-12-01T00:00:00Z' _ "$C/tbp.sh" "$H/bin/lib/plan-thread.sh" "$C/plan.md" > "$C/out" 2>&1; echo $?)
eq "P5 rc" "$rc" 0
eq "P5 the GitHub arm ran" "$(calls)" "GET repos/o/r/issues/12/comments?per_page=100&page=1"

# ── U: ui_check (bin/lib/untrusted-input.sh) ───────────────────────────────
ui() { run "$1" bin/lib/untrusted-input.sh ui_probe proj BH-7 7 "$C/d"; }
note() { sed -n 's/^NOTE=//p' "$C/out"; }

newcase U1
fx "repos/o/r/issues/7" 0 '{"number":7,"title":"Add a sort","body":"Sort the name column."}'
fx "repos/o/r/issues/7/comments?per_page=100&page=1" 0 '[{"id":1,"user":{"login":"alice","type":"User"},"body":"thanks"}]'
rc=$(FC_PREFIX=- ui "$H")
eq "U1 rc" "$rc" 0
eq "U1 requests" "$(calls | paste -sd' ' -)" "GET repos/o/r/issues/7 GET repos/o/r/issues/7/comments?per_page=100&page=1"
eq "U1 source" "$(sed -n 's/^SRC=//p' "$C/out")" gh
grep -q 'Sort the name column' "$C/d/untrusted-input.txt" && grep -q thanks "$C/d/untrusted-input.txt" && ok \
  || bad "U1 the scanned text must hold the body and the comment: $(cat "$C/d/untrusted-input.txt" 2>/dev/null)"

newcase U2
for pf in /api/board ' - '; do
  : > "$C/calls"
  rc=$(FC_PREFIX="$pf" ui "$H")
  [ "$rc" = 2 ] && [ ! -s "$C/calls" ] && [ "$(note)" = "no prod origin, token or ticket id for proj" ] && ok \
    || bad "U2 prefix '$pf': rc $rc note '$(note)' calls '$(calls)', wanted the in-app arm with no gh_rest call"
done

newcase U3
# An empty prefix (a fleet-conf refusal) is the no-board answer it was before:
# rc 0, nothing scanned, no read.
rc=$(FC_PREFIX='' ui "$H")
eq "U3 rc" "$rc" 0
eq "U3 note" "$(note)" "no-board (nothing to scan)"
eq "U3 calls" "$(calls)" ""

newcase U4
fx "repos/o/r/issues/7" 75 ''
rc=$(FC_PREFIX=- ui "$H")
eq "U4 rc" "$rc" 2
eq "U4 note" "$(note)" "issue read rc=75"
eq "U4 requests" "$(calls)" "GET repos/o/r/issues/7"

newcase U5
fx "repos/o/r/issues/7" 0 '{"number":7,"title":"t","body":"b"}'
rc=$(FC_PREFIX=- ui "$M")
eq "U5 no adapter rc" "$rc" 2
eq "U5 no adapter calls" "$(calls)" ""

newcase U6
fx "repos/o/r/issues/7" 0 '{"number":7,"title":"t","body":"b"}'
fx "repos/o/r/issues/7/comments?per_page=100&page=1" 0 '[]'
printf 'tracker_board_prefix() { echo -; }\n' > "$C/tbp.sh"
rc=$(HARNESS="$H" CALLS="$C/calls" FX="$C/fx" STUBS="$T/stubs.sh" FC_PREFIX=/api/board \
  bash -c '. "$STUBS"; . "$1"; . "$2"; ui_probe proj BH-7 7 "$3"' _ "$C/tbp.sh" "$H/bin/lib/untrusted-input.sh" "$C/d" > "$C/out" 2>&1; echo $?)
eq "U6 rc" "$rc" 0
eq "U6 the GitHub arm ran" "$(calls | paste -sd' ' -)" "GET repos/o/r/issues/7 GET repos/o/r/issues/7/comments?per_page=100&page=1"

# ── S: spec_repos_load (bin/lib/spec-repos.sh) ─────────────────────────────
newcase S1
fx "repos/o/r/issues/3505" 0 '{"number":3505,"body":"Spec-repo: o/spec\n"}'
rc=$(SPEC_REPOS_GH_TOKEN="$TOK" run "$H" bin/lib/spec-repos.sh spec_twice o/r 3505)
eq "S1 rc" "$rc" 0
eq "S1 request and token" "$(cut -d'|' -f2- "$C/calls" | head -1)" "$TOK|GET repos/o/r/issues/3505"
eq "S1 list" "$(sed -n 's/^SPEC=//p' "$C/out")" o/spec
eq "S2 second load is cached (one call)" "$(wc -l < "$C/calls" | tr -d ' ')" 1

newcase S3
rc=$(run "$H" bin/lib/spec-repos.sh spec_repos_load o/r 3505)
eq "S3 rc 44 read" "$rc" 2
eq "S3 request" "$(calls)" "GET repos/o/r/issues/3505"

newcase S4
fx "repos/o/r/issues/3505" 0 '{"number":3505,"body":"Spec-repo: o/spec\n"}'
rc=$(run "$M" bin/lib/spec-repos.sh spec_repos_load o/r 3505)
eq "S4 no adapter rc" "$rc" 2
eq "S4 no adapter calls" "$(calls)" ""

# ── T: pt_classify_issue (bin/lib/perf-ticket.sh) ──────────────────────────
export PERF_TICKET_CATALOG="$DIR/catalog/perf-ticket.tsv"
newcase T1
fx "repos/o/r/issues/9" 0 '{"number":9,"title":"Speed up the list","body":"x","labels":[{"name":"perf"}]}'
rc=$(run "$H" bin/lib/perf-ticket.sh pt_classify_issue o/r 9)
eq "T1 request" "$(calls)" "GET repos/o/r/issues/9"
eq "T2 rc" "$rc" 0
eq "T2 label" "$(cat "$C/out")" "perf label:perf"

newcase T3
rc=$(run "$H" bin/lib/perf-ticket.sh pt_classify_issue o/r 9)
eq "T3 rc 44 read" "$rc" 3
grep -q 'perf-ticket: unknown (#9 HTTP' "$C/err" && ok || bad "T3 error text: $(cat "$C/err")"

newcase T4
fx "repos/o/r/issues/9" 0 '{"number":9,"title":"t","body":"x","labels":[{"name":"perf"}]}'
rc=$(run "$M" bin/lib/perf-ticket.sh pt_classify_issue o/r 9)
eq "T4 no adapter rc" "$rc" 3
eq "T4 no adapter calls" "$(calls)" ""
unset PERF_TICKET_CATALOG

# ── G: gate_self_absorb (bin/lib/gate-self-comments.sh) ────────────────────
LIVE='[{"number":5,"state":"open","title":"x","comments":3,"updatedAt":"2026-12-02T00:00:00Z"}]'
LMETA='{"5":"hash-fixture-1"}'
gsetup() {
  mkdir -p "$C/h/state"
  printf '%s\n' '{"issues":[{"number":5,"state":"open","title":"x","comments":2,"updatedAt":"2026-12-01T00:00:00Z"}],"meta":{"5":"hash-fixture-1"}}' > "$C/gate.json"
}
gsa() { run "$1" bin/lib/gate-self-comments.sh gate_self_absorb "$C/h" proj o/r "$LIVE" "$C/gate.json" "$LMETA"; }

newcase G1
gsetup
fx "repos/o/r/issues/5/comments" 0 '[{"id":1,"user":{"login":"cromford[bot]","type":"Bot"},"created_at":"2026-12-01T23:59:58Z","updated_at":"2026-12-01T23:59:58Z","body":"status"}]'
rc=$(gsa "$H")
eq "G1 rc" "$rc" 0
eq "G1 request" "$(calls)" "GET repos/o/r/issues/5/comments -f since=2026-12-01T00:00:00Z -F per_page=100 -F page=1"
eq "G1 our comment is absorbed" "$(jq -c '.[0] | [.comments, .updatedAt]' "$C/out")" '[2,"2026-12-01T00:00:00Z"]'

newcase G2
gsetup
fx "repos/o/r/issues/5/comments" 75 ''
rc=$(gsa "$H")
eq "G2 rc" "$rc" 0
eq "G2 live JSON unchanged" "$(jq -c . "$C/out")" "$(jq -c . <<<"$LIVE")"
eq "G2 the fail-open streak counts" "$(cat "$C/h/state/proj.gate-self.failopen" 2>/dev/null)" 1

newcase G3
gsetup
fx "repos/o/r/issues/5/comments" 0 '[]'
rc=$(gsa "$M")
eq "G3 no adapter rc" "$rc" 0
eq "G3 no adapter calls" "$(calls)" ""
eq "G3 live JSON unchanged" "$(jq -c . "$C/out")" "$(jq -c . <<<"$LIVE")"

# ── A: stall_hold_candidates and stall_parent_judge (bin/lib/stall-alerts.sh)
newcase A1
fx "$HOLDP" 0 '{"total_count":1,"items":[{"number":3}]}'
rc=$(run "$H" bin/lib/stall-alerts.sh stall_hold_candidates o/r)
eq "A1 rc" "$rc" 0
eq "A1 request" "$(calls)" "GET $HOLDP"
eq "A1 items" "$(cat "$C/out")" '[{"number":3}]'

newcase A2
fx "$HOLDP" 0 '{"total_count":150,"items":[{"number":3}]}'
eq "A2 total_count 150 is rc 2" "$(run "$H" bin/lib/stall-alerts.sh stall_hold_candidates o/r)" 2

newcase A3
fx "repos/o/r/issues/40" 0 '{"number":40,"state":"closed"}'
rc=$(run "$H" bin/lib/stall-alerts.sh stall_parent_judge proj o/r 60 40 1700000000 '[]' '[]' BH)
eq "A3 rc" "$rc" 1
eq "A3 request" "$(calls)" "GET repos/o/r/issues/40"
eq "A3 verdict" "$(cat "$C/out")" "$(printf 'ok\tclosed')"

newcase A4
fx "repos/o/r/issues/40" 75 ''
rc=$(run "$H" bin/lib/stall-alerts.sh stall_parent_judge proj o/r 60 40 1700000000 '[]' '[]' BH)
eq "A4 rc" "$rc" 2
eq "A4 verdict" "$(cat "$C/out")" "$(printf 'unknown\tparent state unreadable')"

newcase A5
fx "$HOLDP" 0 '{"total_count":1,"items":[{"number":3}]}'
fx "repos/o/r/issues/40" 0 '{"number":40,"state":"closed"}'
eq "A5 no adapter: candidates rc 1" "$(run "$M" bin/lib/stall-alerts.sh stall_hold_candidates o/r)" 1
rc=$(run "$M" bin/lib/stall-alerts.sh stall_parent_judge proj o/r 60 40 1700000000 '[]' '[]' BH)
eq "A5 no adapter: parent rc" "$rc" 2
eq "A5 no adapter: parent verdict" "$(cat "$C/out")" "$(printf 'unknown\tparent state unreadable')"
eq "A5 no adapter calls" "$(calls)" ""

# ── R: the ratchet ─────────────────────────────────────────────────────────
for f in $SIXLIBS; do
  eq "R2 $f on the allowlist" "$(grep -cxF "$f" "$ALLOW")" 0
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
# deletes the six lines. Scoped to the PR: once it merges, the range holds no
# BH-11453 commit and the check is skipped (D57).
base=$(git -C "$DIR" merge-base HEAD origin/main 2>/dev/null) || base=""
# pr-scoped: ok skipped when the range holds no BH-11453 commit
own=$( [ -n "$base" ] && git -C "$DIR" log --format=%h --grep='BH-11453' "$base..HEAD" 2>/dev/null)
if [ -z "$own" ]; then
  echo "R2: no BH-11453 commit after the merge base, allowlist diff check skipped"
else
  # pr-scoped: ok runs only while the range holds this ticket's commits
  d=$(git -C "$DIR" diff "$base" HEAD -- tests/fixtures/tracker-direct-allowlist.txt | grep -E '^[-+][^-+]')
  eq "R2 the allowlist diff adds nothing" "$(grep '^+' <<<"$d")" ""
  eq "R2 the allowlist diff deletes only the six" "$(grep '^-' <<<"$d" | sed 's/^-//' | LC_ALL=C sort | paste -sd' ' -)" \
    "$(printf '%s\n' $SIXLIBS | LC_ALL=C sort | paste -sd' ' -)"
fi

# ── X1: no real vendor call, no token on a terminal ────────────────────────
eq "X1 gh and curl doubles saw no call" "$(cat "$T/fake.calls")" ""
leak=$(grep -rl -- "$TOK" "$T"/case-*/out "$T"/case-*/err 2>/dev/null)
eq "X1 no token value on stdout or stderr" "$leak" ""

echo "tracker-thread-readers: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
