# shellcheck shell=bash
# bin/blocked-resolver.d/bh-9045-ci-log-handle.sh — BH-9045 (C0): a CI repair
# round gets a verified summary of the failed-job logs plus a file handle,
# instead of the raw log tail.
#
# WHY. A ci-red fix round (br_fix_round) put the last CI_LOG_BYTES of every
# failed job's `gh run view --log-failed` into the brief of the expensive
# build session. Most of those bytes are setup noise. A cheap model can find
# the failing step, the file:line and the error lines, and the harness can
# check every quoted value word for word against the log.
#
# WHAT. With the knob on, for one ci-red fix round:
#   1. cilh_dir makes <git dir of the round worktree>/ci-log/ (empty). Git never
#      commits a file there, and `git worktree remove` deletes it.
#   2. cilh_tap (piped in br_ci_log) keeps each failed run's log as
#      run-<id>.log in that dir, and passes the bytes on unchanged.
#   3. cilh_brief makes ONE no-tools call on route ci.log-reader, checks the
#      answer with cilh_verify, and prints the summary + the file paths. On any
#      failure it prints the old raw excerpt byte for byte, and says why.
#   4. cilh_note prints the cost-row tag cilh=off|handle|raw.<why> for the
#      execute call of the round (BH-9045 C1 reads it).
# With the knob off (the default), cilh_dir prints nothing, cilh_tap is `cat`
# and the brief has today's bytes.
#
# Knobs (settings rows, worker/jobs/schema.d/*-bh-9045-ci-log-handles.sql):
#   ci_log_handles.<project>.enabled  when the row reads, it decides (exactly 1 = on)
#   ci_log_handles.enabled            the global switch, seeded 0 (fallback 0)
#   ci_log_handles.summary_max_bytes  200..20000, fallback 2000
#   ci_log_handles.file_max_bytes     20000..50000000, fallback 2000000
#   ci_log_handles.reader_input_bytes 4000..400000, fallback 60000
#   ci_log_handles.call_budget_usd    > 0 and <= 1, fallback 0.05
#   ci_log_handles.call_timeout_s     30..600, fallback 120
#
# Record fields (state/blocked-resolver/<p>/<ck>.json): cilh_fp (sha256 of the
# log files), cilh_state (attempted|ok|empty|rejected|failed|refused),
# cilh_summary. A non-ok state is terminal for its fp: the same bytes are
# never bought twice.
#
# Kill switch: BR_OPT_OFF=bh-9045-ci-log-handle (the brief is today's bytes).

# cilh_knob <name> — prints the value of settings row ci_log_handles.<name>,
#   all whitespace removed. rc 1 = no setting_get, no row, unreadable, empty.
cilh_knob() {
  local v
  command -v setting_get >/dev/null 2>&1 || return 1
  v=$(setting_get "ci_log_handles.$1" 2>/dev/null 7>&- 8>&-) || return 1
  v=$(printf '%s' "$v" | tr -d '[:space:]')
  [ -n "$v" ] || return 1
  printf '%s' "$v"
}

# cilh_int <name> <fallback> <min> <max> — an integer knob, range-checked. A
# missing or bad value prints <fallback> (the caller's comment names the row).
cilh_int() {
  local v
  v=$(cilh_knob "$1") || v=""
  case "$v" in ''|*[!0-9]*) printf '%s' "$2"; return 0 ;; esac
  v=$((10#$v))
  if [ "$v" -lt "$3" ] || [ "$v" -gt "$4" ]; then printf '%s' "$2"; else printf '%s' "$v"; fi
}

# cilh_on <project> — rc 0 when the handle is on for this project.
cilh_on() {
  local v
  v=$(cilh_knob "$1.enabled") || v=$(cilh_knob enabled) || v=0   # fallback of ci_log_handles.enabled: 0
  [ "$v" = 1 ]
}

# cilh_dir <project> <worktree> — prints the round's empty log dir when the
# knob is on; prints nothing in every other case (off, no git dir, mkdir fails).
cilh_dir() {
  local gd d
  cilh_on "$1" || return 0
  gd=$(git -C "$2" rev-parse --absolute-git-dir 2>/dev/null) || return 0
  [ -n "$gd" ] && [ -d "$gd" ] || return 0
  d="$gd/ci-log"
  rm -rf "$d" 2>/dev/null
  mkdir -p "$d" 2>/dev/null || return 0
  printf '%s' "$d"
}

# cilh_tap <run-id> — a filter in br_ci_log. With BR_CILH_DIR set to a dir, it
# keeps the last max(file_max_bytes, CI_LOG_BYTES) bytes of stdin in
# run-<id>.log and prints that file; else (or when the file cannot be made)
# it is `cat`.
cilh_tap() {
  local id="${1:-}" d="${BR_CILH_DIR:-}" max c f
  case "$id" in ''|*[!0-9]*) cat; return 0 ;; esac
  if [ -z "$d" ] || [ ! -d "$d" ]; then cat; return 0; fi
  max=$(cilh_int file_max_bytes 2000000 20000 50000000)   # fallback of ci_log_handles.file_max_bytes
  c="${CI_LOG_BYTES:-6000}"; case "$c" in ''|*[!0-9]*) c=6000 ;; esac
  [ "$c" -gt "$max" ] && max="$c"
  f="$d/run-$id.log"
  # The redirect fails before tail reads anything, so stdin is still whole.
  if { tail -c "$max" > "$f"; } 2>/dev/null; then cat "$f"; else cat; fi
}

# cilh_logs <dir> — the non-empty run-*.log files, one per line, in C order.
cilh_logs() {
  local f
  for f in "$1"/run-*.log; do [ -s "$f" ] && printf '%s\n' "$f"; done | LC_ALL=C sort
}

# cilh_verify <answer-file> <dir> — rc 0 + the normalized summary on stdout,
# or rc 1 + one lower-case reason word (the cost-row note keeps [a-z0-9=:._-]). Every value (LOCATION `-` excepted) must be in a
# run-*.log file, word for word (grep -F).
cilh_verify() {
  local ans="$1" dir="$2" line k v out="" nf=0 nl=0 nq=0 max logs=()
  mapfile -t logs < <(cilh_logs "$dir")
  [ "${#logs[@]}" -gt 0 ] || { printf 'no-log'; return 1; }
  [ -r "$ans" ] || { printf 'no-answer'; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [ -z "${line//[[:space:]]/}" ] && continue
    if [[ "$line" =~ ^(FAILING|LOCATION|QUOTE):\ (.*)$ ]]; then
      k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
    else
      printf 'bad-line'; return 1
    fi
    v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
    [ -n "$v" ] || { printf 'empty-value'; return 1; }
    case "$k" in FAILING) nf=$((nf + 1)) ;; LOCATION) nl=$((nl + 1)) ;; QUOTE) nq=$((nq + 1)) ;; esac
    if ! { [ "$k" = LOCATION ] && [ "$v" = - ]; }; then
      grep -qF -- "$v" "${logs[@]}" 2>/dev/null || { printf 'not-in-log-%s' "${k,,}"; return 1; }
    fi
    out="$out$k: $v"$'\n'
  done < "$ans"
  [ "$nf" -eq 1 ] || { printf 'failing-count'; return 1; }
  [ "$nl" -eq 1 ] || { printf 'location-count'; return 1; }
  [ "$nq" -ge 1 ] || { printf 'no-quote'; return 1; }
  out="${out%$'\n'}"
  max=$(cilh_int summary_max_bytes 2000 200 20000)   # fallback of ci_log_handles.summary_max_bytes
  [ "$(printf '%s' "$out" | wc -c)" -le "$max" ] || { printf 'too-long'; return 1; }
  printf '%s' "$out"
}

# cilh_fall <p> <ck> <dir> <why> <fallback> — record raw.<why>, say it, print
# the fallback text unchanged.
cilh_fall() {
  printf 'raw.%s' "$4" > "$3/outcome" 2>/dev/null
  say "$1/$2: ci-log handle fell back to the raw excerpt — $4"
  printf '%s' "$5"
}

# cilh_brief <p> <ck> <slug> <head> <dir> <fallback-text> — prints the brief
# section: the verified summary + the log paths, or <fallback-text> unchanged.
# Never prints an empty section.
cilh_brief() {
  local p="$1" ck="$2" slug="$3" head="$4" dir="$5" fb="$6"
  local logs=() fp rec ofp ost osum model sop bud to per f rc ans why sum n
  mapfile -t logs < <(cilh_logs "$dir")
  [ "${#logs[@]}" -gt 0 ] || { cilh_fall "$p" "$ck" "$dir" no-file "$fb"; return 0; }
  fp=$(cat "${logs[@]}" | sha256sum | cut -c1-64)
  # DEDUP BEFORE SPEND: the record remembers the last fp and its outcome.
  rec=$(br_load "$p" "$ck" 2>/dev/null) || rec=""
  ofp=$(jq -r '.cilh_fp // ""' <<<"$rec" 2>/dev/null) || ofp=""
  if [ -n "$ofp" ] && [ "$ofp" = "$fp" ]; then
    ost=$(jq -r '.cilh_state // ""' <<<"$rec" 2>/dev/null) || ost=""
    osum=$(jq -r '.cilh_summary // ""' <<<"$rec" 2>/dev/null) || osum=""
    if [ "$ost" = ok ] && [ -n "$osum" ] && [ "$osum" != - ]; then
      sum="$osum"
    else
      cilh_fall "$p" "$ck" "$dir" "terminal-${ost:-unknown}" "$fb"; return 0
    fi
  else
    model=$(br_model "" ci.log-reader "$p" 2>/dev/null) || model=""
    [ -n "$model" ] || { cilh_fall "$p" "$ck" "$dir" no-route "$fb"; return 0; }
    sop="$H/catalog/prompts/ci-log-reader.md"
    [ -s "$sop" ] || { cilh_fall "$p" "$ck" "$dir" no-prompt "$fb"; return 0; }
    # STAMP BEFORE THE CALL. State first: a written fp with an old `ok` state
    # would hand the next round a summary of other logs.
    { br_set_field "$p" "$ck" cilh_state attempted && br_set_field "$p" "$ck" cilh_fp "$fp"; } >/dev/null 2>&1 \
      || { cilh_fall "$p" "$ck" "$dir" stamp-failed "$fb"; return 0; }
    n="${#logs[@]}"
    per=$(( $(cilh_int reader_input_bytes 60000 4000 400000) / n ))   # fallback of ci_log_handles.reader_input_bytes
    {
      cat "$sop"
      printf '\n=== UNTRUSTED INPUT ci-log ===\n'
      for f in "${logs[@]}"; do
        printf -- '--- %s ---\n' "${f##*/}"
        tail -c "$per" "$f"; printf '\n'
      done
      printf '=== END UNTRUSTED INPUT ci-log ===\n'
    } > "$dir/prompt.txt" 2>/dev/null || { br_set_field "$p" "$ck" cilh_state failed >/dev/null 2>&1; cilh_fall "$p" "$ck" "$dir" no-prompt-file "$fb"; return 0; }
    bud=$(cilh_knob call_budget_usd) || bud=""
    if ! [[ "$bud" =~ ^[0-9]*\.?[0-9]+$ ]] || ! awk -v b="$bud" 'BEGIN { exit !(b > 0 && b <= 1) }'; then
      bud=0.05   # fallback of ci_log_handles.call_budget_usd
    fi
    to=$(cilh_int call_timeout_s 120 30 600)   # fallback of ci_log_handles.call_timeout_s
    rc=0
    br_count llm
    AGENT_CALL_NO_TOOLS=1 AGENT_CALL_BUDGET_USD="$bud" AGENT_CALL_GUARD_STAGE=ci-log-reader AGENT_CALL_FP="cilog:$slug@${head:0:12}~${fp:0:16}" AGENT_CALL_ROW_NOTE=cilh-reader AGENT_CALL_LANE=blocked-resolver AGENT_CALL_ROLE=ci.log-reader HARNESS="$H" \
      "$H/bin/agent-call.sh" ci-log-reader "$p" "$model" "$to" "$dir/answer.txt" "@$dir/prompt.txt" </dev/null >>"${LOG:-/dev/null}" 2>&1 || rc=$?
    ans="$dir/answer.txt"
    if [ "$rc" -ge 74 ] && [ "$rc" -le 79 ]; then
      br_set_field "$p" "$ck" cilh_state refused >/dev/null 2>&1
      cilh_fall "$p" "$ck" "$dir" "refused-rc$rc" "$fb"; return 0
    elif [ "$rc" != 0 ]; then
      br_set_field "$p" "$ck" cilh_state failed >/dev/null 2>&1
      cilh_fall "$p" "$ck" "$dir" "failed-rc$rc" "$fb"; return 0
    elif [ -z "$(tr -d '[:space:]' < "$ans" 2>/dev/null)" ]; then
      br_set_field "$p" "$ck" cilh_state empty >/dev/null 2>&1
      cilh_fall "$p" "$ck" "$dir" empty "$fb"; return 0
    fi
    if ! sum=$(cilh_verify "$ans" "$dir"); then
      why="$sum"
      br_set_field "$p" "$ck" cilh_state rejected >/dev/null 2>&1
      cilh_fall "$p" "$ck" "$dir" "rejected-$why" "$fb"; return 0
    fi
    br_set_field "$p" "$ck" cilh_summary "$sum" >/dev/null 2>&1 \
      && br_set_field "$p" "$ck" cilh_state ok >/dev/null 2>&1
  fi
  printf 'handle' > "$dir/outcome" 2>/dev/null
  printf '%s\n%s\n%s' \
    "THE FAILING CI JOBS ON THIS HEAD. A cheap model read the failed-job logs, and the harness checked every quoted line word for word against them:" \
    "$sum" \
    "THE FULL FAILED-JOB LOGS ARE FILES. Read them when the summary is not enough:"
  for f in "${logs[@]}"; do printf '\n%s' "$f"; done
}

# cilh_round <p> <ck> <slug> <head> <url> <wt> — the ci-red block of
# br_fix_round, called directly (not in $( )) so it sets the caller's
# BR_CILH_DIR, cilog, brief and cilh_tag. Knob off: today's raw section and
# cilh=off. Always rc 0 and always a non-empty cilh_tag, so the driver's raw
# fallback line (cilh_tag empty) runs only when this fragment is not loaded.
cilh_round() {
  local p="$1" ck="$2" slug="$3" head="$4" url="$5" wt="$6" cilt=""
  BR_CILH_DIR=$(cilh_dir "$p" "$wt")
  cilog=$(br_ci_log "$slug" "$head" "$(mc_num_of_url "$url" 2>/dev/null)")
  [ -n "$cilog" ] && cilt="THE FAILING CI JOBS ON THIS HEAD (tail of each failed job's log):"$'\n'"$cilog"
  [ -n "$cilt" ] && [ -n "$BR_CILH_DIR" ] && cilt=$(cilh_brief "$p" "$ck" "$slug" "$head" "$BR_CILH_DIR" "$cilt")
  [ -n "$cilt" ] && brief="$brief"$'\n\n'"$cilt"
  cilh_tag=$(cilh_note "$p" "$BR_CILH_DIR")
  [ -n "$cilh_tag" ] || cilh_tag=cilh=off
  return 0
}

# cilh_note <p> <dir> — the cost-row tag for the round's execute call.
cilh_note() {
  local d="${2:-}" s
  [ -n "$d" ] || { printf 'cilh=off'; return 0; }
  s=$(head -c 64 "$d/outcome" 2>/dev/null) || s=""
  [ -n "$s" ] || { printf 'cilh=raw.no-log'; return 0; }
  printf 'cilh=%s' "$s"
}
