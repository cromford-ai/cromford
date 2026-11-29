#!/bin/bash
# bin/break-it-probe.sh [<checkout>] — BH-10593: the break-it runner check with
# no model call. It runs bin/lib/break-it.sh bi_exec, the same code a lead
# review runs, on two fixed shell cases at HEAD of <checkout> (default
# $HARNESS, else /root/harness), as the user nobody, in a snapshot.
#   case 1  true
#   case 2  [ -r "$ROOT/tests" ]   (nobody can read the snapshot)
# Prints ONE line:
#   break-it-probe: clean (as nobody, <n>s)             rc 0
#   break-it-probe: could-not-run why=<slug>            rc 1  (slugs: bin/lib/break-it.sh header)
#   break-it-probe: could-not-run why=no-tests-dir|...  rc 2  (bad usage, no tests/ dir, not a git checkout)
# The run timeout is half of the settings row break_it.probe_left_s (60..3600,
# fallback 120 s, the floor bi_run already needs), the same half-of-left rule
# bi_exec uses for a review. No network but that one knob read (and only with
# HARNESS_SECRET set), no agent call, no write outside its own temp dir, which
# it removes. No ALERTS line: the output is the answer.
set -uo pipefail
BIN=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CK="${1:-${HARNESS:-/root/harness}}"
say() { printf 'break-it-probe: %s\n' "$*"; }
case "$CK" in -h|--help) sed -n '2,16p' "$0"; exit 0 ;; esac
[ "$#" -le 1 ] || { say "could-not-run why=usage"; exit 2; }
[ -d "$CK/tests" ] || { say "could-not-run why=no-tests-dir"; exit 2; }
git -C "$CK" rev-parse --verify -q HEAD >/dev/null 2>&1 || { say "could-not-run why=no-git-head"; exit 2; }
command -v jq >/dev/null 2>&1 || { say "could-not-run why=no-jq"; exit 2; }
# The knob read: setting_get through jobs-client, only where this box has the secret.
if [ -n "${HARNESS_SECRET:-}" ] && [ -r "$BIN/jobs-client.sh" ] && [ -r "$BIN/lib/jobs/settings.sh" ]; then
  # shellcheck source=/dev/null
  . "$BIN/jobs-client.sh" >/dev/null 2>&1 || true
fi
# shellcheck source=bin/lib/break-it.sh
. "$BIN/lib/break-it.sh" || { say "could-not-run why=no-lib"; exit 2; }
# break_it.probe_left_s: the seconds the probe treats as left (fallback 120).
LEFT=$(_bi_int probe_left_s 60 3600 120)
OD=$(mktemp -d "${TMPDIR:-/tmp}/break-it-probe.XXXXXX") || { say "could-not-run why=no-tmpdir"; exit 1; }
trap 'rm -rf "$OD"' EXIT
chmod 700 "$OD"
BI_FW=shell; BI_RUNDIR=.; BI_RUNREL=tests/bi-probe-breakit-test.sh; BI_PATH="$BI_RUNREL"
# shellcheck disable=SC2016
jq -nc '{framework:"shell",imports:[],cases:[
  {name:"c1 runs a case", body:"true"},
  {name:"c2 reads the snapshot", body:"[ -r \"$ROOT/tests\" ]"}]}' > "$OD/break-it.json"
bi_compose "$OD" HEAD
T0=$SECONDS
W=$(bi_exec "$CK" "$OD" "$LEFT" 2 HEAD 2>/dev/null)
if [ "$W" = clean ]; then
  say "clean (as nobody, $((SECONDS - T0))s)"; exit 0
fi
WHY=$(head -n 1 "$OD/break-it.why" 2>/dev/null | tr -cd 'a-z-' | head -c 32)
case "$W" in failed:*) WHY="${WHY:-case-failed}" ;; esac
say "could-not-run why=${WHY:-unrecorded}"
exit 1
