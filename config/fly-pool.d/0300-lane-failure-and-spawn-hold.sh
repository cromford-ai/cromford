# --- A LANE FAILURE IS NOT THE TICKET'S (2026-09-23 pool loop) ----------------
# From 13:26Z every pool plan failed the same way: the leased Claude account was
# at its weekly limit and the OpenRouter floor under it answered 403 "Key limit
# exceeded". The reap counted each one as the TICKET deferring, requeued it and
# spawned again — 398 deferred runs over 71 tickets and ~201 machines, and every
# ticket that reached DEFER_MAX was handed to the blocked-resolver as a rebuild.
# Nothing about any ticket was wrong. A stage verdict that names the runner lane
# (RUNNER_EXHAUSTED, or class=auth) is a fact about the lane, so it:
#   - does not count as a deferral, and un-records this machine's spawn from the
#     per-key cap (the ticket keeps its place and its budget);
#   - requeues the ticket unchanged;
#   - holds EVERY spawn and reuse for this project for POOL_LANE_FAIL_HOLD_S,
#     because the next machine would meet the same lane. 0 turns the hold off,
#     and then the spawn is NOT un-recorded: POOL_SPAWN_CAP_PER_KEY is what
#     bounds the respawns instead.
#   - EXCEPT when the reap just cooled this machine's account (read back as
#     cooling) and pool_account_others_ok finds another account that can
#     serve (BH-1853): then there is no hold. Only this machine is destroyed,
#     and the next spawn takes a fresh lease.
# The hold is a file, state/pool/<p>/_spawn-hold ("<until-epoch> <why>"), so an
# operator can read it and remove it.
POOL_LANE_FAIL_HOLD_S="${POOL_LANE_FAIL_HOLD_S:-1800}"
case "$POOL_LANE_FAIL_HOLD_S" in ''|*[!0-9]*) POOL_LANE_FAIL_HOLD_S=1800 ;; esac
pool_lane_failure() { # <result-line> -> 0 when the stage verdict blames the runner lane
  case "${1:-}" in *RUNNER_EXHAUSTED*|*" class=auth"*) return 0 ;; esac
  # BH-4489: a project at its day budget cap is project-wide and every machine
  # would hit it, so it is the lane's condition too: requeue uncounted + hold.
  # BH-5526: the fly-pool lane's LLM_USD_CAP_DAY refused at the launch gate is
  # fleet-wide too. A cost autohalt hold (spend-hold) is the project's
  # condition, not the ticket's. BH-5526 C3: a lane over its runaway ceiling
  # is the lane's condition.
  case "${1:-}" in *" budget-project-day "*|*" budget-stage-day "*|*" usd-cap-day "*|*" spend-hold "*|*" spend-ceiling "*) return 0 ;; esac
  return 1
}
# AN OVERLAP OR After: DEFERRAL NEVER RAN THE TICKET (BH-5912). These are the
# four stand-down shapes bin/lib/rb/gates.sh writes when the key waits on a
# sibling: the plan-overlap / plan-sibling defer (`OVERLAP_DEFER …`), the
# pre-plan After: hold (`After: …`), the ten-minute floor (`plan overlap
# not-before …`) and the file-claim overlap (`file overlap — …`). Matched on
# the PREFIX after `BUILD_DEFERRED `, never mid-line. TK-7 (2026-10-09) spent
# all 12 capped spawns on such machines and no build ran.
pool_overlap_deferral() { # <result-line> -> 0 when the deferral is an overlap or After: wait
  case "${1:-}" in
    "BUILD_DEFERRED OVERLAP_DEFER"*|"BUILD_DEFERRED After: "*|\
    "BUILD_DEFERRED plan overlap not-before "*|"BUILD_DEFERRED file overlap "*) return 0 ;;
  esac
  return 1
}
# A GitHub 401 on the trigger-actor events read (BH-5025.2): the MACHINE's token
# is dead, not the ticket: deferrals unchanged, no hold, the machine destroyed.
pool_token_failure() { case "${1:-}" in *token-401*) return 0 ;; esac; return 1; }
pool_spawn_hold_path() { printf '%s/_spawn-hold\n' "$PDIR"; }
pool_spawn_held() { # prints the reason and returns 0 while the hold stands
  local f at why line
  # BH-5001: a spawn-hold ROW set on any hub holds this one too. The file still
  # holds on its own: a hold set during this tick reaches the file before this
  # tick's snapshot of the rows can show it, so the two are a union.
  if command -v psr_spawn_hold >/dev/null 2>&1 && line=$(psr_spawn_hold); then
    read -r at why <<<"$line"
    case "$at" in ''|*[!0-9]*) at=0 ;; esac
    if [ "$at" -gt "$(date -u +%s)" ]; then printf '%s\n' "${why:-lane failure}"; return 0; fi
  fi
  f=$(pool_spawn_hold_path)
  [ -r "$f" ] || return 1
  read -r at why < "$f" 2>/dev/null
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ "$at" -gt "$(date -u +%s)" ] || return 1
  printf '%s\n' "${why:-lane failure}"
}
pool_spawn_hold_set() { # <why> -> 0 when this call started the hold, 1 when one already stood
  local f hold_until why
  [ "$POOL_LANE_FAIL_HOLD_S" -gt 0 ] || return 1
  pool_spawn_held >/dev/null && return 1
  f=$(pool_spawn_hold_path)
  hold_until=$(( $(date -u +%s) + POOL_LANE_FAIL_HOLD_S ))
  why=$(printf '%s' "${1:-}" | tr '\n' ' ' | head -c 200)
  printf '%s %s\n' "$hold_until" "$why" > "$f.$$" 2>/dev/null \
    && mv "$f.$$" "$f" 2>/dev/null || return 1
  # BH-5001: the row too, so every hub holds. bin/pool-state.sh lift-hold lifts both.
  command -v psr_hold_put >/dev/null 2>&1 && { psr_hold_put "$P" spawn "" "" "$hold_until" "$why" "" || true; }
  return 0
}
# How much of a machine's failovers.log the reap brings home. The ladder's
# notes and the vendor's error text live there and nowhere on the hub.
POOL_RELAY_FAILOVERS_BYTES="${POOL_RELAY_FAILOVERS_BYTES:-65536}"
case "$POOL_RELAY_FAILOVERS_BYTES" in ''|*[!0-9]*) POOL_RELAY_FAILOVERS_BYTES=65536 ;; esac
# pool_custody_sweep (BH-5006): how old a custodyless pool RESULT must be before
# the sweep owns it (3600 = pipeline-health check 4's hour), and how many dirs
# it may act on per tick. 0 turns either off; garbage falls back.
POOL_CUSTODY_SWEEP_S="${POOL_CUSTODY_SWEEP_S:-3600}"
case "$POOL_CUSTODY_SWEEP_S" in ''|*[!0-9]*) POOL_CUSTODY_SWEEP_S=3600 ;; esac
POOL_CUSTODY_SWEEP_MAX="${POOL_CUSTODY_SWEEP_MAX:-10}"
case "$POOL_CUSTODY_SWEEP_MAX" in ''|*[!0-9]*) POOL_CUSTODY_SWEEP_MAX=10 ;; esac

# --- The queue row behind each file (2026-09-10) ------------------------------
# bin/fly-dispatch.sh now materialises this directory from `build_queue` rows
# instead of scp-ing it off the owning box, and it CLAIMS the row as it does so.
# A claim with no close is a build that can never be queued again, so every
# terminal outcome below writes the row back: `done` on a reaped RESULT,
# `queued` with attempt+1 on a death — or a DEFERRAL — that gets another go,
# `failed` when the attempts run out. Fail-open throughout — no client, no
# worker, no row, and this pool behaves exactly as it did before.
# Not twice: a re-source resets the routing memo the sync above filled.
# shellcheck source=/dev/null
command -v _jobs_req >/dev/null 2>&1 || { [ -r "$HARNESS/bin/jobs-client.sh" ] && . "$HARNESS/bin/jobs-client.sh"; }

# pool_key_live <key> — rc 0 when <key> is already building somewhere in this
# pool (BH-5001). Under the rows-only flag the build_queue CLAIM answers first
# (it names the machine, wherever it was spawned); this hub's machine json
# answers second. A union: a missed answer is a second machine, an extra one
# only skips a tick. With the flag off it is exactly the old grep.
pool_key_live() {
  local key="${1:-}"
  [ -n "$key" ] || return 1
  if [ "${ROWS_ONLY:-0}" = 1 ] && command -v build_queue_active_key >/dev/null 2>&1 \
     && build_queue_active_key "$P" "$key" >/dev/null 2>&1; then
    return 0
  fi
  grep -ls "\"key\": *\"$key\"" "$POOL"/*.json >/dev/null 2>&1
}

