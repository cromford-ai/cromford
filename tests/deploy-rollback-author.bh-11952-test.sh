#!/bin/bash
# tests/deploy-rollback-author.bh-11952-test.sh — BH-11952 (F522): only a
# rollback PR that the harness opened, from a branch of the base repository,
# can stop or be swept by the deploy train's automatic rollback.
#
# The body marker and the `rollback/` branch name are public text. Before this
# fix, an open PR of any person with both was a `dup` or filled the cap, and
# production stayed on the bad deploy.
#
# The real bin/lib/deploy-rollback-guard.sh runs from a scratch tree through its
# entry point drg_gate. The fake gh answers the REST reads (the seam is
# bin/lib/gh-rest.sh). No call leaves the box.
#
#   T1-T5  each row of the plan's decision table for the rollback PR filter
#   F522   an outside PR is no dup (target line, legacy body, same shas) and
#          does not fill the cap; one log line names each ignored PR
#   SIB    the sweep does not comment on or close an outside PR
#   N1-N4  near misses: letter case, a person named like the App, a deleted
#          fork, a renamed repository
#   L1-L4  no author list: the ledger rows alone decide
# hub-load: writes a fake bin/beat.sh into the scratch tree; no hub script runs
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
export HARNESS="$T" HARNESS_OPERATOR_LOGIN=op-login
unset HARNESS_PR_AUTHORS HARNESS_SELF_APPS HARNESS_DEPLOYMENT_FILE GH_TOKEN
unset DEPLOY_ROLLBACK_MAX_OPEN DEPLOY_ROLLBACK_MAX_AGE_MIN
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
export GIT_AUTHOR_DATE=2026-10-13T14:00:00Z GIT_COMMITTER_DATE=2026-10-13T14:00:00Z
PASS=0; FAIL=0
eq() { # eq <name> <want> <got>
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1: want [$2] got [$3]"; fi
}

mkdir -p "$T/bin" "$T/calls" "$T/logs" "$T/env"
scratch_install_closure bin/lib/deploy-rollback-guard.sh "$T" >/dev/null || exit 1
cat > "$T/bin/gh" <<'SH'
#!/bin/bash
[ "${1:-} ${2:-}" = "api -i" ] || exit 1
case "$4 $5" in
  "GET repos/Org/repo/pulls") printf 'HTTP/2 200\r\n\r\n'; jq -sc . "$HARNESS/open-prs.jsonl" ;;
  "POST repos/Org/repo/issues/"*/comments) echo "comment $5" >> "$HARNESS/calls/rest"; printf 'HTTP/2 201\r\n\r\n{"id":1}\n' ;;
  "PATCH repos/Org/repo/pulls/"*) echo "close ${5##*/}" >> "$HARNESS/calls/rest"; printf 'HTTP/2 200\r\n\r\n{"state":"closed"}\n' ;;
  "GET repos/Org/repo/pulls/"*) printf 'HTTP/2 200\r\n\r\n{"state":"closed","merged_at":null}\n' ;;
  *) printf 'HTTP/2 404\r\n\r\n{}\n'; exit 1 ;;
esac
SH
printf '#!/bin/bash\necho "$1" >> "$HARNESS/calls/beat"\n' > "$T/bin/beat.sh"
chmod +x "$T/bin/gh" "$T/bin/beat.sh"; export PATH="$T/bin:$PATH"

git init -q "$T/repo" && git -C "$T/repo" commit -q --allow-empty -m one || exit 1
TARGET=$(git -C "$T/repo" rev-parse HEAD)
CT=$(git -C "$T/repo" show -s --format=%ct HEAD)
OTHER=$(printf 'a%.0s' {1..40})
NOW=$(( CT + 1800 ))

reset() { rm -rf "$T/calls" "$T/logs"; mkdir -p "$T/calls" "$T/logs"; : > "$T/open-prs.jsonl"; }
body() { # body <target line or -> <failed sha> <reverted shas>
  printf 'Automatic rollback (deploy train, per the operator 2026-07-28): production failed to serve %s after the batch below merged.\n\nReverted: %s \n' "${2:0:8}" "$3"
  [ "$1" = - ] || printf 'Rollback-Target: %s\n' "$1"
}
# addpr <n> <login or -> <head repo or -> [body] [age s] [base repo]
addpr() {
  jq -nc --argjson n "$1" --arg u "$2" --arg r "$3" --arg b "${4:-$(body "$TARGET" "$TARGET" "$TARGET")}" \
    --arg c "$(date -u -d "@$(( NOW - ${5:-60} ))" '+%Y-%m-%dT%H:%M:%SZ')" --arg base "${6:-Org/repo}" \
    '{number:$n, html_url:"https://github.com/Org/repo/pull/\($n)", body:$b, created_at:$c, base:{repo:{full_name:$base}},
      user:(if $u == "-" then null else {login:$u} end),
      head:{ref:"rollback/202610131403", repo:(if $r == "-" then null else {full_name:$r} end)}}' >> "$T/open-prs.jsonl"
}
# gate — one drg_gate call in a clean shell, as the train makes it. Prints
# "<verdict>/<rc>". LEDGER: none (no row), down, or a status.
gate() {
  LEDGER="${LEDGER:-none}" NO_LIB="${NO_LIB:-}" TARGET="$TARGET" T="$T" DEPLOY_ROLLBACK_NOW="$NOW" bash -c '
    set -uo pipefail
    PROJECT=p SLUG=Org/repo SHAS=$TARGET REPO_DIR=$T/repo LOG=$T/logs/train.log
    job_ledger_row() { case "$LEDGER" in none) return 2 ;; down) return 1 ;; *) printf "{\"status\":\"%s\",\"detail\":\"{}\"}" "$LEDGER" ;; esac; }
    job_ledger_put() { printf "%s %s\n" "$2" "$3" >> "$T/calls/ledger"; }
    . "$T/bin/lib/deploy-rollback-guard.sh" || exit 9
    [ -z "$NO_LIB" ] || unset -f harness_pr_authors
    rc=0; drg_gate || rc=$?
    printf "%s/%s" "$DRG_VERDICT" "$rc"' 2>"$T/calls/stderr"
}
ignored() { local n; n=$(grep -c "rollback guard: ignored PR #$1 " "$T/logs/train.log" 2>/dev/null); echo "${n:-0}"; }
rest() { paste -sd, "$T/calls/rest" 2>/dev/null; }

# ── the decision table ───────────────────────────────────────────────────────
reset; addpr 700 'cromford[bot]' Org/repo
eq "T1 a harness App PR from the base repository counts" dup/1 "$(gate)"
eq "T1 it is not logged as ignored" 0 "$(ignored 700)"
reset; addpr 700 'cromford-builders[bot]' Org/repo
eq "T1 the second harness App counts" dup/1 "$(gate)"
reset; addpr 700 op-login Org/repo
eq "T2 the operator login counts (PAT fallback)" dup/1 "$(gate)"
reset; addpr 700 mallory mallory/repo
eq "T3 F522 an outside PR with the marker does not stop the rollback" open/0 "$(gate)"
eq "T3 one log line names the ignored PR" 1 "$(ignored 700)"
reset; addpr 700 mallory Org/repo
eq "T3 an outside author with a branch in the base repository" open/0 "$(gate)"
reset; addpr 700 'cromford[bot]' mallory/repo
eq "T4 a harness login from a fork does not count" open/0 "$(gate)"
eq "T4 one log line names it" 1 "$(ignored 700)"
reset; addpr 700 - Org/repo
eq "T5 a PR with no author does not count" open/0 "$(gate)"
eq "T5 one log line names it" 1 "$(ignored 700)"

# ── F522, the other ways a PR stops the rollback ─────────────────────────────
reset; addpr 700 mallory mallory/repo "$(body - "$TARGET" "$OTHER")"
eq "F522 the legacy body of an outside PR is no dup" open/0 "$(gate)"
reset; addpr 700 mallory mallory/repo "$(body "$OTHER" "$OTHER" "$TARGET")"
eq "F522 the same reverted shas in an outside PR are no dup" open/0 "$(gate)"
reset; addpr 700 mallory mallory/repo "$(body "$OTHER" "$OTHER" "$OTHER")"
eq "F522 an outside PR for another target does not fill the cap" open/0 "$(gate)"
reset; addpr 700 'cromford[bot]' Org/repo "$(body "$OTHER" "$OTHER" "$OTHER")"
eq "OK a harness PR for another target still fills the cap" cap/1 "$(gate)"
reset; addpr 700 mallory mallory/repo; addpr 701 eve eve/repo; addpr 702 'cromford[bot]' Org/repo
eq "F522 the harness PR counts beside two outside PRs" dup/1 "$(gate)"
eq "F522 the known PR of the dup is the harness PR" 1 "$(grep -c 'rollback skipped (dup): open PR #702 ' "$T/logs/train.log")"
eq "F522 one log line for each ignored PR" "1 1 0" "$(ignored 700) $(ignored 701) $(ignored 702)"
reset; addpr 700 mallory mallory/repo "a revert by hand"; gate >/dev/null
eq "OK a rollback/ branch with no marker is not logged" 0 "$(ignored 700)"

# ── SIB: the sweep ───────────────────────────────────────────────────────────
OLD=$(( 121*60 ))
reset; addpr 700 mallory mallory/repo "$(body "$OTHER" "$OTHER" "$OTHER")" "$OLD"
eq "SIB an old outside PR: the train opens its rollback" open/0 "$(gate)"
eq "SIB the sweep does not comment on or close an outside PR" "" "$(rest)"
eq "SIB no ledger row is written for its target" "" "$(cat "$T/calls/ledger" 2>/dev/null)"
reset; addpr 700 - Org/repo "$(body "$OTHER" "$OTHER" "$OTHER")" "$OLD"
addpr 701 'cromford[bot]' - "$(body "$OTHER" "$OTHER" "$OTHER")" "$OLD"; gate >/dev/null
eq "SIB no author or no head repository: not closed" "" "$(rest)"
reset; addpr 700 'cromford[bot]' Org/repo "$(body "$OTHER" "$OTHER" "$OTHER")" "$OLD"
eq "OK an old harness PR is swept and frees the cap" open/0 "$(gate)"
eq "OK the sweep closed it" "comment repos/Org/repo/issues/700/comments,close 700" "$(rest)"

# ── near misses ──────────────────────────────────────────────────────────────
reset; addpr 700 'Cromford[bot]' oRG/Repo
eq "N1 login and repository compare without case" dup/1 "$(gate)"
reset; addpr 700 cromford Org/repo
eq "N2 a person named like the App is not the App" open/0 "$(gate)"
reset; addpr 700 'cromford[bot]' -
eq "N3 a PR with a deleted head repository does not count" open/0 "$(gate)"
reset; addpr 700 'cromford[bot]' Org/renamed "" 60 Org/renamed
eq "N4 a renamed base repository: its own branch still counts" dup/1 "$(gate)"
reset; addpr 700 'cromford[bot]' Org/repo "" 60 Org/renamed
eq "N4 the head must equal the base of the same PR" open/0 "$(gate)"

# ── no author list ───────────────────────────────────────────────────────────
reset; addpr 700 'cromford[bot]' Org/repo "$(body "$TARGET" "$TARGET" "$TARGET")" "$OLD"
eq "L1 no author list and no ledger row: open" open/0 "$(NO_LIB=1 gate)"
eq "L1 nothing is swept" "" "$(rest)"
eq "L1 the ignored PR is logged" 1 "$(ignored 700)"
eq "L1 one line says why" 1 "$(grep -c 'rollback guard: no harness author list' "$T/logs/train.log")"
reset
eq "L2 no author list, a ledger row: dup" dup/1 "$(NO_LIB=1 LEDGER=opened gate)"
reset
eq "L3 no author list and the ledger does not answer: unknown, never open" unknown/1 "$(NO_LIB=1 LEDGER=down gate)"
reset; addpr 700 'cromford[bot]' Org/repo
eq "L4 the ledger does not answer, the author list does: the PR is the dup" dup/1 "$(LEDGER=down gate)"

echo "deploy-rollback-author.bh-11952: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
