#!/bin/bash
# alert-flush.sh — the quarantine dead-man valve. Cron */15 on EVERY box.
# Any fleet_alert still sitting in state/alert-quarantine.jsonl after 45 minutes
# means the hub triage lane did not handle it (hub down, its seat down, ssh
# broken). Force-escalate it through the original console path, marked
# [UNTRIAGED 45m] so the reader knows it arrived raw. Quarantine must never be
# able to silence a real fire.
#
# With flags/alerts-db on (BH-1070) the same valve also drains the worker's
# expired CLAIMS — rows a triage lane took and never finished, re-offered after
# their lease — and marks a row `new` only after the console took the beat. The
# flag off, or any failure of the claim, and this is byte for byte the file
# valve it has always been.
#
# THE RE-MARK PASS (BH-2366). With the claim working the hub no longer ssh-grabs
# this box's queue, so an entry whose quarantine mark missed in beat.sh (worker
# blip) is seen by nobody but the 45m valve below. After the TTL pass, each KEPT
# entry with no "dbrow":true is marked `quarantined` again, and stamped only on
# rc 0 — the same network-outside-lock, rewrite-under-flock order as beat.sh.
# Any other rc leaves the entry as it was, on the dead-man path; an outage (rc 1)
# ends the pass for this run. An overdue retraction ("resolved":true) is dropped,
# not sent raw, while the claim works: its row is already closed and nobody else
# collects it any more.
set -uo pipefail
H="${HARNESS:-/root/harness}"
. "${HARNESS:-/root/harness}/bin/lib/env-path.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir "$H")
Q="$H/state/alert-quarantine.jsonl"
set -a; . $HENV/global.env 2>/dev/null; set +a
# shellcheck source=bin/lib/curl-auth.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/curl-auth.sh" 2>/dev/null || true   # curl_auth: the bearer never on argv (BH-11971)

# >>> lane gate (BH-1165) — one off-switch and one source of numbers for this
# lane. lane_gate_or_exit exits 0 when flags/all-off, flags/lane-off-alert-flush
# (or a pause_flags row driving either) is set; lane_env_apply then puts this
# lane's settings rows into the environment its own ${KNOB:-default} reads use.
# Both fail OPEN: an unreachable worker leaves the lane exactly as it is today.
# Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off alert-flush.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit alert-flush
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    alert-flush

# Before any DB call: with no console to deliver to, nothing here could escalate
# anything, and a claim taken now would only park rows under this box's lease
# for nothing.
[ -n "${CONSOLE_URL:-}" ] && [ -n "${HARNESS_SECRET:-}" ] || exit 0

# ── THE SECOND SOURCE (BH-1070) ─────────────────────────────────────────────
# With flags/alerts-db on, the valve's input is the worker's own expired claims
# as well as this box's file: alerts the triage lane claimed and never finished
# are re-offered here after their lease, on any box. DB_OK gates EVERYTHING
# below — a claim that failed (worker down rc 1, route absent rc 2) leaves the
# file path in charge of every entry, exactly as today.
DB_OK=0; ROWS=""
# shellcheck source=bin/lib/alert-state.sh
. "$H/bin/lib/alert-state.sh" 2>/dev/null || true
if command -v alerts_db_on >/dev/null 2>&1 && alerts_db_on; then
  ROWS=$(alert_flush_claim) && DB_OK=1 || DB_OK=0
fi

if [ "$DB_OK" = 1 ] && [ -n "$ROWS" ]; then
  while IFS= read -r ROW; do
    [ -n "$ROW" ] || continue
    case "$ROW" in '#truncated') continue ;; esac
    RID=$(printf '%s' "$ROW" | cut -f1)
    RPROJ=$(printf '%s' "$ROW" | cut -f4)
    RSEV=$(printf '%s' "$ROW" | cut -f12)
    RLINE=$(printf '%s' "$ROW" | cut -f13-)   # line is LAST: an embedded tab stays with it
    [ -n "$RID" ] || continue
    ESC=$(jq -nc --arg p "${RPROJ:-}" --arg id "$RID" --arg s "${RSEV:-critical}" \
      --arg l "[UNTRIAGED 45m] $RLINE" \
      '{kind:"fleet_alert",project:(if $p == "" then "fleet" else $p end),triaged:true,
        akey:("orclane:" + $id),alertid:$id,severity:$s,line:$l}' 2>/dev/null) || continue
    CODE=$(curl_auth "$HARNESS_SECRET" -s --max-time 15 -o /dev/null -w '%{http_code}' -X POST \
      -H 'Content-Type: application/json' \
      -d "$ESC" "$CONSOLE_URL/api/beat" 2>/dev/null)
    # DELIVERED, THEN RECORDED — never the other way round. A non-2xx leaves
    # the claim untouched, so the worker re-offers the row after the lease
    # instead of this box swearing it delivered something it did not.
    case "$CODE" in 2??) alert_state_set "$RID" new flush >/dev/null 2>&1 || true ;; esac
  done <<< "$ROWS"
fi

# ── THE FILE PASS (BH-10659) ────────────────────────────────────────────────
# An overdue entry leaves the queue ONLY after its post returned curl rc 0 AND an
# HTTP 2xx. A failed post keeps the entry, with flush_attempts, flush_last and
# flush_key stored in its payload (TS is kept, so it stays on the dead-man path).
# The next attempt waits delay(attempts); the MAX-th failure moves the entry to
# state/alert-flush-dead/entries.jsonl and dl_check writes ONE ALERTS line per run
# of that condition. Order: snapshot under $Q.lock, classify and post OUTSIDE
# it (beat.sh blocks on that lock), then ONE rewrite of the CURRENT queue under
# it, temp file + rename. A line beat.sh stamped or the hub drained meanwhile
# matches no action and gets no write: a repost next run, never a loss.
# Knobs (catalog/lanes.d/alert-flush.json, settings rows lane.alert-flush.<env
# lowercased>, applied by lane_env_apply above); each literal is the fallback.
# A value that is not a positive integer falls back to the default.
af_knob() { case "${2:-}" in ''|*[!0-9]*|0) echo "$1" ;; *) echo "$2" ;; esac; }
ALERT_FLUSH_MAX_ATTEMPTS=$(af_knob 5 "${ALERT_FLUSH_MAX_ATTEMPTS:-}")   # knob ALERT_FLUSH_MAX_ATTEMPTS
ALERT_FLUSH_BACKOFF_1_S=$(af_knob 60 "${ALERT_FLUSH_BACKOFF_1_S:-}")    # knob ALERT_FLUSH_BACKOFF_1_S
ALERT_FLUSH_BACKOFF_2_S=$(af_knob 300 "${ALERT_FLUSH_BACKOFF_2_S:-}")   # knob ALERT_FLUSH_BACKOFF_2_S
ALERT_FLUSH_BACKOFF_3_S=$(af_knob 900 "${ALERT_FLUSH_BACKOFF_3_S:-}")   # knob ALERT_FLUSH_BACKOFF_3_S
DLD="$H/state/alert-flush-dead"; DLF="$DLD/entries.jsonl"; DLM="$DLD/alerted"

# One ALERTS line when the dead-letter file turns non-empty; the marker holds
# the count it was written with. The file emptied by an operator ends the run
# of the condition (marker removed), so the next dead entry alerts again.
dl_check() {
  if [ -s "$DLF" ]; then
    [ -e "$DLM" ] && return 0
    [ -x "$H/bin/alert-line.sh" ] || return 0
    local n; n=$(grep -c . "$DLF" 2>/dev/null); n=${n:-0}
    "$H/bin/alert-line.sh" --id alert-flush-dead-letter \
      "alert-flush: $n alert(s) failed $ALERT_FLUSH_MAX_ATTEMPTS posts to the console and are in state/alert-flush-dead/entries.jsonl. Read them, then empty the file." \
      8>&- >/dev/null 2>&1
    printf '%s\n' "$n" > "$DLM" 2>/dev/null || true
  elif [ -e "$DLM" ]; then
    rm -f "$DLM"
  fi
}
af_delay() { # af_delay <attempts>
  case "$1" in 1) echo "$ALERT_FLUSH_BACKOFF_1_S" ;; 2) echo "$ALERT_FLUSH_BACKOFF_2_S" ;;
               *) echo "$ALERT_FLUSH_BACKOFF_3_S" ;; esac
}

dl_check
[ -s "$Q" ] || exit 0
# Run lock: a second run at the same time does no file pass (dedupe, not a queue).
mkdir -p "$H/locks" 2>/dev/null
exec 8>"$H/locks/alert-flush.lock" || exit 0
flock -n 8 || exit 0
NOW=$(date -u +%s)
CUTOFF=$((NOW - 2700))
KEEP=$(mktemp); SNAP=$(mktemp)
( exec 7>"$Q.lock"; flock 7; cat "$Q" > "$SNAP" )
declare -A ACT=() NEWL=()
NP=0; NOK=0; NFAIL=0; NDEAD=0
while IFS= read -r LINE || [ -n "$LINE" ]; do
  [ -n "$LINE" ] || continue
  case "$LINE" in *$'\t'*) TS="${LINE%%$'\t'*}"; PAYLOAD="${LINE#*$'\t'}" ;; *) TS="$LINE"; PAYLOAD="" ;; esac
  # A line with no payload was always dropped by this pass.
  [ -n "$PAYLOAD" ] || { ACT["$LINE"]=drop; continue; }
  if [ "${TS:-0}" -le "$CUTOFF" ] 2>/dev/null; then
    # A "dbrow":true entry is one beat.sh confirmed into the table, so the
    # claim pass above is what escalates it — sending it from here too would
    # page the same condition twice. Only when the claim SUCCEEDED, though:
    # with DB_OK=0 nothing read the table this run and the file is again the
    # only witness.
    if [ "$DB_OK" = 1 ] \
       && [ "$(jq -r '.dbrow // false' <<<"$PAYLOAD" 2>/dev/null)" = "true" ]; then
      ACT["$LINE"]=drop; continue
    fi
    # A retraction ("resolved":true, lane-alert.sh --resolve) is never an
    # alert: its emitter already closed the row (alert_state_resolve), and
    # beat.sh never stamps one, so with the hub no longer ssh-grabbing this
    # box (BH-2366) sending it raw would page a condition that is over. Same
    # DB_OK rule: with the claim failed, the file is the only witness again.
    if [ "$DB_OK" = 1 ] \
       && [ "$(jq -r '.resolved // false' <<<"$PAYLOAD" 2>/dev/null)" = "true" ]; then
      ACT["$LINE"]=drop; continue
    fi
    ST=$(jq -r '[(.flush_attempts // 0), (.flush_last // 0), (.flush_key // "")] | @tsv' <<<"$PAYLOAD" 2>/dev/null) && JSON=1 || JSON=0
    A=0; L=0; K=""
    [ "$JSON" = 1 ] && IFS=$'\t' read -r A L K <<<"$ST"
    case "$A" in ''|*[!0-9]*) A=0 ;; esac
    case "$L" in ''|*[!0-9]*) L=0 ;; esac
    if [ "$A" -gt 0 ] && [ $((NOW - L)) -lt "$(af_delay "$A")" ]; then
      continue                                   # inside its backoff: not due
    fi
    if [ "$JSON" = 1 ]; then
      [ -n "$K" ] || K=$(printf '%s' "$LINE" | sha256sum | cut -c1-64)
      ESC=$(jq -c --arg k "$K" 'del(.flush_attempts, .flush_last) | .triaged = true
        | .line = "[UNTRIAGED 45m] " + (.line // "") | .flush_key = $k' <<<"$PAYLOAD" 2>/dev/null) || ESC="$PAYLOAD"
    else
      ESC="$PAYLOAD"
    fi
    NP=$((NP+1))
    # The bearer goes through fd 3, never argv (ps shows argv to every user).
    CODE=$(curl -s --max-time 15 -o /dev/null -w '%{http_code}' -X POST \
      -H @/dev/fd/3 -H 'Content-Type: application/json' \
      -d "$ESC" "$CONSOLE_URL/api/beat" 2>/dev/null 8>&- \
      3<<<"Authorization: Bearer $HARNESS_SECRET"); CRC=$?
    case "$CRC:$CODE" in
      0:2[0-9][0-9]) ACT["$LINE"]=drop; NOK=$((NOK+1)); continue ;;
    esac
    NFAIL=$((NFAIL+1))
    A=$((A+1))
    if [ "$JSON" = 1 ]; then
      NP2=$(jq -c --argjson a "$A" --argjson t "$NOW" --arg k "$K" \
        '.flush_attempts = $a | .flush_last = $t | .flush_key = $k' <<<"$PAYLOAD" 2>/dev/null) \
        || { ACT["$LINE"]=dead; NEWL["$LINE"]="$LINE"; continue; }
      NEWL["$LINE"]="$TS"$'\t'"$NP2"
      if [ "$A" -ge "$ALERT_FLUSH_MAX_ATTEMPTS" ]; then ACT["$LINE"]=dead; else ACT["$LINE"]=set; fi
    else
      # No JSON, no place for a counter: the first failure is the last.
      ACT["$LINE"]=dead; NEWL["$LINE"]="$LINE"
    fi
  else
    printf '%s\n' "$LINE" >> "$KEEP"
  fi
done < "$SNAP"

if [ "${#ACT[@]}" -gt 0 ]; then
  # Under the queue lock: dead-letter append FIRST (deduped on flush_key, or on
  # the exact line for a raw payload), then the queue rewrite. A failed rewrite
  # leaves $Q byte for byte as it was; the next run retries, and the dedupe
  # keeps the dead-letter at one line per alert.
  ( exec 7>"$Q.lock"; flock 7
    TMPQ=$(mktemp "$Q.XXXXXX") || exit 1
    DEADS=()
    while IFS= read -r LINE || [ -n "$LINE" ]; do
      [ -n "$LINE" ] || continue
      case "${ACT["$LINE"]-}" in
        drop) ;;
        set)  printf '%s\n' "${NEWL["$LINE"]}" ;;
        dead) DEADS+=("${NEWL["$LINE"]}") ;;
        *)    printf '%s\n' "$LINE" ;;
      esac
    done < "$Q" > "$TMPQ" || { rm -f "$TMPQ"; exit 1; }
    if [ "${#DEADS[@]}" -gt 0 ]; then
      mkdir -p "$DLD" || { rm -f "$TMPQ"; exit 1; }
      for DL in "${DEADS[@]}"; do
        DK=$(cut -f2- <<<"$DL" | jq -r '.flush_key // ""' 2>/dev/null) || DK=""
        if [ -n "$DK" ]; then
          grep -qF -- "\"flush_key\":\"$DK\"" "$DLF" 2>/dev/null && continue
        else
          grep -qxF -- "$DL" "$DLF" 2>/dev/null && continue
        fi
        printf '%s\n' "$DL" >> "$DLF" || { rm -f "$TMPQ"; exit 1; }
        NDEAD=$((NDEAD+1))
      done
    fi
    mv -f "$TMPQ" "$Q" 2>/dev/null || { rm -f "$TMPQ"; exit 1; }
  ) 2>/dev/null || echo "alert-flush: queue rewrite failed; the queue is unchanged and the next run retries"
  dl_check
fi
[ "$NP" -gt 0 ] && echo "alert-flush: posted $NP overdue entr(ies): $NOK delivered, $NFAIL failed"

# >>> re-mark (BH-2366) — KEEP entries only: an overdue unmarked entry was just
# escalated above and a late stamp must never pull it off that path. DB_OK=1
# means the flush claim answered this run; with it 0 the worker is presumed
# down and no request is made.
if [ "$DB_OK" = 1 ] && [ -s "$KEEP" ]; then
  RN=0; RS=0; RRC=0
  while IFS=$'\t' read -r TS PAYLOAD; do
    [ -n "${PAYLOAD:-}" ] || continue
    # beat.sh never marks a retraction, and a stamped entry is already the table's.
    grep -q -F -e '"dbrow":true' -e '"resolved":true' <<<"$PAYLOAD" && continue
    RID=$(jq -r '.alertid // ""' <<<"$PAYLOAD" 2>/dev/null)
    if [ -z "$RID" ]; then
      [ -z "$(jq -r '.alertstate // ""' <<<"$PAYLOAD" 2>/dev/null)" ] || continue
      RID=$(alert_state_key "$(jq -r '.line // ""' <<<"$PAYLOAD" 2>/dev/null)" 2>/dev/null)
    fi
    [ -n "$RID" ] || continue
    RN=$((RN+1))
    RRC=0; alert_state_set "$RID" quarantined flush >/dev/null 2>&1 || RRC=$?
    if [ "$RRC" -eq 0 ]; then
      QNEW=$(jq -c '.dbrow=true' <<<"$PAYLOAD" 2>/dev/null) || QNEW=""
      [ -n "$QNEW" ] || continue
      # Counted only when the line was found AND the rewrite landed: a line
      # drained meanwhile (awk exits 3) or a failed mv is not "stamped".
      ( exec 7>"$Q.lock"; flock 7
        # Through the ENVIRONMENT, never -v (it unescapes backslashes in JSON).
        QT="$TS" QP="$PAYLOAD" QN="$QNEW" awk '
          BEGIN { target = ENVIRON["QT"] "\t" ENVIRON["QP"]
                  stamped = ENVIRON["QT"] "\t" ENVIRON["QN"] }
          { line[NR] = $0; if ($0 == target) last = NR }
          END { if (!last) exit 3
                for (i = 1; i <= NR; i++) print (i == last ? stamped : line[i]) }
        ' "$Q" > "$Q.tmp" 2>/dev/null && mv -f "$Q.tmp" "$Q" 2>/dev/null \
          || { rm -f "$Q.tmp"; exit 1; }
      ) 2>/dev/null && RS=$((RS+1))
    elif [ "$RRC" -eq 1 ]; then
      break
    fi
  done < "$KEEP"
  [ "$RN" -gt 0 ] && command -v as_log >/dev/null 2>&1 \
    && as_log "flush remark: $RS stamped, $((RN-RS)) left unmarked (last rc=$RRC)"
fi
# <<< re-mark

rm -f "$KEEP" "$SNAP"
exit 0
