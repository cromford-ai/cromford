#!/bin/bash
# SCALE-PLAN wave 3 — ephemeral runner pool (the operator go: 2026-08-13; substrate
# decision REVISED from Orgo→Fly with a month of evidence: the Fly builder
# image + dispatcher are proven, machines bill per-second, and Orgo wedged a
# box unrecoverably on 08-10).
#
# One Fly MACHINE per build instead of one persistent builder per project.
# Enable per project: echo <max-machines> > flags/fly-pool-<project>.
# The persistent-builder path in fly-dispatch.sh stays untouched — this script
# no-ops without the flag, so rollback is `rm flags/fly-pool-<project>`.
#
# Loop shape (cron every ~2 min, self-locking):
#   REAP: for each tracked machine — RESULT ready -> pull artifacts, hand result
#         to the normal handled/ flow, then REUSE the machine for the next
#         queued job when one is waiting (2026-08-13: a spawn costs ~5 min;
#         the runner idles 10 min for exactly this) or destroy it; dead/stale
#         -> requeue job (deaths+1, giving up at the SECOND OBSERVED DEATH).
#   SPAWN: ONE MACHINE PER QUEUED JOB, every tick (2026-09-14 autoscale) —
#          machine run (ephemeral rootfs, volume-less; entrypoint's re-clone path
#          handles a bare /data), push env bundle + job via per-machine console,
#          go. An explicit cap still caps; by default there is none.
# usage: fly-pool.sh <project>
#
# gh-rest: no-graphql
#
set -uo pipefail
P="${1:?project}"
# Overridable so this pool can be DRIVEN against a scratch tree — the same
# change run-build.sh, fly-dispatch.sh, merge-queue.sh and review-prs.sh took.
# Until now nothing in this file had ever been driven by a test, and a suite
# that set HARNESS passed VACUOUSLY: the script silently used /root/harness,
# found no flag, and exited 0 — so "no ssh happened" was true because nothing
# happened at all. Cron sets it nowhere, so production is the path it always had.
HARNESS="${HARNESS:-/root/harness}"
FLAG="$HARNESS/flags/fly-pool-$P"
[ -f "$FLAG" ] || exit 0
# ONE RUN PER PROJECT, DECIDED FIRST (BH-7139). The per-project lock is taken
# before any other work: before pool-cap.sh, the env load, the lane gate, the
# token resolve and `fly agent start`. On 2026-10-16 the hub ran up to 7
# fly-pool.sh per project at once, each paying that start-up under load 170+
# before it found the lock held. A second start now exits rc 0 at once with one
# line; the running tick already covers this project. Nothing is sourced above
# this point and mkdir runs only when a dir is missing (BH-7251), so a held-lock
# start costs bash, flock and the log line.
[ -d "$HARNESS/locks" ] && [ -d "$HARNESS/logs" ] || mkdir -p "$HARNESS/locks" "$HARNESS/logs" 2>/dev/null
exec 8>"$HARNESS/locks/fly-pool-$P.lock"
if ! flock -n 8; then
  echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') [pool/$P] already running (locks/fly-pool-$P.lock held) — this start exits, the running tick covers $P" >> "$HARNESS/logs/fly-pool.log"
  exit 0
fi
# BH-7475: the row-boundary stop rule. The tick holds the lock above for its
# whole life, so at each row of the REAP and SPAWN walks it stops when its code
# was replaced or it ran past POOL_TICK_MAX_AGE_S. Missing, the walks run as before.
# shellcheck source=bin/lib/pool-tick-stop.sh
. "$HARNESS/bin/lib/pool-tick-stop.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-tick-stop.sh" 2>/dev/null || true
# PTS_STOP is the tick-stop state pts_stop_due sets, not a knob; it starts
# empty here so the REAP-walk check reads a defined local even without the lib.
PTS_STOP=""
command -v pts_init >/dev/null 2>&1 && pts_init
. "${HARNESS:-/root/harness}/bin/lib/env-path.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir "$HARNESS")
# The cap: a number in the flag file, else fly/pool-caps.conf, else UNLIMITED —
# bin/pool-cap.sh is the one reader (2026-09-12), and since 2026-09-14 it prints
# 0 for "no ceiling" (the SPAWN section below turns that into queue depth). The
# `:-3` is not the default any more, it is the unreadable-script fallback: a
# missing or broken pool-cap.sh must not read as "unlimited".
CAP=$("$HARNESS/bin/pool-cap.sh" "$P" 2>/dev/null | tr -dc '0-9'); CAP="${CAP:-3}"
# FLY_BIN_DIR is the same kind of seam as HARNESS above, and it exists for the
# same reason: with the real flyctl prepended absolutely, a suite that stubs
# `fly` on PATH silently drove the REAL binary instead (every fly-pool test was
# red on any box that has flyctl installed — the hub — and green only where it
# is absent). Cron and production set it nowhere, so the path is the one it
# always had.
export PATH="${FLY_BIN_DIR:-/root/.fly/bin}:$PATH"
set -a; . "$HENV/fly.env"; . "$HENV/global.env" 2>/dev/null; set +a

# --- BH-1132: the lane's one off-switch -------------------------------------
# flags/all-off, flags/lane-off-fly-pool-<project>, or the D1 pause_flags row of the same
# name stops this tick (exit 0 — a paused lane is not a failure). With no flag
# and no row this returns immediately and the lane behaves exactly as it always
# has, and an unreachable worker fails OPEN to the last cached answer.
# Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off fly-pool <project>.
# shellcheck disable=SC1091
. "${HARNESS}/bin/lib/lane-gate.sh" 2>/dev/null || true
# The ONE verdict reader (bin/lib/verdict-parse.sh, BH-1625). Missing, every
# verdict reads unknown — never APPROVE.
. "${HARNESS:-/root/harness}/bin/lib/verdict-parse.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/verdict-parse.sh" 2>/dev/null || true
# BH-5911: the EXECUTE_EMPTY stop gate (pool_spawn_decision 3b). Missing, the
# gate is skipped and the pool launches as before.
. "${HARNESS:-/root/harness}/bin/lib/execute-empty.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit fly-pool "$P"
# THE KNOBS, BELOW THE ENV LOAD (BH-1165). The gate above stops this lane; this
# is what lets a settings row reach its own unmodified ${KNOB:-default} reads.
# It is BELOW `set -a; . env/global.env` on purpose: above it, the env file
# re-assigns every name and the row silently loses. Fails open — with no row,
# nothing is exported and the lane behaves byte-for-byte as it does today.
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    fly-pool "$P"

TV="FLY_API_TOKEN_$(echo "$P" | tr '[:lower:].-' '[:upper:]__')"
# BH-7107: the project token, else the hub's org FLY_API_TOKEN, never an
# inherited FLY_ACCESS_TOKEN (bin/lib/fly-token.sh). Without the lib, the
# project token alone, as before.
# shellcheck source=bin/lib/fly-token.sh
. "$HARNESS/bin/lib/fly-token.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/fly-token.sh" 2>/dev/null || true
if command -v fly_token_resolve >/dev/null 2>&1; then fly_token_resolve "$P"
else FLY_TOKEN_VAL="${!TV:-}"; FLY_TOKEN_SRC=""; [ -n "$FLY_TOKEN_VAL" ] && FLY_TOKEN_SRC="$TV"; fi
export FLY_ACCESS_TOKEN="$FLY_TOKEN_VAL"
APP=$(jq -r '.app // ""' "$HARNESS/state/fly/$P.json" 2>/dev/null)
[ -n "$APP" ] || exit 0
FLY=$(command -v fly || command -v flyctl)
# NO FLYCTL, NO TICK (2026-10-21). Cron's PATH is /usr/bin:/bin and the Fly hub
# image puts flyctl in /usr/local/bin (BH-7715), so the lookup above can find
# nothing. FLY was then empty, the no-leak wrapper below became `exec ''`, and
# every flyctl call in the tick failed as "machines list unusable (exec: : not
# found)" (project-3 09:10Z). The PATH lookup stays first (a test's FLY_BIN_DIR
# stub must win); bin/lib/fly-bin.sh then checks the install dirs; nothing at
# all is one alert a day and a clean exit, never a tick run on an empty binary.
if [ -z "$FLY" ]; then
  # shellcheck source=bin/lib/fly-bin.sh
  [ -r "$HARNESS/bin/lib/fly-bin.sh" ] && . "$HARNESS/bin/lib/fly-bin.sh" && FLY=$(fly_bin) || FLY=""
fi
LOG="$HARNESS/logs/fly-pool.log"
if [ -z "$FLY" ]; then
  echo "$(date -u '+%F %TZ') [$P] no flyctl on this host (PATH=$PATH) — tick skipped" >> "$LOG"
  # The once-a-day stamp lives in the pool's state dir, not flags/: it is an
  # alert dedup mark, and new flags/ writes go through bin/lib/flags.sh (L1).
  mkdir -p "$HARNESS/state/fly-pool/$P" 2>/dev/null
  _NF="$HARNESS/state/fly-pool/$P/alerted-noflyctl-$(date -u +%Y%m%d)"
  if [ ! -e "$_NF" ]; then
    : > "$_NF" 2>/dev/null
    [ -x "$HARNESS/bin/alert-line.sh" ] && "$HARNESS/bin/alert-line.sh" --project "$P" --id "pool-noflyctl-$P" \
      "[pool/$P] no flyctl on $(hostname 2>/dev/null) — the pool tick is skipped until flyctl is installed or on cron's PATH (ls /usr/local/bin/flyctl /root/.fly/bin/flyctl)" </dev/null >/dev/null 2>&1 || true
  fi
  exit 0
fi
# shellcheck source=bin/lib/preplan-lib.sh
[ -r "$HARNESS/bin/lib/preplan-lib.sh" ] && . "$HARNESS/bin/lib/preplan-lib.sh"
# shellcheck source=bin/lib/test-home-lib.sh
[ -r "$HARNESS/bin/lib/test-home-lib.sh" ] && . "$HARNESS/bin/lib/test-home-lib.sh" 2>/dev/null
