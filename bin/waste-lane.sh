#!/bin/bash
# bin/waste-lane.sh [--date YYYY-MM-DD] [--csv <file>] [--out-dir <dir>] [--dry-run]
#
# The daily waste lane (BH-10462). A hub lane with no model call. Once a day it
# reads state/cost/fleet-cost.csv (and the claude transcripts on this box, for
# the patterns that need them), prices six waste patterns per project and per
# stage, and writes state/waste/<date>.json. bin/waste_lane.py holds the rules;
# bin/dora_waste.py adds at most 3 lines from the file to the DORA digest.
#
#   --date     the UTC day to price (default: yesterday)
#   --csv      the cost rows (default: $H/state/cost/fleet-cost.csv)
#   --out-dir  where <date>.json goes (default: $H/state/waste)
#   --dry-run  print the JSON and the files retention would delete; write,
#              delete and log nothing
#
# Exit: 0 written (or switched off, or dry run); 1 the source is unreadable
# (no file written, one log line, at most one alert line per priced day);
# 2 usage.
#
# Knobs (env first, then the settings row lane.waste-lane.<knob lowercased>,
# then the default; the registry row is catalog/lanes.d/waste-lane.json):
#   WASTE_REPEAT_WINDOW_S=3600 WASTE_TOOL_RESULT_MAX_KB=40 WASTE_BYTES_PER_TOKEN=4
#   WASTE_CACHE_TTL_5M_S=300 WASTE_CACHE_TTL_1H_S=3600
#   WASTE_READONLY_TOOLS=Read+Grep+Glob+LS WASTE_TOP_N=3 WASTE_TRANSCRIPT_MAX=2000
#   WASTE_KEEP_DAYS=90 WASTE_DIGEST_LINES=3
# With no operator row the env, then the default, decides. A non-number for a numeric knob logs one line and uses the default.
# Seams (not settable): WASTE_PRICES_FILE (catalog/model-prices.json),
# WASTE_HOST (the host name in an n/a line), CLAUDE_CONFIG_DIR.
#
# Off: flags/lane-off-waste-lane or flags/all-off (or a pause row), read by
# lane_gate_or_exit (bin/lib/lane-gate.sh) before any CSV or transcript.
# Retention: after a good write, state/waste/<YYYY-MM-DD>.json files more than
# WASTE_KEEP_DAYS days before the priced day are deleted.
# Cron: cron/lanes/371-waste-lane.cron (05:05Z, after the 04:45Z full rollup).
# Note: docs/notes/2026-11-27-BH-10462-waste-lane.md.
set -uo pipefail
H="${HARNESS:-/root/harness}"
SELF="$(cd "$(dirname "$0")" && pwd)"
export PYTHONDONTWRITEBYTECODE=1

DAY=""; CSV=""; OUT=""; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --date) DAY="${2:-}"; shift 2 ;;
    --csv) CSV="${2:-}"; shift 2 ;;
    --out-dir) OUT="${2:-}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    *) echo "waste-lane: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

[ -n "$DAY" ] || DAY=$(date -u -d yesterday +%F)
case "$DAY" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
  *) echo "waste-lane: --date '$DAY' is not YYYY-MM-DD" >&2; exit 2 ;; esac
date -u -d "$DAY" +%F >/dev/null 2>&1 || { echo "waste-lane: --date '$DAY' is not a date" >&2; exit 2; }
CSV="${CSV:-$H/state/cost/fleet-cost.csv}"
OUT="${OUT:-$H/state/waste}"
LOG="$H/logs/waste-lane.log"
# The fleet-standard STAMP and say (bin/lib/std/log.sh); the lane defines no
# log/say/STAMP/die of its own (estate-limits helper-def, BH-10657).
# shellcheck source=bin/lib/std/log.sh
. "$SELF/lib/std/log.sh" 2>/dev/null || exit 1
# wl_note <msg...> — one lane line through the std say; on stderr in --dry-run.
wl_note() { [ "$DRY" = 1 ] && { echo "$*" >&2; return 0; }; mkdir -p "$H/logs" && say "[waste-lane] $*"; }

# ── gate and knobs ───────────────────────────────────────────────────────────
# The box env first, then the lane gate: lane_gate_or_exit exits 0 when
# flags/all-off or flags/lane-off-waste-lane (or a pause row) is set, before
# any CSV or transcript is read; lane_env_apply then exports each operator row
# lane.waste-lane.<knob lowercased> over the env (BH-1511).
. "$SELF/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-$H}/env"; }
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
[ -r "$HENV/global.env" ] && { set -a; . "$HENV/global.env" 2>/dev/null; set +a; }
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || . "$SELF/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit waste-lane
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    waste-lane
# knob <NAME> <default>: a numeric knob; a non-number is one log line and the default.
knob() {
  local v="${!1:-$2}"
  case "$v" in ''|*[!0-9]*) wl_note "$1='$v' is not a number — using $2"; v="$2" ;; esac
  export "$1=$v"
}
knob WASTE_REPEAT_WINDOW_S 3600     # row lane.waste-lane.waste_repeat_window_s
knob WASTE_TOOL_RESULT_MAX_KB 40    # row lane.waste-lane.waste_tool_result_max_kb
knob WASTE_BYTES_PER_TOKEN 4        # row lane.waste-lane.waste_bytes_per_token
knob WASTE_CACHE_TTL_5M_S 300       # row lane.waste-lane.waste_cache_ttl_5m_s
knob WASTE_CACHE_TTL_1H_S 3600      # row lane.waste-lane.waste_cache_ttl_1h_s
knob WASTE_TOP_N 3                  # row lane.waste-lane.waste_top_n
knob WASTE_TRANSCRIPT_MAX 2000      # row lane.waste-lane.waste_transcript_max
knob WASTE_KEEP_DAYS 90             # row lane.waste-lane.waste_keep_days
knob WASTE_DIGEST_LINES 3           # row lane.waste-lane.waste_digest_lines
export WASTE_READONLY_TOOLS="${WASTE_READONLY_TOOLS:-Read+Grep+Glob+LS}"  # row lane.waste-lane.waste_readonly_tools

# ── price ────────────────────────────────────────────────────────────────────
PRICES="${WASTE_PRICES_FILE:-$SELF/../catalog/model-prices.json}"
if [ "$DRY" = 1 ]; then TMP=$(mktemp); else mkdir -p "$OUT" 2>/dev/null; TMP="$OUT/$DAY.json.tmp"; fi
ERRF=$(mktemp)
trap 'rm -f "$ERRF"; [ "$DRY" = 1 ] && rm -f "$TMP"' EXIT
python3 "$SELF/waste_lane.py" --csv "$CSV" --date "$DAY" --prices "$PRICES" \
  ${WASTE_HOST:+--host "$WASTE_HOST"} > "$TMP" 2> "$ERRF"
RC=$?
if [ "$RC" -eq 0 ] && ! jq -e '.status == "ok"' "$TMP" >/dev/null 2>&1; then
  echo "the pricing core printed no JSON document" >> "$ERRF"; RC=1
fi
if [ "$RC" -ne 0 ]; then
  [ "$DRY" = 1 ] || rm -f "$TMP"
  WHY=$(grep -v '^$' "$ERRF" | tail -1 | tr '\n' ' ')
  wl_note "$DAY: source unreadable: ${WHY:-the pricing core exited $RC}"
  if [ "$DRY" != 1 ]; then
    # The throttle marker lives beside the files it is about; retention drops it.
    MARK="$OUT/.alerted-$DAY"
    if [ ! -e "$MARK" ]; then
      touch "$MARK"
      HARNESS="$H" "$SELF/alert-line.sh" --id waste-lane-source \
        "[waste-lane] waste lane source unreadable for $DAY: ${WHY:-rc $RC}. No state/waste/$DAY.json written. Check $CSV (bin/cost-rollup.sh writes it at 04:45Z), then re-run: $SELF/waste-lane.sh --date $DAY" \
        >/dev/null 2>&1 || true
    fi
  fi
  exit 1
fi

# ── retention: by the date in the file name, never the file just priced ──────
CUT=$(date -u -d "$DAY - $WASTE_KEEP_DAYS days" +%F)
DEL=()
for f in "$OUT"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].json; do
  [ -e "$f" ] || continue
  d=$(basename "$f" .json)
  [ "$d" = "$DAY" ] && continue
  [[ "$d" < "$CUT" ]] && DEL+=("$f")
done
for f in "$OUT"/.alerted-[0-9]*; do
  [ -e "$f" ] || continue
  d="${f##*/.alerted-}"
  [[ "$d" < "$CUT" ]] && DEL+=("$f")
done

if [ "$DRY" = 1 ]; then
  cat "$TMP"
  for f in "${DEL[@]}"; do echo "would delete $f"; done
  echo "would write $OUT/$DAY.json"
  exit 0
fi
mv -f "$TMP" "$OUT/$DAY.json" || { wl_note "$DAY: cannot write $OUT/$DAY.json"; exit 1; }
N=0
for f in "${DEL[@]}"; do rm -f "$f" && N=$((N+1)); done
SUM=$(jq -r '[.source.rows_read, .source.transcripts_read] as [$r, $t]
  | "rows_read=\($r) transcripts_read=\($t) "
    + ([.patterns | to_entries[] | "\(.key)=\(if .value.usd == null then "n/a" else ((.value.usd * 100 | round) as $c | "\($c / 100 | floor).\(($c % 100) | tostring | if length < 2 then "0" + . else . end)") end)"] | join(" "))' \
  "$OUT/$DAY.json" 2>/dev/null)
wl_note "$DAY: ${SUM:-written} deleted=$N"
exit 0
