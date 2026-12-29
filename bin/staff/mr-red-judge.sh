#!/bin/bash
# bin/staff/mr-red-judge.sh — Mr Red's outcome judge (BH-9543, BH-9532.4 of
# #9532). bin/staff/mr-red.sh tick sources it and calls mrr_judge_tick once at
# the end of a tick (step 10), with MRR_INCOMPLETE set to the unread sources
# (- for none) and $WORK/items holding this tick's items. Functions only: it
# runs nothing on source, never exits, prints nothing to stdout, and returns 0.
# Outside a tick (no $H, no jobs client) it does nothing.
#
# EVERY TICK
#   SLOTS     GET /api/main-red once: one line per live freeze. With
#             MRR_INCOMPLETE=-, one line per item whose class is in
#             staff.mr-red.red_classes; else one `unread` line. A failed
#             main-red read is one `unread` line too. The lines go to
#             state/mr-red/red-minutes/<UTC day>.tsv:
#             <slot>\t<repo|->\t<main|pr|unread>\t<key>, slot = now /
#             (red_sample_min x 60). Files older than 2 days are deleted.
#   CLEARED   (items > 0, or the hour window is due) GET
#             /api/mr-red/actions?state=cleared, at most judge_page_max pages.
#   RETURN    an item with the fingerprint of a cleared row (returned_at null,
#             created before the item): that row is PATCHed returned, with
#             returned_at and charged_minutes + return_charge_factor x its red
#             minutes (verified_green_at - created_at).
#   LOOSENED  (only if an item names a failing test) the rows of the
#             test_edit_levers levers back loosened_window_days: a row whose
#             evidence.test_changes[] has loosened=true on a file that a LATER
#             item names as failing, and no evidence.lesson yet, is charged
#             its red minutes (since its repo's live main-red, at least
#             red_sample_min) and gets evidence.lesson state pending (record
#             before act). Then bin/lesson-propose.sh is launched once,
#             detached, and the pending/failed lessons become launched (or
#             failed when the launch did not start).
# ONCE PER judge_every_min (state/mr-red/judge-last)
#   CLEARED_AT  a cleared row green for green_hours (green_since, else
#             verified_green_at), not returned, with no live freeze on its
#             repo whose job or workflow is its red_check: PATCH cleared_at.
#   METRIC    red_minutes through staff_metric_post: the UTC day so far,
#             fleet total, per repo in detail. A tick that wrote an `unread`
#             line posts nothing (unread is never 0). The previous day's
#             final sample is posted once (<day>.final marker).
#   SPEND     GET /api/metrics/llm-spend?lane=staff-mr-red for the UTC day (the
#             lane that lever 3's agent call writes, BH-9541). Over
#             spend_tripwire_usd_day: one judge-spend row per day (the dedupe
#             store), one warn beat, the row done or failed. Never a stop.
# One log line: judge slots= returns= loosened= lesson= hourly= cleared_read=
# cleared_at= red_minutes= spend= spend_warn=.
#
# Knobs (each fallback is the seed of
# worker/jobs/schema.d/202611111411-bh-9532-4-mr-red-judge.sql): see the
# staff_knob / mrr_setting lines in mrr_judge_tick.
# Test seams, honored only with HARNESS_TEST_SANDBOX=1: MRR_NOW (epoch),
# MRR_BEAT_CMD, MRR_LESSON_CMD.
# Note: docs/notes/2026-11-28-BH-9543-mr-red-judge.md.
# owner: BH-9532.4

# _mrj_log <text> — the tick's log, when there is one.
_mrj_log() { if declare -F log >/dev/null; then log "$*"; fi; }

# _mrj_iso <epoch> — the UTC time the routes take (no fraction).
_mrj_iso() { date -u -d "@$1" +%FT%TZ; }

# _mrj_pages <query> <stop-before-iso|-> <out> — GET /api/mr-red/actions?<query>
# &limit=100, following next_cursor at most $PAGES pages, or until the page's
# last row is older than <stop-before-iso>. The rows, one JSON array, to <out>.
# rc 1 = a page failed (nothing usable).
_mrj_pages() {
  local q="$1" stop="$2" out="$3" n=0 cur="" body
  : > "$JW/pages"
  while [ "$n" -lt "$PAGES" ]; do
    n=$((n + 1))
    body=$(mrr_actions_get "$q&limit=100${cur:+&cursor=$cur}" 9>&-) || return 1
    jq -e '.actions | type == "array"' <<<"$body" >/dev/null 2>&1 || return 1
    jq -c '.actions[]' <<<"$body" >> "$JW/pages"
    cur=$(jq -r '.next_cursor // empty' <<<"$body")
    [ -n "$cur" ] || break
    if [ "$stop" != - ] && [[ "$(jq -r '.actions[-1].created_at // ""' <<<"$body")" < "$stop" ]]; then break; fi
  done
  jq -s -c . "$JW/pages" > "$out"
}

# _mrj_patch <key> <json> — PATCH one row; rc 0 on a 2xx.
_mrj_patch() { mrr_action_patch "$1" "$2" > "$JW/patch.out" 9>&-; }

# _mrj_minutes <tsv> <sample> — the red minutes of one day file: distinct
# (slot, repo, kind, key) x sample, per repo. Prints `<total> <detail>` where
# detail is `<repo>=<m>,... unread_ticks=<n>`.
_mrj_minutes() {
  awk -F'\t' -v s="$2" '
    $3 == "unread" { if (!(($1) in u)) { u[$1] = 1; un++ } next }
    NF >= 4 { k = $1 FS $2 FS $3 FS $4; if (!(k in seen)) { seen[k] = 1; m[$2] += s; t += s } }
    END {
      d = ""; n = 0
      for (r in m) { n++; d = d (d == "" ? "" : ",") r "=" m[r] }
      printf "%d %s unread_ticks=%d\n", t, (d == "" ? "none" : d), un
    }' "$1"
}

# _mrj_post_metric <day> <file> <extra> — one red_minutes sample for <day>
# from <file>; rc of staff_metric_post. Sets MRJ_VALUE.
_mrj_post_metric() {
  local day="$1" f="$2" extra="$3" got total detail
  got=$(_mrj_minutes "$f" "$SAMPLE")
  total=${got%% *}; detail=${got#* }
  # Repos sorted, so two samples of one day read the same way.
  detail="$(tr ',' '\n' <<<"${detail% unread_ticks=*}" | LC_ALL=C sort | paste -sd, -) unread_ticks=${detail##*unread_ticks=}"
  detail="day=$day${extra:+ $extra} $detail"
  if [ "${#detail}" -gt 2000 ]; then
    # A request-shape bound: the route's detail cap is 2,000 characters.
    local cut="${detail:0:1960}"
    detail="${cut%,*} +$(( $(tr -cd , <<<"${detail:${#cut}}" | wc -c) + 1 )) more"
  fi
  jq -nc --arg m "$METRIC" --argjson v "$total" --arg d "$detail" \
    '{agent: "mr-red", metric: $m, value: $v, detail: $d}' > "$JW/metric.json"
  MRJ_VALUE=$total
  staff_metric_post "$JW/metric.json" > "$JW/metric.out" 9>&-
}

mrr_judge_tick() {
  [ -n "${H:-}" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local fn
  for fn in _jobs_req staff_knob staff_metric_post mrr_setting mrr_actions_get mrr_action_patch mrr_action_post; do
    declare -F "$fn" >/dev/null || { _mrj_log "judge not-configured (no $fn)"; return 0; }
  done
  local JW NOW NOWISO DAY SD ITEMS SAMPLE GREENH FACTOR WINDOW EVERY PAGES CLASSES LEVERS CAP METRIC
  JW=$(mktemp -d "${TMPDIR:-/tmp}/mr-red-judge.XXXXXX") || { _mrj_log "judge worker-failed (mktemp)"; return 0; }
  NOW=$(date -u +%s)
  if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [[ ${MRR_NOW:-} =~ ^[0-9]+$ ]]; then NOW=$MRR_NOW; fi
  NOWISO=$(_mrj_iso "$NOW"); DAY=${NOWISO:0:10}
  SD="$H/state/mr-red"
  ITEMS="${WORK:-$JW}/items"; [ -f "$ITEMS" ] || : > "$ITEMS"
  SAMPLE=$(staff_knob mr-red red_sample_min 5)        # fallback 5; row staff.mr-red.red_sample_min
  GREENH=$(staff_knob mr-red green_hours 24)          # fallback 24; row staff.mr-red.green_hours
  FACTOR=$(staff_knob mr-red return_charge_factor 2)  # fallback 2; row staff.mr-red.return_charge_factor
  WINDOW=$(staff_knob mr-red loosened_window_days 30) # fallback 30; row staff.mr-red.loosened_window_days
  EVERY=$(staff_knob mr-red judge_every_min 60)       # fallback 60; row staff.mr-red.judge_every_min
  PAGES=$(staff_knob mr-red judge_page_max 10)        # fallback 10; row staff.mr-red.judge_page_max
  CLASSES=$(mrr_setting red_classes pr-red,parked,dequeued)  # row staff.mr-red.red_classes
  LEVERS=$(mrr_setting test_edit_levers codefix)             # row staff.mr-red.test_edit_levers
  CAP=$(mrr_setting spend_tripwire_usd_day 50)               # fallback 50; row staff.mr-red.spend_tripwire_usd_day
  [[ $CAP =~ ^[0-9]+(\.[0-9]+)?$ ]] || CAP=50
  METRIC=$(mrr_setting metric red_minutes)                   # row staff.mr-red.metric
  [[ $METRIC =~ ^[a-z][a-z0-9_]{0,63}$ ]] || METRIC=red_minutes
  local N_SLOTS=0 N_RET=0 N_LOOSE=0 LESSON=none HOURLY=0 CREAD=- N_CLEARAT=0 RM=- SPEND=- WARN=0 UNREAD=0 MR_OK=0
  local NITEMS SLOT TSV NEWFILE=""
  NITEMS=$(grep -c . "$ITEMS")
  mkdir -p "$SD/red-minutes" 2>/dev/null

  # ── SLOTS ──────────────────────────────────────────────────────────────────
  SLOT=$((NOW / (SAMPLE * 60)))
  TSV="$SD/red-minutes/$DAY.tsv"
  [ -f "$TSV" ] || NEWFILE="slots_file=new"
  : > "$JW/slots"
  if _jobs_req GET /api/main-red > "$JW/mainred" 9>&- && jq -e '.main_red | type == "array"' "$JW/mainred" >/dev/null 2>&1; then
    MR_OK=1
    jq -r --arg s "$SLOT" '.main_red[] | [$s, (.slug // "-"), "main", .name] | @tsv' "$JW/mainred" >> "$JW/slots"
  else
    printf '%s\t-\tunread\tmain-red\n' "$SLOT" >> "$JW/slots"; UNREAD=1
    echo '{"main_red":[]}' > "$JW/mainred"
  fi
  if [ "${MRR_INCOMPLETE:--}" = - ]; then
    jq -r --arg s "$SLOT" --arg c "$CLASSES" '($c | split(",") | map(gsub("^\\s+|\\s+$"; ""))) as $cl
      | select((.class // "") as $k | $cl | index($k)) | [$s, (.repo // "-"), "pr", (.target // "-")] | @tsv' \
      "$ITEMS" >> "$JW/slots" 2>/dev/null
  else
    printf '%s\t-\tunread\t%s\n' "$SLOT" "$MRR_INCOMPLETE" >> "$JW/slots"; UNREAD=1
  fi
  N_SLOTS=$(grep -c . "$JW/slots")
  cat "$JW/slots" >> "$TSV" 2>/dev/null
  local f d cutoff
  cutoff=$(date -u -d "@$((NOW - 2 * 86400))" +%F)
  for f in "$SD/red-minutes"/*; do
    [ -f "$f" ] || continue
    d=$(basename "$f"); d=${d%%.*}
    [[ $d =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && [[ "$d" < "$cutoff" ]] && rm -f "$f"
  done

  # The hour gate, decided now: the cleared read serves both parts.
  local LAST DUE=0
  LAST=$(cat "$SD/judge-last" 2>/dev/null)
  if ! [[ $LAST =~ ^[0-9]+$ ]] || [ $((NOW - LAST)) -ge $((EVERY * 60)) ]; then DUE=1; fi

  # Each item once, with its time and failing tests (A5).
  jq -c --arg now "$NOWISO" 'select(type == "object") | {repo: (.repo // "-"), target: (.target // "-"),
      fp: (.fingerprint // ""), at: ((.observedAt // "") | if test("^\\d{4}-\\d{2}-\\d{2}T") then .[0:19] + "Z" else $now end),
      tests: ((if (.failing_tests | type) == "array" then .failing_tests
               else [(.checks // [])[] | select(type == "string" and test("/") and test("\\.(sh|js|mjs|ts|py)$"))] end)
              | map(select(type == "string")) | unique)}' "$ITEMS" > "$JW/its" 2>/dev/null

  # ── CLEARED read, RETURN ───────────────────────────────────────────────────
  if [ "$NITEMS" -gt 0 ] || [ "$DUE" = 1 ]; then
    if _mrj_pages "state=cleared" - "$JW/cleared"; then CREAD=ok; else CREAD=failed; fi
  fi
  if [ "$CREAD" = ok ] && [ "$NITEMS" -gt 0 ]; then
    local it fp at row key mins charge
    while IFS= read -r it; do
      fp=$(jq -r .fp <<<"$it"); at=$(jq -r .at <<<"$it")
      [[ $fp =~ ^[0-9a-f]{64}$ ]] || continue
      # The newest cleared row of this fingerprint, created before the item.
      row=$(jq -c --arg fp "$fp" --arg at "$at" '[.[] | select(.fingerprint == $fp and .returned_at == null
            and .state == "cleared" and .created_at < $at)] | max_by(.created_at) // empty' "$JW/cleared")
      [ -n "$row" ] || continue
      key=$(jq -r .action_key <<<"$row")
      mins=$(jq -r '((((.verified_green_at // .created_at) | fromdate) - (.created_at | fromdate)) / 60 | floor) as $m
             | if $m < 1 then 1 else $m end' <<<"$row" 2>/dev/null) || mins=1
      charge=$(( $(jq -r '.charged_minutes // 0' <<<"$row") + FACTOR * mins ))
      if _mrj_patch "$key" "$(jq -nc --arg at "$NOWISO" --argjson c "$charge" --arg t "$(jq -r .target <<<"$it")" \
           --argjson f "$FACTOR" --argjson m "$mins" \
           '{state: "returned", returned_at: $at, charged_minutes: $c,
             evidence_json: {returned: {at: $at, target: $t, factor: $f, minutes: $m}}}')"; then
        N_RET=$((N_RET + 1))
        jq -c --arg k "$key" --arg at "$NOWISO" 'map(if .action_key == $k then .returned_at = $at | .state = "returned" else . end)' \
          "$JW/cleared" > "$JW/c2" && mv "$JW/c2" "$JW/cleared"
      else
        _mrj_log "judge return of ${key:0:12} not patched (HTTP ${JOBS_HTTP:-none})"
      fi
    done < "$JW/its"
  fi

  # ── LOOSENED tests ─────────────────────────────────────────────────────────
  if jq -e -s 'any(.[]; (.tests | length) > 0)' "$JW/its" >/dev/null 2>&1; then
    local l since_iso ok=1 rows m tst cnt
    since_iso=$(_mrj_iso $((NOW - WINDOW * 86400)))
    : > "$JW/edits"
    for l in ${LEVERS//,/ }; do
      [[ $l =~ ^[a-z][a-z0-9_-]{0,39}$ ]] || continue
      if _mrj_pages "lever=$l" "$since_iso" "$JW/lev"; then jq -c '.[]' "$JW/lev" >> "$JW/edits"; else ok=0; fi
    done
    [ "$ok" = 1 ] || _mrj_log "judge loosened read failed for a lever in $LEVERS"
    # A match per row: its first loosened file that a later item names.
    jq -s -c --slurpfile its "$JW/its" --arg since "$since_iso" '
      [.[] | select(.created_at >= $since and (.evidence.lesson == null)) as $r
       | [($r.evidence.test_changes // [])[] | select(type == "object" and .loosened == true and (.file | type) == "string")
          | .file as $f | $its[] | select(.at > $r.created_at and (.tests | index($f))) | {f: $f, it: .}][0]
       | select(. != null) | {row: $r, test: .f, it: .it}]' "$JW/edits" > "$JW/hits" 2>/dev/null || echo '[]' > "$JW/hits"
    cnt=$(jq length "$JW/hits")
    local i=0 hit key charge since r_repo lesson
    : > "$JW/launch"
    while [ "$i" -lt "$cnt" ]; do
      hit=$(jq -c ".[$i]" "$JW/hits"); i=$((i + 1))
      key=$(jq -r .row.action_key <<<"$hit")
      r_repo=$(jq -r .it.repo <<<"$hit")
      since=$(jq -r --arg r "$r_repo" '[.main_red[] | select(.slug == $r and .since != null) | .since] | min // empty' "$JW/mainred")
      m=$SAMPLE
      if [ -n "$since" ]; then
        m=$(( (NOW - $(date -u -d "$since" +%s 2>/dev/null || echo "$NOW")) / 60 ))
        [ "$m" -ge "$SAMPLE" ] || m=$SAMPLE
      fi
      charge=$(( $(jq -r '.row.charged_minutes // 0' <<<"$hit") + m ))
      lesson=$(jq -nc --argjson h "$hit" --argjson m "$m" \
        '{test: $h.test, red_target: $h.it.target, red_fp: $h.it.fp, charged: $m, state: "pending"}')
      # Record before act: the charge and the pending lesson, then the launch.
      if _mrj_patch "$key" "$(jq -nc --argjson c "$charge" --argjson l "$lesson" '{charged_minutes: $c, evidence_json: {lesson: $l}}')"; then
        N_LOOSE=$((N_LOOSE + 1))
        jq -nc --arg k "$key" --argjson l "$lesson" '{key: $k, lesson: $l}' >> "$JW/launch"
      else
        _mrj_log "judge loosened charge of ${key:0:12} not patched (HTTP ${JOBS_HTTP:-none})"
      fi
    done
    # The lessons to launch: charged now (pending), or left pending or failed
    # by an earlier tick (a launched lesson is never launched again).
    jq -c '.evidence.lesson as $l | select(($l | type) == "object" and ($l.state == "pending" or $l.state == "failed"))
           | {key: .action_key, lesson: $l}' "$JW/edits" >> "$JW/launch" 2>/dev/null
    if [ -s "$JW/launch" ]; then
      local cmd="$H/bin/lesson-propose.sh" st=launched ls k
      [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [ -n "${MRR_LESSON_CMD:-}" ] && cmd=$MRR_LESSON_CMD
      # At most one launch per tick; lesson-propose.sh has its own flock -n
      # and its ledger dedupe before its model call.
      if [ -x "$cmd" ] && command -v setsid >/dev/null 2>&1; then
        setsid "$cmd" </dev/null >/dev/null 2>&1 9>&- &
      else
        st=failed; _mrj_log "judge lesson not launched (no executable $cmd)"
      fi
      LESSON=$st
      # The lesson object is sent whole: the PATCH evidence merge is shallow.
      while IFS= read -r ls; do
        k=$(jq -r .key <<<"$ls")
        _mrj_patch "$k" "$(jq -c --arg s "$st" '{evidence_json: {lesson: (.lesson + {state: $s})}}' <<<"$ls")" \
          || _mrj_log "judge lesson state of ${k:0:12} not patched (HTTP ${JOBS_HTTP:-none})"
      done < <(jq -s -c 'unique_by(.key)[]' "$JW/launch")
    fi
  fi

  # ── HOURLY ─────────────────────────────────────────────────────────────────
  if [ "$DUE" = 1 ]; then
    HOURLY=1
    local hourly_ok=1
    # CLEARED_AT
    if [ "$CREAD" = ok ] && [ "$MR_OK" = 1 ]; then
      local gcut key
      gcut=$(_mrj_iso $((NOW - GREENH * 3600)))
      while IFS= read -r key; do
        [ -n "$key" ] || continue
        if _mrj_patch "$key" "$(jq -nc --arg at "$NOWISO" '{cleared_at: $at}')"; then N_CLEARAT=$((N_CLEARAT + 1))
        else _mrj_log "judge cleared_at of ${key:0:12} not patched (HTTP ${JOBS_HTTP:-none})"; fi
      done < <(jq -r --arg g "$gcut" --slurpfile mr "$JW/mainred" '.[]
          | select(.state == "cleared" and .cleared_at == null and .returned_at == null)
          | select(((.green_since // .verified_green_at) // "") as $s | $s != "" and $s <= $g)
          | . as $r | select([$mr[0].main_red[] | select(.slug == $r.repo
              and $r.red_check != null and (.job == $r.red_check or .workflow == $r.red_check))] | length == 0)
          | .action_key' "$JW/cleared")
    else
      hourly_ok=0
    fi
    # METRIC
    if [ "$UNREAD" = 1 ]; then
      RM=unreadable
    else
      local prev MRJ_VALUE=""
      prev=$(date -u -d "$DAY 00:00:00 UTC - 1 day" +%F)
      if [ -f "$SD/red-minutes/$prev.tsv" ] && [ ! -f "$SD/red-minutes/$prev.final" ]; then
        if _mrj_post_metric "$prev" "$SD/red-minutes/$prev.tsv" "final=1"; then
          : > "$SD/red-minutes/$prev.final"
        else
          hourly_ok=0; _mrj_log "judge final red_minutes of $prev not posted (HTTP ${JOBS_HTTP:-none})"
        fi
      fi
      if _mrj_post_metric "$DAY" "$TSV" "$NEWFILE"; then RM=$MRJ_VALUE
      else RM=failed; hourly_ok=0; _mrj_log "judge red_minutes not posted (HTTP ${JOBS_HTTP:-none})"; fi
    fi
    # SPEND
    local sp usd
    if sp=$(_jobs_req GET "/api/metrics/llm-spend?lane=staff-mr-red&since=${DAY}T00:00:00Z&until=${DAY}T23:59:59Z" 9>&-) \
       && usd=$(jq -er '.usd | numbers' <<<"$sp" 2>/dev/null); then
      SPEND=$(printf '%.2f' "$usd")
      if awk -v u="$usd" -v c="$CAP" 'BEGIN { exit !(u > c) }'; then
        # BH-4080: HARNESS_REPO's default lives in the deployment defaults home
        # (bin/lib/deployment.sh), never a literal here. An unset or malformed
        # HARNESS_REPO takes that default.
        local repo="${HARNESS_REPO:-}" body out ex st key bcmd line
        if ! [[ $repo =~ ^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$ ]]; then
          # shellcheck source=bin/lib/deployment.sh
          repo=$(unset HARNESS_REPO; . "${HARNESS_DEPLOYMENT_FILE-${LIBD:-$H/bin}/lib/deployment.sh}" >/dev/null 2>&1; printf '%s' "${HARNESS_REPO:-}")
        fi
        body=$(jq -nc --arg t "spend:$DAY" --arg fp "$(printf 'spend|%s' "$DAY" | sha256sum | cut -d' ' -f1)" \
          --arg r "$repo" --argjson u "$usd" --argjson c "$CAP" \
          '{lever: "judge-spend", target: $t, fingerprint: $fp, repo: $r, project: "cromford",
            target_kind: "spend", approach: "none", state: "started", evidence_json: {usd: $u, cap: $c}}')
        if out=$(mrr_action_post "$body" 9>&-) && jq -e '.ok == true' <<<"$out" >/dev/null 2>&1; then
          ex=$(jq -r .existing <<<"$out"); st=$(jq -r .action.state <<<"$out"); key=$(jq -r .action.action_key <<<"$out")
          if [ "$ex" = false ] || [ "$st" = failed ]; then
            bcmd="$H/bin/beat.sh"
            [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [ -n "${MRR_BEAT_CMD:-}" ] && bcmd=$MRR_BEAT_CMD
            line="Mr Red spent \$$SPEND today, over the \$$CAP tripwire (settings row staff.mr-red.spend_tripwire_usd_day). It keeps acting."
            if [ -x "$bcmd" ] && BEAT_STRICT=1 "$bcmd" "$(jq -nc --arg a "mr-red:spend:$DAY" --arg l "$line" \
                 '{kind: "fleet_alert", project: "cromford", akey: $a, line: $l}')" >/dev/null 2>&1 9>&-; then
              # spend_warn=1 only after the beat rc 0 AND the row PATCHed done.
              # A row left `started` answers existing on the next hour, so no
              # second beat goes out.
              if _mrj_patch "$key" '{"state":"done","evidence_json":{"beat":"sent"}}'; then WARN=1
              else _mrj_log "judge spend row ${key:0:12} not patched to done (spend_row_unpatched)"; fi
            else
              [ -x "$bcmd" ] || _mrj_log "judge spend beat not sent (why=no-beat)"
              _mrj_patch "$key" '{"state":"failed","evidence_json":{"beat":"failed"}}' \
                || _mrj_log "judge spend row ${key:0:12} not patched to failed (spend_row_unpatched)"
            fi
          fi
        else
          _mrj_log "judge spend row not recorded (HTTP ${JOBS_HTTP:-none}); no beat"
        fi
      fi
    else
      SPEND=unreadable; hourly_ok=0
    fi
    if [ "$hourly_ok" = 1 ]; then
      printf '%s\n' "$NOW" > "$SD/judge-last.tmp" 2>/dev/null && mv -f "$SD/judge-last.tmp" "$SD/judge-last" 2>/dev/null
    fi
  fi

  _mrj_log "judge slots=$N_SLOTS returns=$N_RET loosened=$N_LOOSE lesson=$LESSON hourly=$HOURLY cleared_read=$CREAD cleared_at=$N_CLEARAT red_minutes=$RM spend=$SPEND spend_warn=$WARN"
  rm -rf "$JW"
  return 0
}
