#!/bin/bash
# bin/locale-ensure.sh [--check] — the CI fallback locale on this box (BH-11717).
#
# WHY. bin/lib/ci-env.sh runs every builder gate under CE_FALLBACK_LOCALE when
# neither the knob nor the workflow names a locale, and ends the gate
# `HARNESS_LOCALE: could-not-run` when `locale -a` lacks it. bootstrap never
# installed it: on 2026-12-11 orgo-desktop (box-small) listed only
# `C C.utf8 POSIX`, and project-21 TK-109 built twice and was BUILD_DEFERRED twice
# with no PR. Each such build costs a full build before the gate says so.
#
# MODES
#   (none)    install. Locale present: one "already installed" line, rc 0, no
#             apt-get and no locale-gen call. Else: apt-get install locales (one
#             apt-get update and a second try on failure), enable "<loc> UTF-8"
#             in the locale.gen file, locale-gen <loc>, then test again.
#             rc 0 when `locale -a` lists it after, rc 1 otherwise.
#             Never runs update-locale, never writes /etc/default/locale or LANG:
#             the system default locale is not changed.
#   --check   the hourly box check (bin/box-self-report.sh). No install.
#             Present: no output, rc 0. Missing: one BOX FAULT line on stdout,
#             rc 1, and one alert-line.sh alert per box per UTC day (the first
#             claimer of state/gate-alerted/alerted-box-fault-locale-<YYYYMMDD>
#             sends it; the alert id carries host and day).
#
# The locale name comes from bin/lib/ci-env.sh (CE_FALLBACK_LOCALE). This file
# holds no second copy of it. The test is ce_locale_installed from the same lib.
#
# Test seams (never set in cron): LOCALE_ENSURE_GEN_FILE (default
# /etc/locale.gen), HARNESS (root for alert-line.sh and the marker), PATH (stub
# locale, apt-get, locale-gen, hostname).
set -uo pipefail
HARNESS="${HARNESS:-/root/harness}"
# shellcheck source=bin/lib/ci-env.sh
. "$(dirname "$0")/lib/ci-env.sh" || { echo "locale-ensure: cannot read bin/lib/ci-env.sh" >&2; exit 2; }
LOC="$CE_FALLBACK_LOCALE"
GEN="${LOCALE_ENSURE_GEN_FILE:-/etc/locale.gen}"

if [ "${1:-}" = --check ]; then
  ce_locale_installed "$LOC" && exit 0
  host=$(hostname 2>/dev/null || echo unknown)
  day=$(date -u +%F)
  echo "BOX FAULT on $host: CI fallback locale $LOC not installed (locale -a lacks it); every builder gate here ends could-not-run. Fix: bin/locale-ensure.sh"
  mark="$HARNESS/state/gate-alerted/alerted-box-fault-locale-${day//-/}"
  mkdir -p "$HARNESS/state/gate-alerted" 2>/dev/null
  if ( set -C; : > "$mark" ) 2>/dev/null && [ -x "$HARNESS/bin/alert-line.sh" ]; then
    "$HARNESS/bin/alert-line.sh" --id "box-fault-locale-$(printf '%s' "$host" | tr -c 'A-Za-z0-9._-' '_')-$day" --project fleet \
      "[fleet] BOX FAULT on $host: CI fallback locale $LOC not installed; every builder gate here ends could-not-run (BUILD_DEFERRED, no PR). Fix: bin/locale-ensure.sh (BH-11717)" \
      </dev/null >/dev/null 2>&1
  fi
  exit 1
fi

if ce_locale_installed "$LOC"; then
  echo "locale-ensure: $LOC already installed"
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
apt-get install -y -q locales || { apt-get update -q; apt-get install -y -q locales; } \
  || echo "locale-ensure: apt-get install locales failed"

# "<loc> UTF-8": the codeset that locale.gen pairs with the name.
cs="${LOC#*.}"; [ "$cs" = "$LOC" ] && cs=UTF-8
entry="$LOC $cs"
if [ -f "$GEN" ] && grep -qxF "$entry" "$GEN"; then
  :
elif [ -f "$GEN" ] && grep -qE "^#[[:space:]]*${entry//./\\.}[[:space:]]*$" "$GEN"; then
  sed -i -E "s/^#[[:space:]]*(${entry//./\\.})[[:space:]]*$/\\1/" "$GEN"
else
  echo "$entry" >> "$GEN" || echo "locale-ensure: cannot write $GEN"
fi

locale-gen "$LOC" || echo "locale-ensure: locale-gen $LOC failed"

if ce_locale_installed "$LOC"; then
  echo "locale-ensure: $LOC installed"
  exit 0
fi
echo "locale-ensure: $LOC still not installed after locale-gen"
exit 1
