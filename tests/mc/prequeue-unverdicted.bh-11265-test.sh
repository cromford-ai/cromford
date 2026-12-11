#!/bin/bash
# tests/mc/prequeue-unverdicted.bh-11265-test.sh — BH-11265: a head that carries
# `merge-queue` and has no `prequeue-verdict` status loses the label once per
# (PR, head), with ONE comment that names the missing step
# (bin/merge-conductor.d/bh-11265-prequeue-unverdicted.sh, pq_unverdicted).
#
# UNIT (U1-U22): the fragment is sourced with its collaborators stubbed into
# sink files: mc_vs_state_on, prr_write (the label DELETE, reached through an
# mc_label_remove stub that passes the arguments the real one in
# bin/lib/mc/classify.sh passes), mc_use_token, mc_issue_comment,
# mc_attempt_has/put, mc_log, lane_knob. The conf is a copy of the committed
# config/mergify/repos/cromford.conf (the real input).
#   U1  labelled, status absent, merges on: 1 DELETE, 1 comment, PQ_UNVERDICTED
#   U2  merge-queue,hotfix (a priority label, not a route): acts
#   U4  queued   U5 checking   U6 fix-main-red   U7 queue-solo
#   U8  queue-flake-fix: no read, no DELETE, no comment
#   U9  prequeue-verdict success (the Mac verdict): no DELETE; pqunvok mark,
#       the next call reads nothing
#   U10 failure   U11 pending: no DELETE
#   U12 the status read answers rc 2: nothing written, read again next call
#   U13 a conf without the key / another repo's conf: no read
#   U14 merge-queue-paused only (near miss): nothing
#   U15 knob 0: nothing
#   U16 a second call on the same head after it acted: no DELETE, no comment
#   U17 merges off: one WOULD line, and no second one on the next call
#   U18 DELETE 500, then 200: no mark and no comment first, then 1 and 1
#   U18b DELETE 404 (label already gone): rc 1, no comment, no mark; the next
#        call, with the label gone from the list, does nothing
#   U19 an nhvunqueue mark on the head: no DELETE, no comment
#   U21 a failed comment: comment=failed, rc 0, never retried
#   U22 ACTIONS off: nothing
# CONDUCTOR (E1-E3): the real bin/merge-conductor.sh, one tick, over a fake gh
# (tests/lib/nhv-conductor-fixture.sh), with the lib in the scratch tree's
# bin/merge-conductor.d/ and mc-prequeue.sh an empty stub, so fragment 1700's
# call line is what runs.
#   E1  a person's label on a READY head with no status: 1 DELETE, 1 comment
#       that names the step, the label is off; the next tick does nothing
#   E2  the same head with prequeue-verdict success: 0 DELETEs, 0 comments
#   E3  the repo's conf has no default_status_check line: 0 DELETEs
# 0 network calls: the unit half stubs gh and curl to fail and record.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mc/prequeue-unverdicted.bh-11265-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/../lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/../.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }

LIB="$DIR/bin/merge-conductor.d/bh-11265-prequeue-unverdicted.sh"
[ -r "$LIB" ] || { echo "FAIL: $LIB is missing"; echo "prequeue-unverdicted.bh-11265-test: 0 passed, 1 failed"; exit 1; }

# ── the unit half ───────────────────────────────────────────────────────────
U="$T/u"
mkdir -p "$U/h/config/mergify/repos" "$U/fakebin"
cp "$DIR/config/mergify/repos/cromford.conf" "$U/h/config/mergify/repos/"
cp "$DIR/config/mergify/repos/project-3.conf" "$U/h/config/mergify/repos/"
for s in gh curl; do
  printf '#!/bin/bash\nprintf "%%s %%s\\n" "%s" "$*" >> "%s/net.txt"\nexit 1\n' "$s" "$U" > "$U/fakebin/$s"; chmod +x "$U/fakebin/$s"
done
: > "$U/net.txt"

SLUG=example-org/cromford
KEY="$SLUG#41"
URL="https://github.com/$SLUG/pull/41"
HD=aaaaaaaaaaaa0000000000000000000000000041
H2=bbbbbbbbbbbb0000000000000000000000000041

# The stubs. Each writes one line per call to its sink.
mc_vs_state_on() {
  printf '%s %s %s\n' "$1" "$2" "${3:-}" >> "$U/reads.txt"
  local s; s=$(cat "$U/st")
  [ "$s" = rc2 ] && return 2
  printf '%s' "$s"
}
prr_write() {
  printf '%s\n' "$*" >> "$U/dels.txt"
  [ -e "$U/del500" ] && { echo "gh: Internal Server Error (HTTP 500)" >&2; return 1; }
  [ -e "$U/del404" ] && { echo "gh: Label does not exist (HTTP 404)" >&2; return 1; }
  return 0
}
# mc_label_remove: the same prr_write call the real function in
# bin/lib/mc/classify.sh makes, so the DELETE lands in dels.txt.
mc_label_remove() {
  local url="${1:-}" label="${2:-}" rest slug num
  [ -n "$url" ] && [ -n "$label" ] || return 2
  rest=${url#https://github.com/}; slug=${rest%/pull/*}; num=${rest##*/pull/}
  prr_write "$slug" "$num" labels - gh api -X DELETE "repos/$slug/issues/$num/labels/$label" >/dev/null 2>&1
}
mc_use_token() { :; }
mc_issue_comment() {
  printf '%s %s %s\n' "$1" "$2" "$3" >> "$U/comments.txt"
  [ -e "$U/cfail" ] && return 75
  return 0
}
mc_attempt_has() { grep -qxF "$1" "$U/attempts.txt" 2>/dev/null; }
mc_attempt_put() { printf '%s\n' "$1" >> "$U/attempts.txt"; }
mc_log() { printf '%s\n' "$*" >> "$U/log.txt"; }
lane_knob() { cat "$U/knob" 2>/dev/null; }
# shellcheck source=bin/merge-conductor.d/bh-11265-prequeue-unverdicted.sh
. "$LIB" || { echo "FAIL: source $LIB"; exit 1; }

ureset() {
  : > "$U/reads.txt"; : > "$U/dels.txt"; : > "$U/comments.txt"; : > "$U/attempts.txt"; : > "$U/log.txt"
  rm -f "$U/del500" "$U/del404" "$U/cfail" "$U/knob"
  echo absent > "$U/st"
  cp "$DIR/config/mergify/repos/cromford.conf" "$U/h/config/mergify/repos/"
}
# hook <labels> [merges] [head] [slug] -> sets RC
hook() {
  RC=0
  ( export PATH="$U/fakebin:$PATH" HARNESS="$U/h" ACTIONS="${UACTIONS:-1}"
    pq_unverdicted "${4:-$SLUG}" "${4:-$SLUG}#41" "$URL" 41 "${3:-$HD}" "$1" "${2:-1}" ) || RC=$?
}
n() { local c; c=$(grep -c -- "${2:-.}" "$U/$1" 2>/dev/null); echo "${c:-0}"; }
untouched() { # untouched <case> [reads-allowed]
  [ "$RC" = 1 ] && ok || bad "$1: rc 1 (got $RC)"
  [ "$(n dels.txt)" = 0 ] && ok || bad "$1: no DELETE ($(cat "$U/dels.txt"))"
  [ "$(n comments.txt)" = 0 ] && ok || bad "$1: no comment ($(cat "$U/comments.txt"))"
  [ -n "${2:-}" ] || { [ "$(n reads.txt)" = 0 ] && ok || bad "$1: no status read ($(cat "$U/reads.txt"))"; }
}

# U1
ureset; hook merge-queue
[ "$RC" = 0 ] && ok || bad "U1: rc 0 (got $RC; log: $(cat "$U/log.txt"))"
[ "$(n dels.txt)" = 1 ] && grep -qF "gh api -X DELETE repos/$SLUG/issues/41/labels/merge-queue" "$U/dels.txt" && ok \
  || bad "U1: one DELETE of merge-queue ($(cat "$U/dels.txt"))"
grep -qxF "$SLUG $HD prequeue-verdict" "$U/reads.txt" && ok || bad "U1: the read asks for the prequeue-verdict context ($(cat "$U/reads.txt"))"
[ "$(n comments.txt)" = 1 ] && ok || bad "U1: one comment ($(cat "$U/comments.txt"))"
grep -qF "$SLUG 41 This head (\`${HD:0:12}\`) has the \`merge-queue\` label but no \`prequeue-verdict\` status" "$U/comments.txt" && ok \
  || bad "U1: the comment names the head and the missing status ($(cat "$U/comments.txt"))"
grep -qF "Missing step: the merge conductor's pre-queue gate." "$U/comments.txt" && ok || bad "U1: the comment names the missing step"
grep -qF 'must first publish `prequeue-verdict` = `success` on the head' "$U/comments.txt" && ok || bad "U1: the comment names the verdict a labelling path must carry"
grep -qxF "PQ_UNVERDICTED $KEY $HD label off, comment=posted" "$U/log.txt" && ok || bad "U1: one PQ_UNVERDICTED line ($(cat "$U/log.txt"))"
grep -qxF "pqunv $KEY $HD" "$U/attempts.txt" && ok || bad "U1: the pqunv mark ($(cat "$U/attempts.txt"))"
# U16: the same head again
: > "$U/dels.txt"; : > "$U/comments.txt"; : > "$U/reads.txt"; hook merge-queue
untouched U16

# U2
ureset; hook "merge-queue,hotfix"
[ "$RC" = 0 ] && [ "$(n dels.txt)" = 1 ] && [ "$(n comments.txt)" = 1 ] && ok || bad "U2: a hotfix priority label still acts (rc $RC)"

# U4..U8: another holder or another queue
for c in "U4 merge-queue,queued" "U5 checking,merge-queue" "U6 merge-queue,fix-main-red" "U7 queue-solo,merge-queue" "U8 merge-queue,queue-flake-fix"; do
  ureset; hook "${c#* }"; untouched "${c%% *}"
done

# U9: the Mac verdict
ureset; echo success > "$U/st"; hook merge-queue
untouched U9 reads
grep -qxF "pqunvok $KEY $HD" "$U/attempts.txt" && ok || bad "U9: the pqunvok mark ($(cat "$U/attempts.txt"))"
: > "$U/reads.txt"; hook merge-queue
[ "$(n reads.txt)" = 0 ] && ok || bad "U9: no second read on a head with a status ($(cat "$U/reads.txt"))"
# U10 / U11
ureset; echo failure > "$U/st"; hook merge-queue; untouched U10 reads
ureset; echo pending > "$U/st"; hook merge-queue; untouched U11 reads
# U12: unread
ureset; echo rc2 > "$U/st"; hook merge-queue; untouched U12 reads
[ -s "$U/attempts.txt" ] && bad "U12: nothing written on an unread status ($(cat "$U/attempts.txt"))" || ok
hook merge-queue
[ "$(n reads.txt)" = 2 ] && ok || bad "U12: read again next call ($(cat "$U/reads.txt"))"

# U13: no key in the conf; another repo's conf
ureset; sed -i '/^default_status_check=prequeue-verdict$/d' "$U/h/config/mergify/repos/cromford.conf"; hook merge-queue; untouched U13
ureset; hook merge-queue "" "" example-org/project-3; untouched U13-project-3
ureset; hook merge-queue "" "" example-org/no-such-repo; untouched U13-noconf
# U14
ureset; hook merge-queue-paused; untouched U14
# U15
ureset; echo 0 > "$U/knob"; hook merge-queue; untouched U15
ureset; ( MC_PREQUEUE_UNVERDICTED=0; hook merge-queue; exit "$RC" ); RC=$?; untouched U15-env

# U17: merges off
ureset; hook merge-queue 0; untouched U17 reads
[ "$(n log.txt "$KEY WOULD unqueue ${HD:0:8}: no prequeue-verdict (merges off)")" = 1 ] && ok || bad "U17: one WOULD line ($(cat "$U/log.txt"))"
hook merge-queue 0
[ "$(n log.txt WOULD)" = 1 ] && ok || bad "U17: no second WOULD line ($(cat "$U/log.txt"))"
hook merge-queue 0 "$H2"
[ "$(n log.txt WOULD)" = 2 ] && ok || bad "U17: a new head gets its own WOULD line ($(cat "$U/log.txt"))"

# U18: DELETE 500, then 200
ureset; touch "$U/del500"; hook merge-queue
[ "$RC" = 1 ] && [ "$(n dels.txt)" = 1 ] && [ "$(n comments.txt)" = 0 ] && ok || bad "U18: a failed DELETE posts nothing (rc $RC, comments $(n comments.txt))"
grep -q '^pqunv ' "$U/attempts.txt" && bad "U18: no mark after a failed DELETE" || ok
grep -qF "PQ_UNVERDICTED unqueue of ${HD:0:8} FAILED" "$U/log.txt" && ok || bad "U18: one FAILED line ($(cat "$U/log.txt"))"
rm -f "$U/del500"; hook merge-queue
[ "$RC" = 0 ] && [ "$(n dels.txt)" = 2 ] && [ "$(n comments.txt)" = 1 ] && ok || bad "U18: retried next call, then one comment (rc $RC, dels $(n dels.txt), comments $(n comments.txt))"
# U18b
ureset; touch "$U/del404"; hook merge-queue
[ "$RC" = 1 ] && [ "$(n dels.txt)" = 1 ] && [ "$(n comments.txt)" = 0 ] && ok || bad "U18b: a 404 DELETE is a FAILED line, rc 1, no comment (rc $RC, dels $(n dels.txt), comments $(n comments.txt))"
grep -q '^pqunv ' "$U/attempts.txt" && bad "U18b: no mark after a 404 DELETE" || ok
grep -qF "PQ_UNVERDICTED unqueue of ${HD:0:8} FAILED" "$U/log.txt" && ok || bad "U18b: one FAILED line ($(cat "$U/log.txt"))"
# the label is gone, so the next call's label list no longer holds it
: > "$U/dels.txt"; : > "$U/comments.txt"; : > "$U/reads.txt"; hook ""
untouched U18b-next

# U19: the NHV path already took it out
ureset; echo "nhvunqueue $KEY $HD" > "$U/attempts.txt"; hook merge-queue; untouched U19

# U21: a failed comment
ureset; touch "$U/cfail"; hook merge-queue
[ "$RC" = 0 ] && grep -qxF "PQ_UNVERDICTED $KEY $HD label off, comment=failed" "$U/log.txt" && ok || bad "U21: comment=failed, rc 0 (rc $RC; $(cat "$U/log.txt"))"
hook merge-queue
[ "$(n comments.txt)" = 1 ] && ok || bad "U21: a failed comment is not retried ($(n comments.txt))"

# U22
ureset; UACTIONS=0 hook merge-queue; untouched U22

[ -s "$U/net.txt" ] && bad "unit: no network ($(cat "$U/net.txt"))" || ok

# ── the conductor half ──────────────────────────────────────────────────────
# shellcheck source=tests/lib/gh-list-bridge.sh
. "$DIR/tests/lib/gh-list-bridge.sh" || exit 1
# shellcheck source=tests/lib/verdict-fixture.sh
. "$DIR/tests/lib/verdict-fixture.sh" || exit 1
vpf_export || exit 1
# shellcheck source=tests/lib/nhv-conductor-fixture.sh
. "$DIR/tests/lib/nhv-conductor-fixture.sh" || exit 1
nhvf_setup || { echo "FAIL: fixture setup"; exit 1; }
# The lib sits where the real driver finds it: its merge-conductor.d block
# sources every *.sh in $H/bin/merge-conductor.d. mc-prequeue.sh is an empty
# stub, so no pq_gate exists in this tree and the hook is the only pre-queue
# code that runs.
mkdir -p "$T/h/bin/merge-conductor.d" && cp "$LIB" "$T/h/bin/merge-conductor.d/" || { echo "FAIL: lib install"; exit 1; }
: > "$T/h/bin/lib/mc-prequeue.sh"
mkdir -p "$T/h/config/mergify/repos"
printf 'slug=example-org/mgfy-os\ncheck=ci\ndefault_status_check=prequeue-verdict\n' > "$T/h/config/mergify/repos/mgfy-os.conf"
# A gh wrapper: the comment body (sent as a file) goes to comment-bodies.txt,
# and with $T/pqv the status read carries prequeue-verdict success.
mv "$T/fakebin/gh" "$T/fakebin/gh.inner"
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
prev=""
for a in "\$@"; do case "\$prev:\$a" in -F:body=@*) cat "\${a#body=@}" >> "$T/comment-bodies.txt"; echo >> "$T/comment-bodies.txt" ;; esac; prev="\$a"; done
if [ -e "$T/pqv" ]; then case "\$*" in *"api -i -X GET repos/"*"/commits/"*"/status"*)
  printf '%s\n' "\$*" >> "$T/status-reads.txt"
  exec restpr --raw 200 '{"state":"success","statuses":[{"context":"lead-verdict","state":"success"},{"context":"prequeue-verdict","state":"success"}]}' ;;
esac; fi
exec "$T/fakebin/gh.inner" "\$@"
EOF
chmod +x "$T/fakebin/gh"
H41=cccccccc00cccccccccccccccccccccccccccc41
nhvf_pr 41 "$H41"
dels() { nhvf_count . label-dels.txt; }
bodies() { local c; c=$(grep -c 'prequeue-verdict' "$T/comment-bodies.txt" 2>/dev/null); echo "${c:-0}"; }
person_label() { # a READY row, then a person adds the label; Mergify shows no witness
  nhvf_reset; echo none > "$T/checkmode"; : > "$T/comment-bodies.txt"
  printf 'merge-queue\n' > "$T/labels-41"
}

# E1
person_label; nhvf_tick
[ "$(dels)" = 1 ] && grep -q 'repos/example-org/mgfy-os/issues/41/labels/merge-queue' "$T/label-dels.txt" && ok \
  || bad "E1: one DELETE of the person's label (got: $(cat "$T/label-dels.txt"); log: $(grep -F '#41' "$CLOG" | tail -4); err: $(tail -3 "$T/tick.err"))"
[ "$(bodies)" = 1 ] && grep -qF "Missing step: the merge conductor's pre-queue gate." "$T/comment-bodies.txt" && ok \
  || bad "E1: one comment that names the missing step (got: $(cat "$T/comment-bodies.txt"))"
grep -qF "PQ_UNVERDICTED example-org/mgfy-os#41 $H41 label off, comment=posted" "$CLOG" && ok || bad "E1: the conductor log line ($(grep -F '#41' "$CLOG" | tail -4))"
grep -qxF merge-queue "$T/labels-41" && bad "E1: the label is off" || ok
nhvf_clear; : > "$T/comment-bodies.txt"; printf 'merge-queue\n' > "$T/labels-41"; nhvf_tick
[ "$(dels)" = 0 ] && [ "$(bodies)" = 0 ] && ok || bad "E1: the next tick on the same head does nothing (dels $(dels), comments $(bodies))"
# E2: the head carries the pre-queue verdict (the Mac path)
person_label; touch "$T/pqv"; nhvf_tick; rm -f "$T/pqv"
[ "$(dels)" = 0 ] && [ "$(bodies)" = 0 ] && ok || bad "E2: a head with prequeue-verdict success keeps its label (dels $(dels), comments $(bodies))"
grep -qxF merge-queue "$T/labels-41" && ok || bad "E2: the label stays on"
# E3: the repo's conf does not set the key
person_label; printf 'slug=example-org/mgfy-os\ncheck=ci\n' > "$T/h/config/mergify/repos/mgfy-os.conf"; nhvf_tick
[ "$(dels)" = 0 ] && [ "$(bodies)" = 0 ] && ok || bad "E3: no key, no action (dels $(dels), comments $(bodies))"

echo "prequeue-unverdicted.bh-11265-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
