# >>> mput error note (BH-7174)
# A failed push used to log "FAILED" with no reason: mexec sent flyctl's stderr
# to /dev/null. mexec still does that for every caller but mput (many read its
# stdout as data, so stderr must never join it); mput alone sets _mexec_err to
# a temp file and, on a non-zero rc, writes ONE line per machine with flyctl's
# last stderr line. Lowercase on purpose: it is a per-call local, not a knob.
mexec() { # mexec <machine-id> <cmd>
  timeout 90 "$FLY" ssh console -a "$APP" --machine "$1" -C "/bin/sh -c $(printf '%q' "$2")" 2>"${_mexec_err:-/dev/null}"
}
mput() { # mput <machine-id> <local-file> <remote-path>  (base64 through console)
  # Seed mode (BH-7430): the file goes to the machine's --file-local seed.
  if [ -n "${POOL_SEED_DIR:-}" ]; then pool_seed_put "$2" "$3"; return; fi
  local B64 rc _mexec_err; B64=$(base64 -w0 "$2")
  _mexec_err=$(mktemp "${TMPDIR:-/tmp}/mput-err.XXXXXX" 2>/dev/null) || _mexec_err=""
  mexec "$1" "mkdir -p $(dirname "$3") && echo $B64 | base64 -d > $3 && chmod 600 $3" >/dev/null
  rc=$?
  [ "$rc" = 0 ] || mput_fail_note "$1" "$3" "$rc" "$_mexec_err"
  [ -n "$_mexec_err" ] && rm -f "$_mexec_err"
  return "$rc"
}
# >>> seed put (BH-7430)
# pool_seed_put <local-file> <remote-path>: in seed mode ($POOL_SEED_DIR set by
# pool_pull_decide), mput copies the file to $POOL_SEED_DIR/<remote-path>, and
# `fly machine run --file-local /run/harness-seed/<remote-path>=<copy>` writes
# it on the machine before boot. fly/entrypoint.sh moves it to <remote-path>.
# Only the three trees the push path writes are allowed, so a bad path in a
# relay can never place a file anywhere else on the machine.
pool_seed_put() {
  case "${2:-}" in
    /run/harness/*|/run/harness-env/*|/data/harness/state/*) ;;
    *) return 1 ;;
  esac
  case "$2" in *..*|*[!A-Za-z0-9._/-]*) return 1 ;; esac
  [ -r "${1:-}" ] || return 1
  ( umask 077; mkdir -p "$POOL_SEED_DIR$(dirname "$2")" && cp "$1" "$POOL_SEED_DIR$2" ) 2>/dev/null
}
# <<< seed put
# mput_fail_note <mid> <remote-path> <rc> <errfile> -> one `push of <path>
# FAILED rc=<n>: <text>` line, the first time a machine fails a push. The marker
# $POOL/.<mid>.puterr goes with the machine's other state. The command line
# carries the base64 of the env bundle, so if flyctl echoes it, every run of 40+
# base64 characters is withheld, and a credential shape withholds the text.
mput_fail_note() {
  local why
  ( set -C; : > "$POOL/.$1.puterr" ) 2>/dev/null || return 0
  if [ -z "${4:-}" ] || [ ! -r "$4" ]; then
    why="(stderr not captured)"
  else
    why=$(grep -v '^[[:space:]]*$' "$4" | tail -n 1 | tr -d '\000-\037' \
          | sed -E 's#[A-Za-z0-9+/=]{40,}#<base64 withheld>#g' | cut -c1-240)
    [ -n "$why" ] || why="(flyctl printed nothing)"
    if grep -Eq 'gh[pousr]_[A-Za-z0-9]{20,}|github_pat_|sk-ant-|sk-or-|=[A-Za-z0-9_./+-]{32,}' <<<"$why"; then
      why="reason withheld: flyctl output looked like a credential"
    fi
  fi
  [ "$3" = 124 ] && why="$why (timeout 90s)"
  say "$1: push of $2 FAILED rc=$3: $why"
  return 0
}
# <<< mput error note
# >>> fly error reason (hotfix pool-fly-stderr)
# fly_err_reason <errfile> -> prints " :: <reason>" for a say line, or nothing.
# A failed `machine run` or harness sftp used to log no reason: flyctl's stderr
# went to /dev/null (project-6-os, 2026-10-29 20:13Z-20:51Z, 33-100% of launches
# failed and nobody could say why). The reason is the last non-empty stderr
# line, control characters removed, redacted, at most 200 characters. Redacted
# to <redacted>: everything after "FlyV1 ", the word after "Bearer ", a GitHub
# token shape, and any run of 40+ base64/hex characters.
fly_err_reason() {
  local why
  [ -n "${1:-}" ] && [ -f "$1" ] && [ -r "$1" ] || return 0
  why=$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 1 | tr -d '\000-\037' \
        | sed -E -e 's#FlyV1 .*#FlyV1 <redacted>#' \
                 -e 's#([Bb]earer) [^[:space:]]+#\1 <redacted>#g' \
                 -e 's#gh[pousr]_[A-Za-z0-9_.-]{20,}#<redacted>#g' \
                 -e 's#github_pat_[A-Za-z0-9_]{22,}#<redacted>#g' \
                 -e 's#[A-Za-z0-9+/=_-]{40,}#<redacted>#g' \
        | cut -c1-200)
  [ -n "$why" ] || why="(flyctl printed nothing)"
  printf ' :: %s' "$why"
}
# <<< fly error reason

# >>> fly run failure detail (BH-8742)
# A failed `machine run` logged only the LAST stderr line, cut at 200 chars,
# with no rc and no class, so a capacity or quota wall looked like any other
# failure and nothing paged on it. The detail line adds the rc, a class and
# the START of stderr; capacity and quota failures are counted per class in
# a box-local window and alert once when they repeat.

# fly_err_head <errfile> [chars] -> the start of stderr on one line: every
# non-empty line joined with a space, control characters removed, redacted
# with the fly_err_reason rules, THEN cut (a token across the cut never leaks
# a prefix). Limit: knob POOL_RUN_ERR_CHARS
# (catalog/lanes.d/fly-pool.knobs.d/POOL_RUN_ERR_CHARS.json), fallback 300.
fly_err_head() {
  local n="${2:-300}" h
  case "$n" in ''|*[!0-9]*|0) n=300 ;; esac
  [ -n "${1:-}" ] && [ -f "$1" ] && [ -r "$1" ] || { printf '(stderr not captured)'; return 0; }
  h=$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tr '\n' ' ' | tr -d '\000-\037' \
      | sed -E -e 's#FlyV1 .*#FlyV1 <redacted>#' \
               -e 's#([Bb]earer) [^[:space:]]+#\1 <redacted>#g' \
               -e 's#gh[pousr]_[A-Za-z0-9_.-]{20,}#<redacted>#g' \
               -e 's#github_pat_[A-Za-z0-9_]{22,}#<redacted>#g' \
               -e 's#[A-Za-z0-9+/=_-]{40,}#<redacted>#g' \
               -e 's#[[:space:]]+$##' \
      | cut -c1-"$n")
  [ -n "$h" ] || h="(flyctl printed nothing)"
  printf '%s' "$h"
}

# fly_run_fail_class <errfile> <rc> -> capacity | quota | api | other.
# First match wins, case-insensitive. "rate limit" is never a quota wall: it
# is taken out of the text before the quota check.
fly_run_fail_class() {
  local t="" rc="${2:-}"
  [ -n "${1:-}" ] && [ -f "$1" ] && [ -r "$1" ] && t=$(tr '\n' ' ' < "$1" 2>/dev/null)
  if grep -Eqi 'insufficient (resources|memory|cpu|capacity)|no capacity|capacity (is )?(not )?available|not enough capacity|could not reserve resource|no (hosts|workers) available' <<<"$t"; then
    echo capacity
  elif sed -E 's/rate[ -]?limit(ed|s)?( (reached|exceeded))?//Ig' <<<"$t" \
       | grep -Eqi 'quota|(machine|machines|cpu|cpus|memory|vm|org|organization)[a-z ]{0,20} limit|limit (reached|exceeded)|maximum number of machines|too many machines'; then
    echo quota
  elif [ "$rc" = 124 ] || [ "$rc" = 137 ] \
       || grep -Eqi 'timed out|timeout|deadline exceeded|(^|[^0-9])5[0-9]{2}([^0-9]|$)|internal server error|bad gateway|service unavailable|rate limit|too many requests|(^|[^0-9])429([^0-9]|$)|connection reset|connection refused' <<<"$t"; then
    echo api
  else
    echo other
  fi
}

# fly_run_fail_note <key> <errfile> <rc>: one detail line for a failed
# `machine run`; a capacity or quota failure is also counted. Returns 0.
fly_run_fail_note() {
  local key="${1:-}" ef="${2:-}" rc="${3:-}" cls head live
  case "$rc" in ''|*[!0-9]*) rc='?' ;; esac
  cls=$(fly_run_fail_class "$ef" "$rc")
  # Knob POOL_RUN_ERR_CHARS (fly-pool.knobs.d/POOL_RUN_ERR_CHARS.json), fallback 300.
  head=$(fly_err_head "$ef" "${POOL_RUN_ERR_CHARS:-300}")
  # Live machines = the machine records, as the pool's "$POOL"/*.json glob
  # sees them: dotfiles (.sweep.json) are not machines.
  live=$(find "${POOL:-/nonexistent}" -maxdepth 1 -type f -name '*.json' ! -name '.*' 2>/dev/null | wc -l | tr -d ' ')
  say "machine run error detail for $key: rc=$rc class=$cls live=${live:-0} :: $head"
  case "$cls" in capacity|quota) fly_run_fail_count "$key" "$cls" "${live:-0}" "$head" ;; esac
  return 0
}

# fly_run_fail_count <key> <class> <live> <head>: add one line to
# $PMARKS/_run-fails.tsv (<epoch>\t<class>, pruned to the window on every
# write), and alert once per class per window when the class count reaches
# the threshold. The stamp is written before the send: a lost send is one
# lost alert, never a repeat. Knobs (catalog/lanes.d/fly-pool.knobs.d/):
# POOL_RUN_FAIL_WINDOW_S (600), POOL_RUN_FAIL_ALERT_N (3, 0 = off),
# POOL_RUN_FAIL_LOCK_WAIT_S (5). Returns 0.
fly_run_fail_count() {
  local key="$1" cls="$2" live="$3" head="$4" win n wt now res cnt fire msg
  [ -n "${PMARKS:-}" ] || return 0
  win="${POOL_RUN_FAIL_WINDOW_S:-600}"; case "$win" in ''|*[!0-9]*|0) win=600 ;; esac
  n="${POOL_RUN_FAIL_ALERT_N:-3}"; case "$n" in ''|*[!0-9]*) n=3 ;; esac
  wt="${POOL_RUN_FAIL_LOCK_WAIT_S:-5}"; case "$wt" in ''|*[!0-9]*) wt=5 ;; esac
  mkdir -p "$PMARKS" 2>/dev/null || return 0
  now=$(date +%s)
  res=$( (
    flock -w "$wt" 9 || { echo busy; exit 0; }
    tsv="$PMARKS/_run-fails.tsv"; tmp="$tsv.tmp.$BASHPID"; stamp="$PMARKS/_run-fails.$cls.alerted"
    { [ -f "$tsv" ] && awk -F'\t' -v c=$((now - win)) '$1 ~ /^[0-9]+$/ && $1 + 0 > c' "$tsv"
      printf '%s\t%s\n' "$now" "$cls"; } > "$tmp" && mv -f "$tmp" "$tsv" || { rm -f "$tmp"; echo busy; exit 0; }
    k=$(awk -F'\t' -v c="$cls" '$2 == c' "$tsv" | wc -l | tr -d ' ')
    f=0
    if [ "$n" -gt 0 ] && [ "$k" -ge "$n" ]; then
      last=$(head -1 "$stamp" 2>/dev/null)
      if ! [[ "$last" =~ ^[0-9]+$ ]] || [ "$last" -le $((now - win)) ]; then
        printf '%s\n' "$now" > "$stamp" && f=1
      fi
    fi
    echo "$k $f"
  ) 9>"$PMARKS/_run-fails.lock" )
  if [ "$res" = busy ] || [ -z "$res" ]; then
    say "machine run failure count skipped for $key: lock busy"; return 0
  fi
  read -r cnt fire <<<"$res"
  [ "$fire" = 1 ] || return 0
  msg="[pool/$P] Fly machine run failed $cnt times in ${win}s with class $cls (live machines: $live). Last error: $head"
  say "$msg"
  HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" --project "$P" --id "pool-fly-run-$cls-$P" "$msg" >/dev/null 2>&1 || true
  return 0
}

# pool_sync_transient <errfile> <rc> -> rate-limited | connection-reset |
# timeout, or nothing: the harness sftp errors worth a retry (comment
# 6565721794 on BH-8742). Anything else prints nothing.
pool_sync_transient() {
  local t=""
  [ -n "${1:-}" ] && [ -f "$1" ] && [ -r "$1" ] && t=$(tr '\n' ' ' < "$1" 2>/dev/null)
  if grep -Eqi 'rate[ -]?limit|too many requests|(^|[^0-9])429([^0-9]|$)' <<<"$t"; then echo rate-limited
  elif grep -Eqi 'connection reset|reset by peer|econnreset' <<<"$t"; then echo connection-reset
  elif [ "${2:-}" = 124 ] || [ "${2:-}" = 137 ] || grep -Eqi 'timed out|timeout|deadline exceeded' <<<"$t"; then echo timeout
  fi
  return 0
}
# <<< fly run failure detail
