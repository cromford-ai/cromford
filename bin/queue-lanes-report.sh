#!/bin/bash
# bin/queue-lanes-report.sh — how many merge-queue lanes would the impact
# partition give, per day, and what batch wall time caps the queue (BH-9424).
#
# usage: queue-lanes-report.sh [--last <N>d] [--top <K>] [--slug <owner/name>]
#                              [--log <file>] [--ledger-log <file>] [--conf <file>]
#   --last <N>d    the window, N >= 1 days back from now   (default 7d)
#   --top <K>      how many serial reasons to list, K >= 1  (default 5)
#   --slug         the repo              (default $HARNESS_REPO, bin/lib/deployment.sh)
#   --log          the conductor log (default $H/logs/merge-conductor.log,
#                  after $H/logs/merge-conductor.log.1 when that is readable)
#   --ledger-log   default $H/logs/ci-batch-ledger.log
#   --conf         default $H/config/mergify/repos/cromford.conf
#                  (batch_size= and max_parallel_checks= are read from it)
# READ-ONLY: it reads these files, writes only a temp dir it removes, and makes
# no network call. NOW (epoch seconds) overrides the clock for tests.
#
# INPUTS. The conductor's lines from bin/lib/queue-partition.sh qp_enqueue_step:
#   PARTITION <slug>#<n>@<head12> lane=<scoped|serial> scopes=<k> reason=<why>
#   PARTITION-SCOPES <slug>#<n>@<head12> <name>,<name>,…   (scoped PRs only)
# and bin/ci-batch-ledger.sh's one line per recorded batch run:
#   batch run=<id> attempt=<n> conclusion=<c> started=<iso> completed=<iso> wall_s=<n|null>
# The day is the line's UTC stamp date. Per day a PR counts once, as its LAST
# decision that day (a re-enqueue on a new head replaces the earlier one).
# A scoped decision with no PARTITION-SCOPES line (logged before BH-9424) joins
# one shared `_unnamed` bucket: lanes are under-counted, never over-counted.
#
# OUTPUT (TSV after one header line):
#   day prs lanes serial_prs serial_share_pct prs_per_lane batches_serial batches_lanes unnamed
#   lanes           = distinct partitions (bin/lib/queue-partition.sh qp_partition)
#                     + 1 when any PR is on the serial lane (all_scopes)
#   serial_share_pct= serial_prs * 100 / prs, rounded
#   prs_per_lane    = p<id>:<n>,… then serial:<n>
#   batches_serial  = ceil(prs / batch_size)            (today's one stream)
#   batches_lanes   = ceil(serial_prs / batch_size) + sum ceil(n_p / batch_size)
#   total           = sums over the window (lanes = lane-days), prs_per_lane `-`
# then `serial reasons (top K):`, one `<count>\t<reason>` per line, most first
# (`serial path (<p>)` counts by <p>, `full: <why>` by <why>), then one line
#   ceiling: batches=<n> median_wall_s=<m> batch_size=<b> max_parallel_checks=<p>
#            median_lanes=<l> serial_prs_per_day=<x> lanes_prs_per_day=<y> no_wall=<z>
# from the last batch line per run id in the window with conclusion success or
# failure and a numeric wall_s: x = floor(86400 / m) * b, y = x * min(l, p).
# No such line: `ceiling: not measured (no batch wall time in <log> for the window)`.
# A median of an even count is the floor of the mean of the middle two.
#
# EXIT: 0 the conductor log was read (any count; an empty window prints
# `no PARTITION decisions for <slug> in the last <N>d`); 2 the conductor log or
# the conf is unreadable, or the conf has no batch_size= / max_parallel_checks=;
# 64 a bad flag.
# Tests: tests/queue-lanes.bh-9424-test.sh
set -uo pipefail
H="${HARNESS:-/root/harness}"
BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"; [ -n "$BIN" ] || BIN="$H/bin"
ME=queue-lanes-report.sh
usage() { sed -n '4,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
die64() { echo "$ME: $*" >&2; usage >&2; exit 64; }

# BH-4080: HARNESS_REPO's default lives in the deployment defaults home.
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$BIN/lib/deployment.sh}" || exit 1
DAYS=7; TOP=5; SLUG="$HARNESS_REPO"; LOGF=""; LEDGER="$H/logs/ci-batch-ledger.log"
CONF="$H/config/mergify/repos/${HARNESS_REPO##*/}.conf"
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --last) [ $# -ge 2 ] || die64 "--last needs <N>d"
            case "$2" in [1-9]d|[1-9][0-9]*d) DAYS="${2%d}" ;; *) die64 "--last '$2' is not <N>d with N >= 1" ;; esac
            case "$DAYS" in *[!0-9]*) die64 "--last '$2' is not <N>d with N >= 1" ;; esac; shift 2 ;;
    --top) [ $# -ge 2 ] || die64 "--top needs <K>"
           case "$2" in [1-9]|[1-9][0-9]*) TOP="$2" ;; *) die64 "--top '$2' is not an integer >= 1" ;; esac
           case "$TOP" in *[!0-9]*) die64 "--top '$2' is not an integer >= 1" ;; esac; shift 2 ;;
    --slug) [ $# -ge 2 ] && [ -n "$2" ] || die64 "--slug needs <owner/name>"; SLUG="$2"; shift 2 ;;
    --log) [ $# -ge 2 ] || die64 "--log needs <file>"; LOGF="$2"; shift 2 ;;
    --ledger-log) [ $# -ge 2 ] || die64 "--ledger-log needs <file>"; LEDGER="$2"; shift 2 ;;
    --conf) [ $# -ge 2 ] || die64 "--conf needs <file>"; CONF="$2"; shift 2 ;;
    *) die64 "unknown argument '$1'" ;;
  esac
done
NOW="${NOW:-$(date +%s)}"
case "$NOW" in ''|*[!0-9]*) die64 "NOW '$NOW' is not epoch seconds" ;; esac

LOGS=()
if [ -n "$LOGF" ]; then
  [ -r "$LOGF" ] && [ -f "$LOGF" ] || { echo "$ME: conductor log $LOGF unreadable"; exit 2; }
  LOGS=("$LOGF")
else
  live="$H/logs/merge-conductor.log"
  [ -r "$live" ] && [ -f "$live" ] || { echo "$ME: conductor log $live unreadable"; exit 2; }
  [ -r "$live.1" ] && [ -f "$live.1" ] && LOGS=("$live.1")
  LOGS+=("$live")
fi
[ -r "$CONF" ] || { echo "$ME: conf $CONF unreadable"; exit 2; }
BS=$(sed -n 's/^batch_size=\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$CONF" | tail -1)
MP=$(sed -n 's/^max_parallel_checks=\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$CONF" | tail -1)
[ -n "$BS" ] && [ "$BS" -ge 1 ] || { echo "$ME: $CONF has no batch_size= line (the report does not guess the queue's batch size)"; exit 2; }
[ -n "$MP" ] && [ "$MP" -ge 1 ] || { echo "$ME: $CONF has no max_parallel_checks= line"; exit 2; }
# shellcheck source=bin/lib/queue-partition.sh
. "$BIN/lib/queue-partition.sh" || { echo "$ME: cannot load $BIN/lib/queue-partition.sh"; exit 2; }

SINCE=$(date -u -d "@$(( NOW - DAYS * 86400 ))" '+%Y-%m-%d %H:%M:%S')
UNTIL=$(date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%S')
TMP=$(mktemp -d "${TMPDIR:-/tmp}/queue-lanes-report.XXXXXX") || { echo "$ME: mktemp failed"; exit 2; }
trap 'rm -rf "$TMP"' EXIT

# 1-2. The decisions: one `<day>\t<pr>\t<lane>\t<names>\t<reason>` per PR per
# day, the last decision wins, its names from the PARTITION-SCOPES line of the
# same <pr>@<head12>, or `-` when it has none (a tab-split read collapses an
# empty field). mawk-safe: no interval expressions.
awk -v d="PARTITION $SLUG#" -v s="PARTITION-SCOPES $SLUG#" -v since="$SINCE" -v until="$UNTIL" '
  BEGIN { st = "^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z " }
  $0 !~ st { next }
  { stamp = substr($0, 1, 19); msg = substr($0, 22) }
  index(msg, s) == 1 {
    rest = substr(msg, length(s) + 1)
    if (rest ~ /^[0-9]+@[0-9a-f]+ [^ ]+$/) { sp = index(rest, " "); names[substr(rest, 1, sp - 1)] = substr(rest, sp + 1) }
    next }
  index(msg, d) != 1 { next }
  { rest = substr(msg, length(d) + 1)
    if (rest !~ /^[0-9]+@[0-9a-f]+ lane=(scoped|serial) scopes=[0-9]+ reason=/) next
    if (stamp < since || stamp > until) next
    sp = index(rest, " "); key = substr(rest, 1, sp - 1); at = index(key, "@")
    pr = substr(key, 1, at - 1); day = substr(stamp, 1, 10)
    lane = (rest ~ / lane=scoped /) ? "scoped" : "serial"
    why = substr(rest, index(rest, " reason=") + 8)
    k = day "\t" pr
    if (!(k in seen)) { seen[k] = 1; order[++n] = k }
    dkey[k] = key; dlane[k] = lane; dwhy[k] = why }
  END { for (i = 1; i <= n; i++) { k = order[i]
          print k "\t" dlane[k] "\t" ((dkey[k] in names) ? names[dkey[k]] : "-") "\t" dwhy[k] } }
' "${LOGS[@]}" | LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k2,2n > "$TMP/decisions"

# 6. The ceiling input: the last batch line per run id in the window.
CEIL=""
if [ -r "$LEDGER" ] && [ -f "$LEDGER" ]; then
  CEIL=$(awk -v since="$SINCE" -v until="$UNTIL" '
    { stamp = substr($0, 1, 19) }
    substr($0, 21, 11) != " batch run=" { next }
    stamp < since || stamp > until { next }
    { run = ""; c = ""; w = ""
      for (i = 3; i <= NF; i++) {
        if ($i ~ /^run=/) run = substr($i, 5)
        else if ($i ~ /^conclusion=/) c = substr($i, 12)
        else if ($i ~ /^wall_s=/) w = substr($i, 8) }
      if (run == "") next
      if (!(run in last)) order[++n] = run
      last[run] = c "\t" w }
    END { for (i = 1; i <= n; i++) print last[order[i]] }' "$LEDGER")
fi

# median <numbers on stdin> — the floor of the mean of the middle two on an
# even count; empty input prints nothing.
median() { LC_ALL=C sort -n | awk '{ v[NR] = $1 } END { if (!NR) exit
  if (NR % 2) print v[(NR + 1) / 2]; else print int((v[NR / 2] + v[NR / 2 + 1]) / 2) }'; }
ceil_div() { echo $(( ($1 + $2 - 1) / $2 )); }

echo "queue lanes report: $SLUG, last ${DAYS}d (since ${SINCE}Z), batch_size=$BS max_parallel_checks=$MP"
LANES_PER_DAY=""
if [ ! -s "$TMP/decisions" ]; then
  echo "no PARTITION decisions for $SLUG in the last ${DAYS}d"
else
  printf 'day\tprs\tlanes\tserial_prs\tserial_share_pct\tprs_per_lane\tbatches_serial\tbatches_lanes\tunnamed\n'
  TP=0; TL=0; TS=0; TBS=0; TBL=0; TU=0
  for day in $(cut -f1 "$TMP/decisions" | LC_ALL=C sort -u); do
    dd="$TMP/d/$day"; mkdir -p "$dd"
    unnamed=0
    # 3. one <pr>.impact per PR, in the format qp_impact writes
    while IFS=$'\t' read -r _ pr lane names _; do
      if [ "$lane" = scoped ]; then
        if [ "$names" = - ]; then names=_unnamed; unnamed=$(( unnamed + 1 )); fi
        { echo lane=scoped; tr ',' '\n' <<<"$names"; } > "$dd/$pr.impact"
      else
        echo 'lane=serial reason=logged' > "$dd/$pr.impact"
      fi
    done < <(awk -F'\t' -v d="$day" '$1 == d' "$TMP/decisions")
    qp_partition "$dd" > "$TMP/part" || { echo "$ME: qp_partition failed on $day"; exit 2; }
    prs=$(grep -c . "$TMP/part")
    ser=$(awk -F'\t' '$2 == "serial"' "$TMP/part" | grep -c .)
    awk -F'\t' '$2 != "serial" { print $2 }' "$TMP/part" | LC_ALL=C sort | uniq -c \
      | awk '{ print substr($2, 2) "\t" $1 }' | LC_ALL=C sort -n > "$TMP/parts"
    np=$(grep -c . "$TMP/parts")
    lanes=$np; [ "$ser" -gt 0 ] && lanes=$(( lanes + 1 ))
    ppl=$(awk -F'\t' '{ printf "p%s:%s,", $1, $2 }' "$TMP/parts")"serial:$ser"
    bser=$(ceil_div "$prs" "$BS")
    blan=$(ceil_div "$ser" "$BS")
    while IFS=$'\t' read -r _ n; do blan=$(( blan + $(ceil_div "$n" "$BS") )); done < "$TMP/parts"
    share=$(( (ser * 200 + prs) / (prs * 2) ))
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$day" "$prs" "$lanes" "$ser" "$share" "$ppl" "$bser" "$blan" "$unnamed"
    TP=$(( TP + prs )); TL=$(( TL + lanes )); TS=$(( TS + ser )); TBS=$(( TBS + bser )); TBL=$(( TBL + blan )); TU=$(( TU + unnamed ))
    LANES_PER_DAY="$LANES_PER_DAY$lanes"$'\n'
  done
  printf 'total\t%s\t%s\t%s\t%s\t-\t%s\t%s\t%s\n' "$TP" "$TL" "$TS" "$(( (TS * 200 + TP) / (TP * 2) ))" "$TBS" "$TBL" "$TU"
fi

# 5. the serial reasons
echo "serial reasons (top $TOP):"
awk -F'\t' '$3 == "serial" { r = $5
    if (r ~ /^serial path \(.*\)$/) r = substr(r, 14, length(r) - 14)
    else if (r ~ /^full: /) r = substr(r, 7)
    c[r]++ }
  END { for (r in c) print c[r] "\t" r }' "$TMP/decisions" \
  | LC_ALL=C sort -t "$(printf '\t')" -k1,1nr -k2,2 | head -n "$TOP"

# 6. the ceiling
walls=$(awk -F'\t' '($1 == "success" || $1 == "failure") && $2 ~ /^[0-9]+$/ { print $2 }' <<<"$CEIL")
nowall=$(awk -F'\t' 'NF && $2 !~ /^[0-9]+$/' <<<"$CEIL" | grep -c .)
nb=$(grep -c . <<<"$walls")
if [ "$nb" = 0 ]; then
  echo "ceiling: not measured (no batch wall time in $LEDGER for the window)"
else
  mw=$(median <<<"$walls")
  if [ "$mw" -lt 1 ]; then
    echo "ceiling: not measured (median batch wall time is 0 s in $LEDGER)"
  else
    spd=$(( 86400 / mw * BS ))
    ml=$(printf '%s' "$LANES_PER_DAY" | median)
    if [ -n "$ml" ]; then
      eff=$ml; [ "$MP" -lt "$eff" ] && eff=$MP
      echo "ceiling: batches=$nb median_wall_s=$mw batch_size=$BS max_parallel_checks=$MP median_lanes=$ml serial_prs_per_day=$spd lanes_prs_per_day=$(( spd * eff )) no_wall=$nowall"
    else
      echo "ceiling: batches=$nb median_wall_s=$mw batch_size=$BS max_parallel_checks=$MP median_lanes=none serial_prs_per_day=$spd lanes_prs_per_day=not measured (no PARTITION decisions in the window) no_wall=$nowall"
    fi
  fi
fi
exit 0
