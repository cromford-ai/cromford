# shellcheck shell=bash
# alert-writer: by-design — it raises the one jobs-read-failed alert per lane, check and hour through bin/alert-line.sh
# bin/lib/jobs/read-note.sh — BH-10669: tell someone when a lane could not read
# the jobs API and went on with its local state. Sourced, never run. NOT in
# JC_MODULES: a caller sources it softly, and a box without it behaves as before.
#
# A lane asks the jobs API "is this already claimed, capped or braked?" before
# it starts work. When that read fails, the lane goes on with its per-box files
# (the fail-open contract of bin/lib/jobs/req.sh). That stays. What this lib
# adds is the alert: one line per lane, per check, per box, per window (the
# settings row jobs.read_note_window_s, 3600 s with no row), and one
# "jobs read recovered" log line when the read answers again. No function here
# changes a decision, and every one returns 0.
#
# The markers are box-local on purpose (the alert is per box):
# state/jobs-read-failed/, classed box-local in
# catalog/state-paths.d/10669-jobs-read-failed.json.
#
# The root is ${HARNESS:-${H:-}} (D43). An empty or unwritable root: every
# function does nothing and returns 0.
#
#   jobs_read_class <rc> <status-file>   rc 0 + the class on stdout for a failed
#                                         read; rc 1 (nothing printed) for an answer
#   jobs_read_failed_note <lane> <check> <class>
#   jobs_read_recovered <lane> <check>
#   jobs_read_check <lane> <check> <rc> <status-file>   the one call-site line

_jrn_root() { # prints the harness root when it has a writable state/jobs-read-failed/ and logs/
  local h="${HARNESS:-${H:-}}"
  [ -n "$h" ] || return 1
  mkdir -p "$h/state/jobs-read-failed" "$h/logs" 2>/dev/null || return 1
  [ -w "$h/state/jobs-read-failed" ] && [ -w "$h/logs" ] || return 1
  printf '%s' "$h"
}

_jrn_stamp() { printf '%(%Y-%m-%dT%H:%M:%SZ)T' "${1:--1}"; }

# jobs_read_class <rc> <status-file> — the JOBS_STATUS_FILE word that
# _jobs_req wrote, read as a failure class. Only rc 1 can be a failed read:
# rc 0 is an answer, rc 2 a real miss (404), rc 9 a refusal (409).
jobs_read_class() {
  local rc="${1:-}" f="${2:-}" w=""
  [ "$rc" = 1 ] || return 1
  [ -n "$f" ] && [ -r "$f" ] || return 1 # no request was made (flag off, bad argument)
  read -r w < "$f" 2>/dev/null || [ -n "$w" ] || return 1
  case "$w" in
    curl_rc=28)   printf 'timeout' ;;
    curl_rc=*)    printf 'transport-rc%s' "${w#curl_rc=}" ;;
    not-json)     printf 'not-json' ;;
    no-secret)    printf 'no-secret' ;;
    http=404|http=409) return 1 ;; # a miss or a refusal the reader folded into rc 1
    # A JSON 2xx is an answer: the lane read the API. A shape the reader could
    # not use (every suite stub's default `{}`) is not an unreadable API, and
    # alerting on it put a jobs-read line into fixtures that pin their alerts.
    http=2*)      return 1 ;;
    http=*)       printf 'http-%s' "${w#http=}" ;;
    *)            return 1 ;; # no-url (no worker here on purpose, BH-1957) or unknown
  esac
  return 0
}

# _jrn_window — the dedup window in seconds. Settings row
# jobs.read_note_window_s, read from the box cache only (_setting_cached): a
# request here would wait on the API that just failed. Fallback 3600 = the
# ticket's "per UTC hour" when no row, no cache or a bad value.
_jrn_window() {
  local v=""
  if declare -F _setting_cached >/dev/null 2>&1; then
    v=$(_setting_cached jobs.read_note_window_s 2>/dev/null) || v=""
  fi
  case "$v" in ''|*[!0-9]*|0) v=3600 ;; esac
  printf '%s' "$v"
}

# jobs_read_failed_note <lane> <check> <class> — one alert per lane, check and
# window on this box. The bucket marker is written BEFORE the alert, so a
# failed alert never alerts again in the same window; it writes one line to
# logs/failovers.log instead. Always rc 0.
jobs_read_failed_note() {
  local lane="${1:-}" check="${2:-}" class="${3:-unknown}" h now win d key box line arc
  [ -n "$lane" ] && [ -n "$check" ] || return 0
  h=$(_jrn_root) || return 0
  d="$h/state/jobs-read-failed"
  key="${lane//[!A-Za-z0-9_-]/_}.${check//[!A-Za-z0-9_-]/_}"
  now="${JOBS_READ_NOTE_NOW:-$(printf '%(%s)T' -1)}"
  case "$now" in ''|*[!0-9]*) return 0 ;; esac
  win=$(_jrn_window)
  : > "$d/$key.down" 2>/dev/null
  ( set -C; : > "$d/$key.$((now / win))" ) 2>/dev/null || return 0
  # Retention: an older bucket of this lane+check has no use once a new one
  # exists, so every other bucket file goes. One find per new bucket.
  find "$d" -maxdepth 1 -name "$key.[0-9]*" ! -name "$key.$((now / win))" -delete 2>/dev/null
  box="${JOBS_BOX:-$(hostname 2>/dev/null)}"
  line="[jobs-read] $lane on $box: the $check read of the jobs API failed ($class). The lane continued on local state: the cross-box guard of this check is off until the read works. Check worker/jobs and logs/jobs-client.log (BH-10669)."
  arc=1
  if [ -x "$h/bin/alert-line.sh" ]; then
    HARNESS="$h" "$h/bin/alert-line.sh" --id "jobs-read-failed:$lane:$check" --project fleet "$line" \
      7>&- 8>&- </dev/null >/dev/null 2>&1
    arc=$?
  fi
  [ "$arc" -eq 0 ] || { echo "$(_jrn_stamp "$now") [fleet] jobs-read alert failed for $lane/$check ($class)" >> "$h/logs/failovers.log"; } 2>/dev/null
  return 0
}

# jobs_read_recovered <lane> <check> — the read answered: when a failure was
# noted before, one "jobs read recovered" line in logs/jobs-client.log and the
# marker goes. No alert. Always rc 0.
jobs_read_recovered() {
  local lane="${1:-}" check="${2:-}" h key
  [ -n "$lane" ] && [ -n "$check" ] || return 0
  h="${HARNESS:-${H:-}}"; [ -n "$h" ] || return 0
  key="${lane//[!A-Za-z0-9_-]/_}.${check//[!A-Za-z0-9_-]/_}"
  [ -e "$h/state/jobs-read-failed/$key.down" ] || return 0
  rm -f "$h/state/jobs-read-failed/$key.down" 2>/dev/null || return 0
  { echo "$(_jrn_stamp "${JOBS_READ_NOTE_NOW:--1}") [jobs-read] jobs read recovered: $lane $check" >> "$h/logs/jobs-client.log"; } 2>/dev/null
  return 0
}

# jobs_read_check <lane> <check> <rc> <status-file> — the call-site line. A
# failed read is noted; an answer (rc 0, 2 or 9, or any http= word that is
# not a failure class) ends a noted failure. The status file is removed on
# every path. Always rc 0.
jobs_read_check() {
  local lane="${1:-}" check="${2:-}" rc="${3:-}" f="${4:-}" class w=""
  if class=$(jobs_read_class "$rc" "$f"); then
    jobs_read_failed_note "$lane" "$check" "$class"
  else
    [ -n "$f" ] && [ -r "$f" ] && read -r w < "$f" 2>/dev/null
    case "$rc:$w" in
      0:*|2:*|9:*|*:http=*) jobs_read_recovered "$lane" "$check" ;;
    esac
  fi
  [ -z "$f" ] || rm -f "$f" 2>/dev/null
  return 0
}
