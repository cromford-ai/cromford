#!/bin/bash
# hub-load: runs the real bin/flaky-quarantine.sh end to end (its --owner gate and the per-test put are top-level script code, not a bin/lib function) with stub fleet-conf.sh and jobs-client.sh beside it
# tests/flaky-quarantine.bh-11760-test.sh — bin/flaky-quarantine.sh --owner (BH-11760 T6).
#
# --apply now needs --owner <login>. The owner is checked BEFORE any GitHub
# call, and after the PR opens the script writes one quarantine row per new
# test through metric_flake_quarantine_put with the login as the actor and as
# the owner (6th argument; the worker refuses an active=1 row with no owner).
# It says "written" only for rows whose put returned rc 0.
#
# gh and the jobs client are fakes: 0 network calls. Each case runs in its own
# scratch tree under $T with its own ledger.
#   O1 --apply with no --owner      -> exit 2, 0 gh calls
#   O2 --apply --owner 'a b'        -> exit 2, 0 gh calls
#   O3 --apply --owner operator         -> PR, one put per new test, "N of N written"
#   O4 a put fails                  -> exit 1, "not written"
#   O5 dry run with no owner        -> exit 0, 0 puts
#   O6 no metric_flake_quarantine_put -> exit 1, "not written (no jobs client)"
#   O7 gh returns no PR url         -> exit 1, 0 puts
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
# TEST-CHANGE BH-6052: the ledger rows carry today's date and the code reads it again; never straddle 00:00Z.
. "$(dirname "$0")/lib/day-boundary.sh" || exit 1
clear_boundary 86400 30 || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
D=$(date -u +%Y-%m-%d)

# setup <case> [nojobs] — a fresh fake harness for one case.
setup() {
  C="$T/$1"; mkdir -p "$C/h/bin/lib" "$C/h/logs" "$C/fakebin"
  cp "$DIR/bin/flaky-quarantine.sh" "$C/h/bin/"
  scratch_install_closure bin/flaky-quarantine.sh "$C/h" >/dev/null || { bad "closure install failed"; return 1; }
  cat > "$C/h/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$1 $2" in "demo repo") echo "example-org/demo-os" ;; esac
SH
  chmod +x "$C/h/bin/fleet-conf.sh"
  if [ "${2:-}" = nojobs ]; then
    printf '%s\n' 'metric_flakes_list() { cat "${FLAKE_LEDGER:-/dev/null}" 2>/dev/null; }' > "$C/h/bin/jobs-client.sh"
  else
    cat > "$C/h/bin/jobs-client.sh" <<'SH'
metric_flakes_list() { cat "${FLAKE_LEDGER:-/dev/null}" 2>/dev/null; }
metric_flake_quarantine_put() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "${6:-}" >> "$PUT_SINK"
  case "$2" in "${PUT_FAIL_ON:-<none>}") return 1 ;; esac
  return 0
}
SH
  fi
  cat > "$C/fakebin/gh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_SINK"
case "$*" in
  *"pr create"*) printf '%s\n' "$*" >> "$GH_WRITES"; echo "${PR_ANSWER-https://github.com/example-org/demo-os/pull/99}"; exit 0 ;;
  *"-X POST"*|*"-X PUT"*|*"-X PATCH"*) printf '%s\n' "$*" >> "$GH_WRITES"; exit 0 ;;
  *"contents/ci/flaky.txt"*) exit 1 ;;
  *"repos/example-org/demo-os -q .default_branch"*) echo main ;;
  *"git/ref/heads/main"*) echo "basesha1234" ;;
  *) echo "" ;;
esac
SH
  chmod +x "$C/fakebin/gh"
  : > "$C/ledger.tsv"; : > "$C/gh.txt"; : > "$C/writes.txt"; : > "$C/puts.tsv"
  local t h
  for t in "queue > drains" "auth > expires"; do
    for h in h1 h2 h3; do
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$D" example-org/demo-os .github/workflows/ci.yml "$t" "$h" flake >> "$C/ledger.tsv"
    done
  done
}
run() {
  ( export PATH="$C/fakebin:$PATH" HARNESS="$C/h" GH_SINK="$C/gh.txt" GH_WRITES="$C/writes.txt" \
           PUT_SINK="$C/puts.tsv" FLAKE_LEDGER="$C/ledger.tsv" HARNESS_SECRET=x
    bash "$C/h/bin/flaky-quarantine.sh" "$@" ) > "$C/out.txt" 2> "$C/err.txt"
  RC=$?
}
nlines() { grep -c . "$1" 2>/dev/null || true; }

# ── O1 --apply with no --owner: usage, exit 2, before any GitHub call ───────
setup o1; run demo --apply
[ "$RC" = 2 ] && ok || bad "O1 --apply without --owner must exit 2, got $RC: $(cat "$C/out.txt" "$C/err.txt")"
[ -s "$C/gh.txt" ] && bad "O1 no gh call may run before the owner check: $(cat "$C/gh.txt")" || ok
grep -q -- '--owner' "$C/err.txt" && ok || bad "O1 the usage line must name --owner: $(cat "$C/err.txt")"
[ -s "$C/puts.tsv" ] && bad "O1 no row may be written" || ok

# ── O2 a bad owner is refused the same way ───────────────────────────────────
setup o2; run demo --apply --owner 'a b'
[ "$RC" = 2 ] && ok || bad "O2 --owner 'a b' must exit 2, got $RC"
[ -s "$C/gh.txt" ] && bad "O2 no gh call may run on a bad owner" || ok
setup o2b; run demo --apply --owner
[ "$RC" = 2 ] && ok || bad "O2 --owner with no value must exit 2, got $RC"
[ -s "$C/gh.txt" ] && bad "O2 no gh call may run on an empty owner" || ok

# ── O3 the happy path: PR, then one row per new test, the login as owner ───
setup o3; run demo --apply --owner operator
[ "$RC" = 0 ] && ok || bad "O3 must exit 0, got $RC: $(cat "$C/out.txt" "$C/err.txt")"
grep -q 'pr create' "$C/writes.txt" && ok || bad "O3 the PR must still open"
[ "$(nlines "$C/puts.tsv")" = 2 ] && ok || bad "O3 one put per new test (2): $(cat "$C/puts.tsv")"
grep -qxF "$(printf 'example-org/demo-os\tqueue > drains\t1\tproposed in https://github.com/example-org/demo-os/pull/99\toperator\toperator')" "$C/puts.tsv" \
  && ok || bad "O3 put args (repo, test, active 1, reason, actor, owner): $(cat "$C/puts.tsv")"
awk -F'\t' '$2 == "auth > expires" && $3 == "1" && $5 == "operator" && $6 == "operator" { f = 1 } END { exit !f }' "$C/puts.tsv" \
  && ok || bad "O3 the second test must be put too, with its owner"
grep -q 'quarantine rows: 2 of 2 written (owner operator)' "$C/out.txt" \
  && ok || bad "O3 must print 'quarantine rows: 2 of 2 written (owner operator)': $(cat "$C/out.txt")"
grep -q 'quarantine rows: 2 of 2 written (owner operator)' "$C/h/logs/flaky-detect.log" \
  && ok || bad "O3 the rows line must be logged"

# ── O4 one put fails: exit 1, the line says not written ──────────────────────
setup o4; PUT_FAIL_ON="auth > expires"; export PUT_FAIL_ON
run demo --apply --owner operator; unset PUT_FAIL_ON
[ "$RC" = 1 ] && ok || bad "O4 a failed put must exit 1, got $RC"
grep -q 'quarantine rows: 1 of 2 written (owner operator)' "$C/out.txt" \
  && ok || bad "O4 must count only the rows written: $(cat "$C/out.txt")"
grep -q 'not written' "$C/out.txt" && ok || bad "O4 must name the row not written: $(cat "$C/out.txt")"
grep -q 'pull/99' "$C/out.txt" && ok || bad "O4 the PR url is still printed"

# ── O5 dry run with no owner: unchanged, 0 puts, 0 writes ───────────────────
setup o5; run demo
[ "$RC" = 0 ] && ok || bad "O5 a dry run needs no owner, got $RC"
grep -q 'dry run' "$C/out.txt" && ok || bad "O5 a dry run must say so"
[ -s "$C/puts.tsv" ] && bad "O5 a dry run must write no row" || ok
[ -s "$C/writes.txt" ] && bad "O5 a dry run must use no write verb" || ok

# ── O6 no jobs client put function: exit 1, not written ─────────────────────
setup o6 nojobs; run demo --apply --owner operator
[ "$RC" = 1 ] && ok || bad "O6 no put function must exit 1, got $RC"
grep -q 'not written (no jobs client)' "$C/out.txt" && ok || bad "O6 must say no jobs client: $(cat "$C/out.txt")"

# ── O7 the PR did not open: no row is written ───────────────────────────────
setup o7; PR_ANSWER="could not create pull request"; export PR_ANSWER
run demo --apply --owner operator; unset PR_ANSWER
[ "$RC" = 1 ] && ok || bad "O7 no PR url must exit 1, got $RC"
[ -s "$C/puts.tsv" ] && bad "O7 no row may be written without a PR: $(cat "$C/puts.tsv")" || ok

echo "flaky-quarantine.bh-11760-test: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
