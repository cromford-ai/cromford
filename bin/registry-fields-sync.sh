#!/bin/bash
# bin/registry-fields-sync.sh — put the committed `# @project-field` lines of
# fleet.conf into the D1 registry's EMPTY project fields (BH-10668). Exit 0 on
# every path.
#
# WHY. The registry was seeded before the project fields existed, and
# bin/registry-seed.sh refuses to re-import a seeded registry. So a field line
# committed to fleet.conf reaches D1 only through bin/registry-seed.sh
# --fill-fields, which PATCHes a field only where D1 has none: it never
# overwrites a value set with bin/registry.sh set-project-field, never creates
# a project row and never clears a field.
#
# WHEN. bin/harness-sync.sh runs it after the worker phase on the box that holds
# cloudflare.env (the hub), so the worker that holds the columns is deployed
# first. It reads the committed lines from the checkout (HARNESS_CHECKOUT,
# default /root/harness-checkout; else $HARNESS/fleet.conf): on a db-mode box
# $HARNESS/fleet.conf is the registry's render and has only what D1 holds.
# Keyed on the CONTENT of those lines: state/registry-fields/filled holds the
# sha256 the last successful fill sent, so a sync that changed none of them
# costs one awk and one sha256sum and makes no call.
#
# FAILURE. No stamp, so the next harness-sync retries. One ALERTS line per
# content hash (state/registry-fields/alerted), not one per sync. The fill is
# bounded by REGISTRY_FIELDS_FILL_TIMEOUT_S (the fleet-propagate knob row
# lane.fleet-propagate.registry_fields_fill_timeout_s, catalog/lanes.d/
# fleet-propagate.knobs.d/REGISTRY_FIELDS_FILL_TIMEOUT_S.json; fallback 60).
#
# AUDIT. Every run that calls appends the fill's own count line to
# logs/registry-fields-sync.log.
set -uo pipefail
H="${HARNESS:-/root/harness}"
CO="${HARNESS_CHECKOUT:-/root/harness-checkout}"
LOG="$H/logs/registry-fields-sync.log"
STAMPF="$H/state/registry-fields/filled"
ALERTF="$H/state/registry-fields/alerted"
STAMP() { date -u '+%Y-%m-%d %H:%M:%SZ'; }

ROOT=""
for d in "$CO" "$H"; do [ -f "$d/fleet.conf" ] && { ROOT="$d"; break; }; done
[ -n "$ROOT" ] || exit 0
[ -x "$H/bin/registry-seed.sh" ] || exit 0
LINES=$(awk '$1 == "#" && $2 == "@project-field" && NF >= 5' "$ROOT/fleet.conf")
[ -n "$LINES" ] || exit 0
SUM=$(printf '%s\n' "$LINES" | sha256sum | cut -d' ' -f1)
[ -n "$SUM" ] || exit 0
[ "$(cat "$STAMPF" 2>/dev/null)" = "$SUM" ] && exit 0

# The fill needs JOBS_URL, HARNESS_SECRET and REGISTRY_ADMIN_TOKEN: the hub's
# env/global.env, when the caller has not set them.
if [ -z "${REGISTRY_ADMIN_TOKEN:-}" ]; then
  # shellcheck source=bin/lib/env-path.sh
  . "$H/bin/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "$1/env"; }
  set -a; . "$(harness_env_dir "$H")/global.env" 2>/dev/null; set +a
fi
TO="${REGISTRY_FIELDS_FILL_TIMEOUT_S:-60}"
case "$TO" in ''|0|*[!0-9]*) TO=60 ;; esac

mkdir -p "$H/logs" "$H/state/registry-fields" 2>/dev/null
OUT=$(HARNESS="$H" timeout "$TO" "$H/bin/registry-seed.sh" --fill-fields --root "$ROOT" --actor registry-fields-sync 2>&1)
RC=$?
if [ "$RC" -eq 0 ]; then
  printf '%s\n' "$SUM" > "$STAMPF.tmp" && mv -f "$STAMPF.tmp" "$STAMPF"
  rm -f "$ALERTF"
  { echo "$(STAMP) filled ${SUM:0:12}"; printf '%s\n' "$OUT" | sed 's/^/  /'; } >> "$LOG"
  exit 0
fi
{ echo "$(STAMP) fill FAILED rc=$RC for ${SUM:0:12}"; printf '%s\n' "$OUT" | sed 's/^/  /'; } >> "$LOG"
if [ "$(cat "$ALERTF" 2>/dev/null)" != "$SUM" ]; then
  printf '%s\n' "$SUM" > "$ALERTF"
  HARNESS="$H" "$H/bin/alert-line.sh" "[$(hostname)] registry project fields did NOT reach D1 (bin/registry-seed.sh --fill-fields rc=$RC: $(printf '%s' "$OUT" | tail -1 | head -c 200)) — the committed # @project-field lines of fleet.conf are not in the registry, so bin/fleet-conf.sh answers rc 1 for them on db-mode boxes; every harness-sync on this box retries, or run bin/registry-seed.sh --fill-fields --root $ROOT here by hand (logs/registry-fields-sync.log)" >/dev/null 2>&1 || true
fi
exit 0
