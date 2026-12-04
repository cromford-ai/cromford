# >>> rows-only queue (BH-1026.3)
# THE ROWS ARE THE QUEUE, AND THE DIRECTORY IS A PER-TICK SCRATCH. Every reader
# below — the depth count that sets the spawn budget, the hotfix count, the
# launch loop, the reuse handoff — reads `$QDIR/*.json`, and that is exactly
# right: what changes here is only where those files come from. With the flag on
# they are materialised from this project's `queued` rows into a PRIVATE mktemp
# directory that is removed when the tick exits, so
# state/build-queue/<p>/<KEY>.json is never written and the two sources for one
# decision become one.
#
# NOTHING IS CLAIMED HERE. The claim is at the point a machine is about to be
# spent (spawn_one, and the reuse handoff), because that is what makes "a
# refused claim spawns nothing" true — a claim taken at materialise time is a
# claim held through every gate that can still refuse the spawn.
#
# AN OUTAGE IS NOT AN EMPTY QUEUE: rc 1 leaves $QDIR pointing at the real
# directory and this tick behaves exactly as a flag-off one. The flag itself
# never reads ON from an unreadable settings row.
ROWS_ONLY=0
if command -v build_queue_rows_only_on >/dev/null 2>&1 && build_queue_rows_only_on \
   && command -v queue_list >/dev/null 2>&1; then
  PROWS=$(queue_list "$P" queued fly 2>/dev/null)
  if [ "$?" -ne 1 ] && RQ=$(mktemp -d "${TMPDIR:-/tmp}/poolq-$P.XXXXXX" 2>/dev/null); then
    # shellcheck source=bin/lib/queue-row-job.sh
    . "$HARNESS/bin/lib/queue-row-job.sh" 2>/dev/null \
      || . "$(dirname "${BASH_SOURCE[0]}")/lib/queue-row-job.sh" 2>/dev/null || true
    if command -v queue_row_job_file >/dev/null 2>&1; then
      ROWS_ONLY=1
      QRJ_TAG="pool/$P"
      while IFS="$(printf '\t')" read -r _ RQK RQT _ _ RQA _ _ _ RQM; do
        [ -n "${RQK:-}" ] || continue
        # Already live on a machine in this pool: the guard the file path gets
        # for free (the spawn `mv`s the file away) has to be said out loud here.
        pool_key_live "$RQK" && continue
        queue_row_job_file "$P" "$RQ/$RQK.json" "$RQK" "$RQT" "$RQA" "$RQM" >/dev/null || true
      done <<POOLROWS
$PROWS
POOLROWS
      QDIR="$RQ"
    else
      rm -rf -- "$RQ"; RQ=""
      say "bin/lib/queue-row-job.sh is missing — the rows queue cannot be materialised, falling back to the files this tick"
    fi
  else
    RQ=""
  fi
fi

# pool_unclaim <key> [reason] — A WON CLAIM THAT NEVER BECAME A BUILD GOES BACK
# (BH-1026.3). Under the flag the row IS the queue, so every exit between the
# claim and a machine that actually holds the job has to hand the row back: with
# no $QDIR file to fall back to, the key would otherwise sit `claimed` with
# nothing building it until bin/jobs-watchdog.sh sweeps stale claims at
# JOBS_QUEUE_CLAIM_MIN (6h by default) — six hours of a queue that reads as busy,
# a ticket nobody is building, and a healthcheck count that cannot see it.
# It is also what keeps the "job stays queued" lines below TRUE under the flag:
# with the file gone, the row is the only thing that can still say it.
# FLAG-OFF IS A NO-OP, and has to be: the job file was never moved out of $QDIR,
# so it is still queued and the next */2 tick re-offers it exactly as today.
pool_unclaim() {
  [ "${ROWS_ONLY:-0}" = 1 ] || return 0
  command -v queue_release >/dev/null 2>&1 || return 0
  queue_release "$P" "$1" "${2:-}" >/dev/null 2>&1 || true
}
# <<< rows-only queue

