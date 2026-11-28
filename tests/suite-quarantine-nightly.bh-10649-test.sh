#!/bin/bash
# tests/suite-quarantine-nightly.bh-10649-test.sh — BH-10649: a suite red in
# the newest scheduled nightly run on main, that no file changed in the night's
# range reaches (the suite itself, or a file its impact map names), and that has
# an open nightly ticket (`<!-- harness-nightly-red:<suite> -->`), gets one
# active suite_quarantine row linked to that ticket. Ratchets, lints and
# protected suites never do. The row is released by the existing sqh_release on
# the next green nightly. Knob SUITE_QUARANTINE_NIGHTLY=0 = today's behaviour.
#
# PINNED. The REAL bin/flaky-tier.sh and the REAL bin/lib/suite-quarantine-hub.sh.
# The jobs worker is a fake $HARNESS/bin/jobs-client.sh over the REAL
# bin/jobs-client.d verbs (the suite_quarantine rows live in a JSON file, one
# active row per (repo, suite), `created` / `updated` as the worker answers).
# gh is a PATH stub (runs listing, artifacts, zip, issues, the variable).
# $HARNESS/bin/test-impact.sh is a stub that answers from a fixture map. The
# night's range is a real scratch git repo at $REPOS_ROOT/cromford. No
# network. One HARNESS, TMPDIR and repo per case.
#   N1  red, unchanged range, open nightly ticket: 1 row linked to it, the runs
#       come through the real fetch (2 of 3 listed runs read), 0 issue POSTs,
#       CI_QUARANTINE carries the suite
#   N2  the range changes the suite: no row   N2b two red nights: 1 row
#   N3  the range changes a file the map names for the suite: no row
#   N4  a newer green nightly on another sha releases the row
#   N5  ratchet / lint suites: no row          N6 a named-protected suite: no row
#   N7  no ticket / a closed ticket / a longer suite's marker: no row
#   N8  SUITE_QUARANTINE_NIGHTLY=0: no runs listing, no row
#   N9  the link fails: row NULL, 0 issue POSTs; sqh_file links it next tick
#       by the nightly marker            N9b the put fails: no link call
#   N10 runs listing fails / N sha not in the repo: no row, one line each
#   N11 a gate row for a lint suite is not projected   N11b 4 candidates, cap 3
#   N12 empty range (P sha = N sha): 1 row, no select   N13 a change that
#       reaches only another suite: 1 row
#   N14 the select is the full corpus / fails: no row
#   N15 --dry-run: would: lines, no put, no link, no runs listing
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/suite-quarantine-nightly.bh-10649-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
LANE="$DIR/bin/flaky-tier.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
SLUG=example-org/cromford
X=tests/x.sh; Y=tests/y.sh
FAKE_NOW=1794657600            # 2026-11-14 12:00:00Z
TOKEN=ghp_FIXTURE_ADMIN_TOKEN

# ── the fake jobs worker (as tests/suite-quarantine.bh-9697-test.sh) ─────────
mkjc() {
  local h="$1" st="$2"
  mkdir -p "$h/bin" "$st"
  [ -f "$st/sq.json" ] || echo '[]' > "$st/sq.json"
  [ -f "$st/rows.json" ] || echo '{"rows":[]}' > "$st/rows.json"
  [ -f "$st/flakes.json" ] || echo '{"flakes":[]}' > "$st/flakes.json"
  cat > "$h/bin/jobs-client.sh" <<EOF
#!/bin/bash
ST="$st"
# shellcheck source=/dev/null
. "$DIR/bin/lib/jobs/cost.sh"
_jobs_req() {
  echo "JOBS \$1 \$2 \${3:-}" >> "\$ST/calls"
  local body="\${3:-}" now=2026-11-14T12:00:00Z c
  case "\$1 \${2%%\?*}" in
    "GET /api/metrics/flakes/quarantine") cat "\$ST/rows.json" ;;
    "GET /api/metrics/flakes") cat "\$ST/flakes.json" ;;
    "GET /api/suite-quarantine")
      jq -c '{rows: [.[] | select(.status == "active")] | sort_by(.suite)}' "\$ST/sq.json" ;;
    "POST /api/suite-quarantine")
      [ -f "\$ST/put.fail" ] && return 1
      c=\$(jq -r --argjson b "\$body" 'if any(.[]; .repo == \$b.repo and .suite == \$b.suite and .status == "active") then "false" else "true" end' "\$ST/sq.json")
      jq -c --argjson b "\$body" --arg t "\$now" 'if any(.[]; .repo == \$b.repo and .suite == \$b.suite and .status == "active") then .
        else . + [\$b + {id: (length + 1), status: "active", repair_issue: null, created_at: \$t}] end' "\$ST/sq.json" > "\$ST/s.tmp" \
        && mv "\$ST/s.tmp" "\$ST/sq.json"
      jq -c --argjson b "\$body" --argjson c "\$c" '{row: ([.[] | select(.repo == \$b.repo and .suite == \$b.suite and .status == "active")][0]), created: \$c}' "\$ST/sq.json" ;;
    "POST /api/suite-quarantine/issue")
      [ -f "\$ST/issue.fail" ] && return 1
      c=\$(jq -r --argjson b "\$body" '[.[] | select(.repo == \$b.repo and .suite == \$b.suite and .status == "active" and .repair_issue == null)] | length' "\$ST/sq.json")
      jq -c --argjson b "\$body" '[.[] | if .repo == \$b.repo and .suite == \$b.suite and .status == "active" and .repair_issue == null
        then .repair_issue = \$b.repair_issue else . end]' "\$ST/sq.json" > "\$ST/s.tmp" && mv "\$ST/s.tmp" "\$ST/sq.json"; echo "{\"updated\":\$c}" ;;
    "POST /api/suite-quarantine/release")
      jq -c --argjson b "\$body" --arg t "\$now" '[.[] | if .repo == \$b.repo and .suite == \$b.suite and .status == "active"
        then .status = "released" | .released_at = \$t | .main_sha_green = \$b.main_sha_green else . end]' "\$ST/sq.json" > "\$ST/s.tmp" \
        && mv "\$ST/s.tmp" "\$ST/sq.json"; echo '{"released":1}' ;;
    *) return 1 ;;
  esac
}
if [ "\${BASH_SOURCE[0]}" = "\$0" ]; then
  for f in "$DIR"/bin/jobs-client.d/*.sh; do . "\$f"; done
  v="jc_verb_\${1//-/_}"; shift
  command -v "\$v" >/dev/null 2>&1 || exit 2
  "\$v" "\$@"; exit \$?
fi
EOF
}

# hub <case> — a scratch HARNESS (libs, fake client, gh stub, test-impact stub,
# suites, protected list, admin token) and a scratch repo at $REPOS_ROOT.
hub() {
  local c="$1" h="$T/$1/h" fx="$T/$1/st"
  mkdir -p "$h/bin/lib/tracker" "$h/env" "$h/tests" "$h/catalog" "$T/$c/stubbin" "$fx/zip" "$T/$c/repos"
  for f in env-path.sh gh-rest.sh gh-rest-list.sh gh-rest-var.sh test-protected.sh gh-ci-read.sh flaky-tier-release.sh suite-quarantine-hub.sh; do
    ln -sf "$DIR/bin/lib/$f" "$h/bin/lib/$f"
  done
  ln -sf "$DIR/bin/lib/tracker.sh" "$h/bin/lib/tracker.sh"
  ln -sf "$DIR/bin/lib/tracker/github-issues.sh" "$h/bin/lib/tracker/github-issues.sh"
  for s in x y z w q-lint bar-lint switch-x foo-ratchet.bh-1-test nightly-strict-ratchets-test; do printf '#!/bin/bash\n' > "$h/tests/$s.sh"; done
  printf 'tests/switch-x.sh   fixture protected suite\n' > "$h/catalog/test-quarantine-protected.txt"
  printf 'GH_ADMIN_TOKEN=%s\n' "$TOKEN" > "$h/env/github-admin.env"
  printf '#!/bin/bash\necho "ALERT $*" >> %q\n' "$fx/calls" > "$h/bin/lane-alert.sh"; chmod +x "$h/bin/lane-alert.sh"
  : > "$fx/map"; echo '[]' > "$fx/issues.json"
  mkjc "$h" "$fx"
  # The impact stub: a changed tests/*.sh selects itself; a changed path selects
  # the suites the fixture map names for it. select.full = every suite.
  cat > "$h/bin/test-impact.sh" <<EOF
#!/bin/bash
echo "IMPACT \$*" >> "$fx/calls"
[ -f "$fx/select.fail" ] && exit 2
ch=""; while [ \$# -gt 0 ]; do [ "\$1" = --changed ] && ch="\$2"; shift; done
if [ -f "$fx/select.full" ]; then ls "$h/tests" | sed 's|^|tests/|'; exit 0; fi
while IFS= read -r p; do
  case "\$p" in tests/*.sh) echo "\$p" ;; esac
  awk -v p="\$p" '\$1 == p { print \$2 }' "$fx/map"
done < "\$ch" | { cat; echo tests/always-test.sh; } | sort -u
EOF
  chmod +x "$h/bin/test-impact.sh"
  cat > "$T/$c/stubbin/gh" <<EOF
#!/bin/bash
shift; M=GET; P=; I=0
while [ \$# -gt 0 ]; do case "\$1" in -i) I=1; shift ;; -X) M="\$2"; shift 2 ;; *) P="\$1"; shift; break ;; esac; done
echo "GH \$M \$P | \$*" >> "$fx/calls"
val=; body=; title=; pl=; nx=
for a in "\$@"; do [ "\$nx" = 1 ] && { pl="\$a"; nx=; continue; }; [ "\$a" = --input ] && { nx=1; continue; }; case "\$a" in value=*) val="\${a#value=}" ;; body=@*) body="\${a#body=@}" ;; title=*) title="\${a#title=}" ;; esac; done
reply() { if [ "\$I" = 1 ]; then printf 'HTTP/2 %s X\r\n\r\n%s\n' "\$1" "\${2:-}"; else case "\$1" in 2*) printf '%s\n' "\${2:-}" ;; *) exit 1 ;; esac; fi; }
case "\$M \$P" in
  "GET repos/$SLUG/actions/workflows/harness-nightly.yml/runs?"*)
    reply "\$(cat "$fx/runs.status" 2>/dev/null || echo 200)" "\$(cat "$fx/runs.json" 2>/dev/null || echo '{"workflow_runs":[]}')" ;;
  "GET repos/$SLUG/actions/runs/"*"/artifacts?"*)
    id=\${P#repos/$SLUG/actions/runs/}; id=\${id%%/*}
    if [ -f "$fx/zip/\$id.zip" ]; then reply 200 "{\"artifacts\":[{\"id\":\$id,\"name\":\"nightly-verdict-1\",\"expired\":false}]}"
    else reply 200 '{"artifacts":[]}'; fi ;;
  "GET repos/$SLUG/actions/artifacts/"*"/zip")
    id=\${P#repos/$SLUG/actions/artifacts/}; id=\${id%%/*}; cat "$fx/zip/\$id.zip" ;;
  "GET repos/$SLUG/issues") reply "\$(cat "$fx/issues.status" 2>/dev/null || echo 200)" "\$(cat "$fx/issues.json")" ;;
  "POST repos/$SLUG/issues")
    n=\$(( \$(cat "$fx/next" 2>/dev/null || echo 40) + 1 )); echo "\$n" > "$fx/next"
    reply 201 "{\"number\":\$n,\"labels\":[{\"name\":\"ai-build\"}]}" ;;
  "GET repos/$SLUG/actions/variables/CI_QUARANTINE")
    if [ -f "$fx/var" ]; then reply 200 "{\"name\":\"CI_QUARANTINE\",\"value\":\"\$(cat "$fx/var")\"}"; else reply 404 '{"message":"Not Found"}'; fi ;;
  "POST repos/$SLUG/actions/variables") printf '%s' "\$val" > "$fx/var"; reply 201 '{}' ;;
  "PATCH repos/$SLUG/actions/variables/CI_QUARANTINE") printf '%s' "\$val" > "$fx/var"; reply 204 '' ;;
  *) reply 500 '{}' ;;
esac
EOF
  chmod +x "$T/$c/stubbin/gh"
}

# repo <case> [changed path]… — the scratch repo: commit P (base), then commit
# N that edits the named paths (none = N is P). Sets PSHA and NSHA.
g() { git -C "$1" -c user.email=t@example.com -c user.name=t "${@:2}"; }
repo() {
  local c="$1" r="$T/$1/repos/cromford" p; shift
  mkdir -p "$r/tests" "$r/bin/lib" "$r/docs"
  for p in tests/x.sh tests/y.sh bin/lib/z.sh bin/other.sh docs/a.md; do echo base > "$r/$p"; done
  g "$r" init -q -b main; g "$r" add -A; g "$r" commit -qm base
  PSHA=$(g "$r" rev-parse HEAD)
  if [ $# -gt 0 ]; then
    for p in "$@"; do echo "night $c" >> "$r/$p"; done
    g "$r" add -A; g "$r" commit -qm night
  fi
  NSHA=$(g "$r" rev-parse HEAD)
}
# night <case> <id> <created_at> <sha> [suite rc]… — one cached nightly run.
night() {
  local d="$T/$1/h/state/flaky-tier/nightly"; mkdir -p "$d"
  { printf '# created_at=%s sha=%s\n' "$3" "$4"; shift 4; while [ $# -ge 2 ]; do printf '%s\t%s\n' "$1" "$2"; shift 2; done; } > "$d/$2.tsv"
}
# runs <case> <id:created_at:sha>… — the runs listing, newest first.
runs() {
  local c="$1" a; shift
  for a in "$@"; do printf '%s\n' "$a"; done | jq -Rcn '{workflow_runs: [inputs | split(":") | {id: (.[0] | tonumber), created_at: (.[1] + ":" + .[2] + ":" + .[3]), head_sha: .[4]}]}' > "$T/$c/st/runs.json"
}
# ticket <case> <number> <suite> [state] — an issue with the nightly marker.
ticket() {
  jq -c --argjson n "$2" --arg s "$3" --arg st "${4:-open}" '. + [{number: $n, state: $st, title: ("Nightly red: " + $s), body: ("<!-- harness-nightly-red:" + $s + " -->\nrange")}]' \
    "$T/$1/st/issues.json" > "$T/$1/st/i.tmp" && mv "$T/$1/st/i.tmp" "$T/$1/st/issues.json"
}
# std <case> [suite rc]… — two cached runs (P 901, N 902) on PSHA / NSHA, listed.
std() {
  local c="$1"; shift
  night "$c" 901 2026-11-12T03:00:00Z "$PSHA" tests/x.sh 1
  night "$c" 902 2026-11-13T03:00:00Z "$NSHA" "$@"
  runs "$c" "902:2026-11-13T03:00:00Z:$NSHA" "901:2026-11-12T03:00:00Z:$PSHA"
}
tick() {
  local c="$1"; shift
  mkdir -p "$T/$c/tmp"
  local -a ev=(); while [ $# -gt 0 ] && [ "$1" != -- ]; do ev+=("$1"); shift; done; [ "${1:-}" = -- ] && shift
  env -u FLAKY_TIER_ACT -u SUITE_QUARANTINE_ACT -u SUITE_QUARANTINE_MAX_NEW -u SUITE_QUARANTINE_NIGHTLY \
    HARNESS="$T/$c/h" PATH="$T/$c/stubbin:$PATH" REPOS_ROOT="$T/$c/repos" \
    TMPDIR="$T/$c/tmp" FLAKY_TIER_NOW="$FAKE_NOW" ${ev[@]+"${ev[@]}"} bash "$LANE" "$SLUG" "$@" > "$T/$c/out" 2>&1
  TRC=$?
}
hc() { [ -f "$T/$1/st/calls" ] || { echo 0; return; }; grep -c -- "$2" "$T/$1/st/calls"; }
rowv() { jq -r --arg s "$2" --arg k "$3" '[.[] | select(.suite == $s)] | last | .[$k] // "null"' "$T/$1/st/sq.json"; }
nrows() { jq -r '[.[] | select(.status == "active")] | length' "$T/$1/st/sq.json"; }
POSTI="^GH POST repos/$SLUG/issues |"

# ── N1: red, unchanged, ticket: one row, through the real fetch ──────────────
hub n1; repo n1 docs/a.md
# Three listed runs, none cached: the opener reads the first two only.
mkz() {   # <case> <id> <log text> — a nightly-verdict zip for run <id>
  local d="$T/$1/zsrc/$2"; mkdir -p "$d"; printf '%s\n' "$3" > "$d/shard-1.log"
  ( cd "$d" && python3 -m zipfile -c "$T/$1/st/zip/$2.zip" shard-1.log )
}
mkz n1 903 "$(printf -- '--- tests/x.sh rc=1\n--- tests/y.sh rc=0')"
mkz n1 902 "$(printf -- '--- tests/x.sh rc=1\n--- tests/y.sh rc=1')"
mkz n1 901 "$(printf -- '--- tests/x.sh rc=0')"
runs n1 "903:2026-11-13T03:00:00Z:$NSHA" "902:2026-11-12T03:00:00Z:$PSHA" "901:2026-11-11T03:00:00Z:$PSHA"
ticket n1 7 "$X"; ticket n1 6 "$Y"   # Y: red before, green tonight, an old ticket
tick n1
[ "$TRC" = 0 ] && [ "$(nrows n1)" = 1 ] && [ "$(rowv n1 "$X" repair_issue)" = 7 ] && [ "$(rowv n1 "$X" main_sha_red)" = "$NSHA" ] && ok \
  || bad "N1 one active row for $X, repair_issue 7, main_sha_red N (rc $TRC; $(cat "$T/n1/st/sq.json"); $(cat "$T/n1/out"))"
[ "$(hc n1 '/actions/runs/.*/artifacts?')" = 2 ] && [ "$(hc n1 '/actions/runs/901/artifacts')" = 0 ] && ok \
  || bad "N1 two artifact listings (903, 902), none for 901: $(grep artifacts "$T/n1/st/calls")"
[ "$(hc n1 "$POSTI")" = 0 ] && grep -q "suite-quarantine: nightly: quarantined $X (nightly run 903, ticket #7)" "$T/n1/out" && ok \
  || bad "N1 0 issue POSTs and the quarantined line: $(cat "$T/n1/out")"
grep -q "red in nightly run 903 on ${NSHA:0:12}; not changed in ${PSHA:0:12}..${NSHA:0:12}; nightly ticket #7" "$T/n1/st/sq.json" && ok \
  || bad "N1 the row's reason: $(cat "$T/n1/st/sq.json")"
[ "$(rowv n1 "$Y" suite)" = null ] && ok || bad "N1 $Y is green tonight (with a ticket) and got a row"
[ "$(cat "$T/n1/st/var" 2>/dev/null)" = "$X" ] && ok || bad "N1 CI_QUARANTINE='$(cat "$T/n1/st/var" 2>/dev/null)'"
grep -q "IMPACT select --root $T/n1/repos/cromford --changed .* --map-only" "$T/n1/st/calls" && ok || bad "N1 the select call: $(grep IMPACT "$T/n1/st/calls")"

# ── N2: the range changes the suite ──────────────────────────────────────────
hub n2; repo n2 "$X"; std n2 "$X" 1; ticket n2 7 "$X"
tick n2
[ "$(nrows n2)" = 0 ] && [ "$(hc n2 '^JOBS POST /api/suite-quarantine ')" = 0 ] && grep -q "nightly: $X is reached by the range" "$T/n2/out" && ok \
  || bad "N2 a changed suite: no row ($(cat "$T/n2/out"))"
# N2b: two red nights, unchanged: one row, one created put.
hub n2b; repo n2b docs/a.md; std n2b "$X" 1; ticket n2b 7 "$X"
tick n2b
r=$T/n2b/repos/cromford; echo more >> "$r/docs/a.md"; g "$r" commit -qam night2; N3SHA=$(g "$r" rev-parse HEAD)
night n2b 903 2026-11-15T03:00:00Z "$N3SHA" "$X" 1
runs n2b "903:2026-11-15T03:00:00Z:$N3SHA" "902:2026-11-13T03:00:00Z:$NSHA" "901:2026-11-12T03:00:00Z:$PSHA"
tick n2b
[ "$(jq '[.[] | select(.suite == "tests/x.sh")] | length' "$T/n2b/st/sq.json")" = 1 ] && [ "$(rowv n2b "$X" repair_issue)" = 7 ] \
  && grep -q "nightly: $X already active" "$T/n2b/out" && ok || bad "N2b two red nights, one row ($(cat "$T/n2b/st/sq.json"); $(cat "$T/n2b/out"))"

# ── N3: the range changes a file the map names for the suite ─────────────────
hub n3; repo n3 bin/lib/z.sh; std n3 "$X" 1; ticket n3 7 "$X"; printf 'bin/lib/z.sh\ttests/x.sh\n' > "$T/n3/st/map"
tick n3
[ "$(nrows n3)" = 0 ] && ok || bad "N3 a mapped file changed: no row ($(cat "$T/n3/out"))"

# ── N4: tick 1 opens, a newer green nightly releases ─────────────────────────
hub n4; repo n4 docs/a.md; std n4 "$X" 1; ticket n4 7 "$X"
tick n4
[ "$(rowv n4 "$X" status)" = active ] && [ "$(cat "$T/n4/st/var" 2>/dev/null)" = "$X" ] && ok || bad "N4 tick 1 opens ($(cat "$T/n4/out"))"
GSHA=$(printf 'c%.0s' {1..40})
night n4 903 2026-11-15T03:00:00Z "$GSHA" "$X" 0
runs n4 "903:2026-11-15T03:00:00Z:$GSHA" "902:2026-11-13T03:00:00Z:$NSHA"
tick n4
[ "$(rowv n4 "$X" status)" = released ] && [ "$(cat "$T/n4/st/var" 2>/dev/null)" = - ] && ok \
  || bad "N4 released, CI_QUARANTINE '-' ($(cat "$T/n4/st/sq.json"); var=$(cat "$T/n4/st/var" 2>/dev/null); $(cat "$T/n4/out"))"

# ── N5: ratchets and lints ───────────────────────────────────────────────────
hub n5; repo n5 docs/a.md
std n5 tests/foo-ratchet.bh-1-test.sh 1 tests/nightly-strict-ratchets-test.sh 1 tests/bar-lint.sh 1
ticket n5 7 tests/foo-ratchet.bh-1-test.sh; ticket n5 8 tests/nightly-strict-ratchets-test.sh; ticket n5 9 tests/bar-lint.sh
tick n5
[ "$(nrows n5)" = 0 ] && [ "$(grep -c 'nightly: .* is protected; no row' "$T/n5/out")" = 3 ] && ok || bad "N5 ratchet/lint: no row ($(cat "$T/n5/out"))"

# ── N6: a named-protected suite ──────────────────────────────────────────────
hub n6; repo n6 docs/a.md; std n6 tests/switch-x.sh 1; ticket n6 7 tests/switch-x.sh
tick n6
[ "$(nrows n6)" = 0 ] && grep -q 'nightly: tests/switch-x.sh is protected; no row' "$T/n6/out" && ok || bad "N6 protected: no row ($(cat "$T/n6/out"))"

# ── N7: no ticket, a closed ticket, a longer suite's marker ──────────────────
hub n7; repo n7 docs/a.md; std n7 "$X" 1 "$Y" 1 tests/z.sh 1
ticket n7 8 "$Y" closed; ticket n7 9 tests/z.sh.bak
tick n7
[ "$(nrows n7)" = 0 ] && [ "$(grep -c 'nightly: .* has no open nightly ticket; no row' "$T/n7/out")" = 3 ] && ok || bad "N7 no ticket: no row ($(cat "$T/n7/out"))"

# ── N8: the kill switch ──────────────────────────────────────────────────────
hub n8; repo n8 docs/a.md; std n8 "$X" 1; ticket n8 7 "$X"
tick n8 SUITE_QUARANTINE_NIGHTLY=0
[ "$(nrows n8)" = 0 ] && [ "$(hc n8 'harness-nightly.yml/runs')" = 0 ] && [ "$(hc n8 "^GH GET repos/$SLUG/issues ")" = 0 ] && [ "$(hc n8 IMPACT)" = 0 ] && ok \
  || bad "N8 knob 0: no read, no row ($(cat "$T/n8/st/calls"))"

# ── N9: the link fails; sqh_file links it by the nightly marker ──────────────
hub n9; repo n9 docs/a.md; std n9 "$X" 1; ticket n9 7 "$X"; touch "$T/n9/st/issue.fail"
tick n9
[ "$(nrows n9)" = 1 ] && [ "$(rowv n9 "$X" repair_issue)" = null ] && [ "$(hc n9 "$POSTI")" = 0 ] && grep -q "nightly: link of $X to #7 failed" "$T/n9/out" && ok \
  || bad "N9 tick 1: row NULL, 0 POSTs ($(cat "$T/n9/out"))"
rm -f "$T/n9/st/issue.fail"; : > "$T/n9/st/calls"
tick n9 SUITE_QUARANTINE_NIGHTLY=0
[ "$(rowv n9 "$X" repair_issue)" = 7 ] && [ "$(hc n9 "$POSTI")" = 0 ] && grep -q "suite-quarantine: $X reuses open nightly ticket #7" "$T/n9/out" && ok \
  || bad "N9 tick 2: sqh_file links #7, 0 POSTs ($(cat "$T/n9/out"))"
# N9b: the put fails: no link call.
hub n9b; repo n9b docs/a.md; std n9b "$X" 1; ticket n9b 7 "$X"; touch "$T/n9b/st/put.fail"
tick n9b
[ "$(nrows n9b)" = 0 ] && [ "$(hc n9b '/api/suite-quarantine/issue')" = 0 ] && grep -q "nightly: row write for $X failed" "$T/n9b/out" && ok \
  || bad "N9b put fails: no link ($(cat "$T/n9b/out"))"

# ── N10: the runs listing fails / the N sha is not in the repo ───────────────
hub n10; repo n10 docs/a.md; std n10 "$X" 1; ticket n10 7 "$X"; echo 502 > "$T/n10/st/runs.status"
tick n10
[ "$(nrows n10)" = 0 ] && [ "$(grep -c 'suite-quarantine: nightly: run listing unknown' "$T/n10/out")" = 1 ] && ok || bad "N10 listing 502: no row ($(cat "$T/n10/out"))"
hub n10b; repo n10b docs/a.md; NSHA=$(printf 'd%.0s' {1..40}); std n10b "$X" 1; ticket n10b 7 "$X"
tick n10b
[ "$(nrows n10b)" = 0 ] && [ "$(grep -c "suite-quarantine: nightly: range ${PSHA:0:12}..${NSHA:0:12} unreadable" "$T/n10b/out")" = 1 ] && ok \
  || bad "N10b unknown sha: no row ($(cat "$T/n10b/out"))"

# ── N11: a lint row is not projected; N11b the cap ───────────────────────────
hub n11; repo n11 docs/a.md
jq -c --arg r "$SLUG" '. + [{id: 1, repo: $r, suite: "tests/q-lint.sh", reason: "gate", main_sha_red: "aaaa", repair_issue: 5, status: "active", created_at: "2026-11-10T00:00:00Z"}]' \
  "$T/n11/st/sq.json" > "$T/n11/st/s" && mv "$T/n11/st/s" "$T/n11/st/sq.json"
tick n11 SUITE_QUARANTINE_NIGHTLY=0
[ "$(cat "$T/n11/st/var" 2>/dev/null)" = - ] && grep -q 'suite-quarantine: protected tests/q-lint.sh is not projected' "$T/n11/out" && ok \
  || bad "N11 a lint row is not projected: var='$(cat "$T/n11/st/var" 2>/dev/null)' ($(cat "$T/n11/out"))"
hub n11b; repo n11b docs/a.md; std n11b "$X" 1 "$Y" 1 tests/z.sh 1 tests/w.sh 1
ticket n11b 7 "$X"; ticket n11b 8 "$Y"; ticket n11b 9 tests/z.sh; ticket n11b 10 tests/w.sh
tick n11b
[ "$(nrows n11b)" = 0 ] && grep -q 'suite-quarantine: nightly: 4 candidates > SUITE_QUARANTINE_MAX_NEW=3; none quarantined' "$T/n11b/out" && ok \
  || bad "N11b cap: none written ($(cat "$T/n11b/out"))"

# ── N12: empty range; N13: a change that reaches only another suite ──────────
hub n12; repo n12; std n12 "$X" 1; ticket n12 7 "$X"
tick n12
[ "$(nrows n12)" = 1 ] && [ "$(rowv n12 "$X" repair_issue)" = 7 ] && [ "$(hc n12 IMPACT)" = 0 ] && ok || bad "N12 empty range: 1 row, no select ($(cat "$T/n12/out"))"
hub n13; repo n13 bin/other.sh; std n13 "$X" 1; ticket n13 7 "$X"; printf 'bin/other.sh\ttests/y.sh\n' > "$T/n13/st/map"
tick n13
[ "$(nrows n13)" = 1 ] && [ "$(rowv n13 "$X" status)" = active ] && ok || bad "N13 near miss: 1 row ($(cat "$T/n13/out"))"

# ── N14: the select is the full corpus / fails ───────────────────────────────
hub n14; repo n14 docs/a.md; std n14 "$X" 1; ticket n14 7 "$X"; touch "$T/n14/st/select.full"
tick n14
[ "$(nrows n14)" = 0 ] && ok || bad "N14 full select: no row ($(cat "$T/n14/out"))"
hub n14b; repo n14b docs/a.md; std n14b "$X" 1; ticket n14b 7 "$X"; touch "$T/n14b/st/select.fail"
tick n14b
[ "$(nrows n14b)" = 0 ] && grep -q 'suite-quarantine: nightly: impact select failed' "$T/n14b/out" && ok || bad "N14b select fails: no row ($(cat "$T/n14b/out"))"

# ── N15: --dry-run ───────────────────────────────────────────────────────────
hub n15; repo n15 docs/a.md; std n15 "$X" 1; ticket n15 7 "$X"
tick n15 -- --dry-run
[ "$(nrows n15)" = 0 ] && [ "$(hc n15 '^JOBS POST /api/suite-quarantine')" = 0 ] && [ "$(hc n15 'harness-nightly.yml/runs')" = 0 ] \
  && grep -q "would: put suite-quarantine $X" "$T/n15/out" && ok || bad "N15 --dry-run wrote or fetched ($(cat "$T/n15/st/calls"); $(cat "$T/n15/out"))"

echo "suite-quarantine-nightly.bh-10649: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] && echo PASS
[ "$FAIL" = 0 ]
