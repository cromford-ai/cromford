#!/bin/bash
# bin/lib/redact-cmd.sh — take the secrets out of a shell command before it is
# written to a log or shown (BH-11952). Sourced, never executed: functions only.
#
#   redact_cmd <text>   prints <text> with each secret value as `***`.
#                       rc 0  the text is redacted.
#                       rc 1  it could not run. Nothing is printed, and the
#                             caller must not write the text it has.
#
# Two callers write a refused command to a durable file: bin/iron-law-guard.sh
# (logs/findings.log, which bin/rule-miner.sh copies into a PR body, and
# logs/ALERTS.log) and bin/lane-shims/_fence.sh (state/lane-fence/). The fence
# sees argv after the shell expanded it, so a connection string is there in full;
# the guard sees the text as the agent typed it, with quotes and assignments.
#
# WHAT IS A SECRET, by its place in the text:
#   scheme://<userinfo>@       the host stays. One slash too: a guard reason holds
#                              a path that realpath made of a URL
#   --password|--pass|--pwd|--token|--secret|--api-key <v>, one dash or two, with
#                              a space or `=`; PGPASSWORD and MYSQL_PWD the same
#   -p<v>                      mysql's glued form. A bare -p and --prod stay
#   -p <v>, -t <v>, -a <v>     a short option and its value, in a text that names
#                              the tool: -p for mongosh, mongo and sshpass, -t for
#                              vercel and vc, -a for redis-cli. The whole text is
#                              judged, so a `mkdir -p x` beside it is cut too
#   <NAME>=<v>                 a name that holds TOKEN, SECRET, PASSWORD, ... in
#                              capitals or not: GH_TOKEN=, password=, ?token=
#   Bearer <v>, Basic <v>, Authorization: <v>
#                              the header, with any scheme or none
#   -u <user>:<v>              curl's login
# and by its shape, whatever is in front: bin/lib/token-redact.sh.
# A value is a quoted text ('..', "..", $'..') or runs to the next space or quote.
# LIMITS: a secret with no such name, place or shape, and a quoted value whose
# closing quote is missing is cut to the end of the line. Redact BEFORE a cut to
# a length: a cut can take the pattern and leave the value.
#
# Redact for a log only. A classifier must read the real command: `***` can stand
# where a host or a verb was.

# shellcheck source=bin/lib/token-redact.sh
. "$(dirname "${BASH_SOURCE[0]}")/token-redact.sh" 2>/dev/null || true

# One value: quoted, or bare up to a space or a quote. sed takes the LONGEST form
# that fits, so the two forms with no closing quote accept no later quote: else
# they would win over the closed form and take the rest of the command.
_RC_V="(\\\$?'[^']*('|\$)|\\\$?\"([^\"\\\\]|\\\\.)*(\"|\\\\?\$)|[^[:space:]'\"]+)"
_RC_NAME='[A-Za-z0-9_]*(TOKEN|SECRET|PASSWORD|PASSWD|API_?KEY|PRIVATE_KEY|ACCESS_KEY|_KEY|CREDENTIAL|token|secret|password|passwd|api_?key|private_key|access_key|credential)[A-Za-z0-9_]*'

redact_cmd() {
  local out o short=() b='(^|[^A-Za-z0-9_])' e='($|[^A-Za-z0-9_-])'
  declare -F token_redact >/dev/null || return 1
  [[ "$1" =~ ${b}(mongo(sh)?|sshpass)$e ]] && short+=(p)
  [[ "$1" =~ ${b}(vercel|vc)$e ]] && short+=(t)
  [[ "$1" =~ ${b}redis-cli$e ]] && short+=(a)
  o=$(IFS='|'; printf '%s' "${short[*]-}")
  out=$(set -o pipefail
    printf '%s' "$1" | LC_ALL=C sed -E \
      -e 's#([A-Za-z][A-Za-z0-9+.-]*:/{1,2})[^/[:space:]'"'"'"]*@#\1***@#g' \
      ${o:+-e "s/((^|[[:space:]'\"])-($o)['\"]?[[:space:]=]+)$_RC_V/\\1***/g"} \
      -e "s/((^|[[:space:]])(-{1,2}(password|pass|pwd|token|secret|api-key)|PGPASSWORD|MYSQL_PWD)[= ])$_RC_V/\\1***/g" \
      -e "s/((^|[[:space:]])-p)('[^']*'|\"[^\"]*\"|[^-=[:space:]'\"][^[:space:]'\"]*)/\\1***/g" \
      -e "s/((^|[^A-Za-z0-9_])$_RC_NAME=)$_RC_V/\\1***/g" \
      -e "s/((^|[^A-Za-z0-9-])[A-Za-z0-9-]*([Kk]ey|[Tt]oken|[Ss]ecret|[Pp]assword): *)[^[:space:]'\"]+/\\1***/g" \
      -e 's/([A-Za-z0-9_-]*([Kk]ey|[Tt]oken|[Ss]ecret|[Pp]assword)\\?" *: *\\?")[^"\]*/\1***/g' \
      -e "s/([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]: *)[^'\"]+/\\1***/g" \
      -e "s/(([Bb]earer|[Bb]asic) +)[^[:space:]'\"]+/\\1***/g" \
      -e "s/((^|[[:space:]])(-u|--user)[= ]?['\"]?[^[:space:]:'\"]+:)[^[:space:]'\"]+/\\1***/g" \
      2>/dev/null | token_redact 2>/dev/null) || return 1
  printf '%s' "$out"
}
