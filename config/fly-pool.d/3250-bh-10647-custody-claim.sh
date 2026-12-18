# >>> pool custody claim (BH-10647)
# The pool takes the ticket custody lease (bin/lib/jobs/custody.sh, BH-9554;
# docs/CUSTODY.md) before it spends a machine, and renews it on the heartbeat.
# A Mac session takes the same lease through bin/ticket-lease.sh, so the pool
# and a Mac session never build one ticket at the same time.
#
# pool_lease_gate <KEY> — rc 0 spawn, rc 1 skip. pool_spawn_decision calls it
# as its LAST gate, after the BH-10141 ticket lock.
#   custody_claim <P> <KEY> pool building reoffer. No --lease-s: the server's
#   settings row custody.lease_s is the TTL, so a dead holder frees the ticket.
#     rc 0   spawn, no line.
#     rc 9   skip, one line `<KEY> LEASE_HELD <owner> <until> — ...`. The row
#            stays queued: no QROW write, no spawn-cap count.
#     else   skip, one line `<KEY> CUSTODY_DOWN — ...`, and every later call in
#            this process makes no request (_PLC_DOWN). The custody fail rule:
#            rc 1 stops the transition; the library already wrote the one
#            alert. An unknown rc is not "free".
#   An RB-/RR-/LR-/CP-/FXR-*-*/OG- key: spawn, no request (not a ticket build).
#   The custody library cannot load: spawn with one `custody not checked` line
#   (a broken tree spawns as before, the BH-10141 rule for its own lib).
#   No jobs worker configured (JOBS_URL or HARNESS_SECRET empty after the
#   jobs client read its env file): spawn, no request, no line. That is "not
#   applicable", not an outage (the bin/lib/jobs/flags.sh rule, and BH-10141's
#   rc 2): a box with no worker keeps building as before.
#
# pool_lease_renew <KEY> — always rc 0; the reap never stops on it.
#   custody_renew <P> <KEY> pool. rc 9: one `<KEY> LEASE_LOST <owner> <until>`
#   line; the build keeps running (stopping it is a custodian action). rc 2 (no
#   row: a build spawned before this change): one claim; its rc 9 gives the same
#   LEASE_LOST line. rc 1: _PLC_DOWN, one line.
#
# Knob POOL_CUSTODY_CLAIM (catalog/lanes.d/fly-pool.knobs.d/, row
# lane.fly-pool.<project>.pool_custody_claim): 0 = no claim and no renew, the
# spawn is as before BH-10647; any other value or unset = on.
# The caller is fly-pool.sh: P, HARNESS and say are its names.
# The helpers are _pcl_*, never _plc_*: bin/lib/pool-lifecycle.sh owns _plc_load.
# A _plc_load here replaced it, so lifecycle_transition never loaded and every
# phase write since 2026-11-29 logged "the lifecycle DB is unreadable".
_pcl_load() {
  command -v custody_claim >/dev/null 2>&1 && return 0
  [ -n "${HARNESS:-}" ] || return 1
  if ! command -v _jobs_req >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    [ -r "$HARNESS/bin/jobs-client.sh" ] && . "$HARNESS/bin/jobs-client.sh" 2>/dev/null
  fi
  command -v _jobs_req >/dev/null 2>&1 || return 1
  # shellcheck source=/dev/null
  [ -r "$HARNESS/bin/lib/jobs/custody.sh" ] && . "$HARNESS/bin/lib/jobs/custody.sh" 2>/dev/null
  command -v custody_claim >/dev/null 2>&1
}

# _pcl_configured — rc 0 when a jobs worker is configured. JOBS_URL is the
# worker's address (connection plumbing, not a lane knob), so it is read as
# ${JOBS_URL-}: an unset and an empty value both mean "no worker".
_pcl_configured() { [ -n "${JOBS_URL-}" ] && [ -n "${HARNESS_SECRET-}" ]; }

# _pcl_skip <KEY> — rc 0 when no custody request is made for this key.
_pcl_skip() {
  [ -n "${1:-}" ] || return 0
  [ "${POOL_CUSTODY_CLAIM:-1}" = 0 ] && return 0
  case "$1" in RB-*|RR-*|LR-*|CP-*|FXR-*-*|OG-*) return 0 ;; esac
  return 1
}

# _pcl_who <409 body> — `<owner> <until>`, each one printable word.
_pcl_who() {
  local o u
  o=$(jq -r '.owner_lane // "-"' <<<"${1:-}" 2>/dev/null | head -n 1 | tr -cd '[:alnum:]._:-' | cut -c1-80)
  u=$(jq -r '.lease_expires_at // "-"' <<<"${1:-}" 2>/dev/null | head -n 1 | tr -cd '[:alnum:]._:-' | cut -c1-80)
  printf '%s %s' "${o:--}" "${u:--}"
}

pool_lease_gate() {
  local key="${1:-}" body rc=0
  _pcl_skip "$key" && return 0
  if [ -n "${_PLC_DOWN:-}" ]; then
    say "$key CUSTODY_DOWN — not spawned, the row stays queued"
    return 1
  fi
  if ! _pcl_load; then
    say "custody not checked for $key: the custody library is not loadable — spawning"
    return 0
  fi
  _pcl_configured || return 0
  body=$(custody_claim "${P:-}" "$key" pool building reoffer --evidence "pool spawn") || rc=$?
  case "$rc" in
    0) return 0 ;;
    9) say "$key LEASE_HELD $(_pcl_who "$body") — not spawned, the row stays queued"; return 1 ;;
  esac
  _PLC_DOWN=1
  say "$key CUSTODY_DOWN — not spawned, the row stays queued (custody claim rc $rc; BH-9554 fail rule: the transition stops)"
  return 1
}

pool_lease_renew() {
  local key="${1:-}" body rc=0
  _pcl_skip "$key" && return 0
  [ -z "${_PLC_DOWN:-}" ] || return 0
  _pcl_load || return 0
  _pcl_configured || return 0
  body=$(custody_renew "${P:-}" "$key" pool) || rc=$?
  if [ "$rc" = 2 ]; then
    rc=0
    body=$(custody_claim "${P:-}" "$key" pool building reoffer --evidence "pool renew, no row") || rc=$?
  fi
  case "$rc" in
    0) ;;
    9) say "$key LEASE_LOST $(_pcl_who "$body") — the build keeps running" ;;
    *) _PLC_DOWN=1; say "$key CUSTODY_DOWN — lease not renewed (custody rc $rc); the build keeps running" ;;
  esac
  return 0
}
# <<< pool custody claim
