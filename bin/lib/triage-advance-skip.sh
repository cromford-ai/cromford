# shellcheck shell=bash
# bin/lib/triage-advance-skip.sh — skip the two in-app advance lanes on a tick
# where nothing they read has changed (BH-10303 point 3).
#
# inapp_released_lines (bin/lib/rt/scope.sh) runs bin/merged-ticket-advance.sh
# and bin/decompose-parent-close.sh on every in-app tick. Each has its own 600 s
# cooldown, and past it each re-reads the board and its tickets even when the
# board and the merged-PR list are the same as on its last run. tas_run runs a
# lane only when:
#   - TRIAGE_ADVANCE_SKIP is 0 (row lane.run-triage TRIAGE_ADVANCE_SKIP; fallback 1 = skip on), or
#   - the fingerprint is unknown (no gate file), or
#   - no stamp for this lane, or the stamp cannot be parsed, or
#   - the fingerprint differs from the stamp's, or
#   - the stamp is TRIAGE_ADVANCE_MAX_GAP_MIN minutes old or older
#     (row lane.run-triage TRIAGE_ADVANCE_MAX_GAP_MIN; fallback 30).
#
# The fingerprint (tas_fp) is sha256 of three inputs:
#   1. the board: state/<p>.gate.pending when non-empty, else state/<p>.gate.json;
#   2. the CLOSED and MERGED rows of state/<p>.prstates (number + state; the
#      epoch column is dropped, so a refresh that changed no state is not a change);
#   3. this project's lines of state/postmerge-qa-done.txt (the audited-merge
#      list merged-ticket-advance reads), matched on the `<p>-` build-key prefix.
#
# The stamp state/triage-advance-skip/<p>.<lane> is `<epoch>\t<sha256>`. It is
# written only when the lane's own .last mark changed during the call, that is
# when the lane passed its cooldown and really ran. A call that exited on its
# cooldown writes no stamp, so a board change seen then is not lost for 30 min.
# Box-local state (catalog/state-paths.d/10303-triage-advance-skip.json), two
# files per in-app project, no growth.
#
# Defines functions only; nothing runs on source. The root is $HARNESS, else
# $H; with neither, tas_run runs the command as before.

# tas_fp <harness> <project> -> the fingerprint on stdout; rc 1 and nothing
# printed when neither gate file exists.
tas_fp() {
  local h="${1:-}" p="${2:-}" g
  [ -n "$h" ] && [ -n "$p" ] || return 1
  g="$h/state/$p.gate.pending"
  [ -s "$g" ] || g="$h/state/$p.gate.json"
  [ -s "$g" ] || return 1
  {
    cat "$g"
    printf '\n--\n'
    awk -F'\t' '$2=="CLOSED"||$2=="MERGED"{print $1"\t"$2}' "$h/state/$p.prstates" 2>/dev/null | LC_ALL=C sort
    printf -- '--\n'
    awk -v p="$p-" 'index($3,p)==1' "$h/state/postmerge-qa-done.txt" 2>/dev/null
  } | sha256sum 2>/dev/null | awk 'length($1)==64{print $1; ok=1} END{exit !ok}'
}

# tas_due <harness> <project> <lane> -> rc 0 = run, rc 1 = skip. Sets TAS_FP
# (empty when the fingerprint is unknown). TAS_NOW_S pins the clock in tests.
tas_due() {
  local h="${1:-}" p="${2:-}" lane="${3:-}" st ep sfp gap now
  TAS_FP=""
  TAS_FP=$(tas_fp "$h" "$p") || TAS_FP=""
  [ "${TRIAGE_ADVANCE_SKIP:-1}" = 0 ] && return 0
  [ -n "$TAS_FP" ] || return 0
  st=$(cat "$h/state/triage-advance-skip/$p.$lane" 2>/dev/null) || return 0
  ep=${st%%$'\t'*}; sfp=${st#*$'\t'}
  case "$ep" in ''|*[!0-9]*) return 0 ;; esac
  [ "${#sfp}" = 64 ] || return 0
  [ "$sfp" = "$TAS_FP" ] || return 0
  # row lane.run-triage TRIAGE_ADVANCE_MAX_GAP_MIN; 30 is its documented fallback
  gap="${TRIAGE_ADVANCE_MAX_GAP_MIN:-30}"
  case "$gap" in ''|*[!0-9]*) gap=30 ;; esac
  [ "$gap" -ge 1 ] || gap=30
  now="${TAS_NOW_S:-$(date +%s)}"
  [ $(( now - ep )) -ge $(( gap * 60 )) ] && return 0
  return 1
}

# tas_run <lane> <lane-mark-file> <cmd...> -> the command's rc; 0 with no
# output when skipped. TAS_RAN is 1 when the command ran, 0 when skipped.
tas_run() {
  local lane="${1:-}" mark="${2:-}" h="${HARNESS:-${H:-}}" p="${PROJECT:-}" before after rc d now
  shift 2
  TAS_RAN=1
  if [ -z "$h" ] || [ -z "$p" ] || [ -z "$lane" ]; then "$@"; return; fi
  if ! tas_due "$h" "$p" "$lane"; then TAS_RAN=0; return 0; fi
  before=$(cat "$mark" 2>/dev/null)
  "$@"; rc=$?
  after=$(cat "$mark" 2>/dev/null)
  if [ -n "$TAS_FP" ] && [ -n "$after" ] && [ "$after" != "$before" ]; then
    d="$h/state/triage-advance-skip"
    now="${TAS_NOW_S:-$(date +%s)}"
    mkdir -p "$d" 2>/dev/null \
      && printf '%s\t%s\n' "$now" "$TAS_FP" > "$d/$p.$lane.tmp.$$" 2>/dev/null \
      && mv -f "$d/$p.$lane.tmp.$$" "$d/$p.$lane" 2>/dev/null \
      || rm -f "$d/$p.$lane.tmp.$$" 2>/dev/null
  fi
  return "$rc"
}
