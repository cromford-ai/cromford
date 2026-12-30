# shellcheck shell=bash
# bin/lib/human-facts.sh — the facts a stored question already names (BH-11934,
# BH-11922.0). A plan_blocked ticket often waits for a blocker, not for a
# person. This lib reads the blocker numbers from the question and asks GitHub
# whether they are closed. Sourced, never run; functions only. The caller of
# the action is bin/human-gate-sweep.sh; the action is human-facts-act.sh.
#
#   hf_parse <question>
#     Pure. One line `<fact><TAB><arg>` per fact, sorted and unique; nothing
#     when the question holds none. The one fact today is `blocker` (arg: the
#     issue or PR number). Four forms count, each only at the start of the
#     text or after `. ` or `; `:
#       Blocked-by #N (hard) is OPEN
#       hard dependency not merged ... "Blocked-by: #N (hard)"   (no `#` between)
#       depends on open PR #N
#       already in an open PR — PR #N
#   hf_check <project> <KEY> <lane> <question>
#     Nothing when the question holds no fact. Else one line of five fields:
#     yes|no|unknown <TAB> fact <TAB> evidence <TAB> rebuild|none <TAB>
#     {"fact":"blocker","arg":"N[,M]"}. yes = every blocker is closed. One
#     unreadable blocker is unknown, never yes, and is one log line. rc 2 and
#     nothing printed: no harness root.
#   hf_state_var <var> <owner/repo> <n>
#     The issue's state (open|closed) into <var>, read as the App. rc != 0 =
#     unreadable; GH_REST_STATUS and GH_REST_REASON say why.
#   hf_knob <settings key> <fallback> <min> <max>
#     The row's whole number, or <fallback> on no row, an outage, or a value
#     that is not a whole number from <min> to <max>.
#
# Root: ${HARNESS:-${H:-}}, never a literal (D43).

_HF_DIR="${BASH_SOURCE[0]%/*}"
# shellcheck source=bin/lib/human-gate.sh
command -v _hg_setting >/dev/null 2>&1 || . "$_HF_DIR/human-gate.sh"
# shellcheck source=bin/lib/gh-rest.sh
command -v gh_rest_issue_state_var >/dev/null 2>&1 || . "$_HF_DIR/gh-rest.sh"

# hf_log <text> — one line in the sweep lane's log; no root, no line.
hf_log() {
  local r="${HARNESS:-${H:-}}"
  [ -n "$r" ] || return 0
  printf '%s human-gate-sweep: facts: %s\n' "$(date -u +%FT%TZ)" "$1" >> "$r/logs/human-gate-sweep.log" 2>/dev/null
}

hf_knob() {
  local v
  v=$(_hg_setting "$1") || v=""
  if [[ $v =~ ^[1-9][0-9]{0,8}$ ]] && [ "$v" -ge "$3" ] && [ "$v" -le "$4" ]; then printf '%s' "$v"; else printf '%s' "$2"; fi
}

hf_parse() {
  local s="${1:-}" re m n out=""
  s="${s//[$'\r\n\t']/ }"
  re='(^ *|[.;] +)(Blocked-by:? #([1-9][0-9]*) \(hard\) is OPEN|hard dependency not merged[^#]*"Blocked-by: #([1-9][0-9]*) \(hard\)"|depends on open PR #([1-9][0-9]*)|already in an open PR +(—|–|-) +PR #([1-9][0-9]*))([^A-Za-z0-9]|$)'
  while [[ $s =~ $re ]]; do
    m="${BASH_REMATCH[0]}"
    n="${BASH_REMATCH[3]}${BASH_REMATCH[4]}${BASH_REMATCH[5]}${BASH_REMATCH[7]}"
    out+="$n"$'\n'
    # Go on after the match. Its last character stays, because it can be the
    # `.` or `;` that opens the next form; the `|` keeps `^` from matching in
    # the middle of the text.
    s="|${m: -1}${s#*"$m"}"
  done
  [ -z "$out" ] || printf '%s' "$out" | sort -nu | sed $'s/^/blocker\t/'
}

hf_state_var() {
  local _hf_rc=0
  command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$2" || true; }
  gh_rest_issue_state_var "$1" "$2" "$3" || _hf_rc=$?
  command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset
  [ "$_hf_rc" = 0 ] || return "$_hf_rc"
  case "${!1}" in open|closed) return 0 ;; *) return 75 ;; esac
}

hf_check() {
  local project="${1:-}" key="${2:-}" question="${4:-}" root="${HARNESS:-${H:-}}"
  local slug n st nums arg ev="" sep="" ans=yes act=none
  [ -n "$root" ] || return 2
  nums=$(hf_parse "$question" | cut -f2)
  [ -n "$nums" ] || return 0
  slug=$("$root/bin/fleet-conf.sh" "$project" repo 2>/dev/null) || slug=""
  for n in $nums; do
    # An empty slug is bad arguments to the read, so it is unreadable too.
    if hf_state_var st "$slug" "$n" </dev/null; then
      [ "$st" = closed ] || [ "$ans" = unknown ] || ans=no
    else
      ans=unknown; st=unreadable
      hf_log "unknown: $project $key: blocker ${slug:-no repo}#$n is unreadable (HTTP ${GH_REST_STATUS:-000}${GH_REST_REASON:+ $GH_REST_REASON}); it waits"
    fi
    ev+="$sep#$n is $st"; sep=", "
  done
  [ "$ans" = yes ] && act=rebuild
  arg="${nums//$'\n'/,}"
  printf '%s\tblocker\t%s\t%s\t{"fact":"blocker","arg":"%s"}\n' "$ans" "$ev" "$act" "$arg"
}
