# BH-10697: std log helpers in the top level of bin/ (#10664 wave 2)

Ticket: example-org/cromford#10697. Parent: #10664 (wave 2 of 5). Blocked-by #10695 (merged as PR #10934).
Doc: OPERATING

What changed: `bin/std-codemod.sh` ran with `--write` for STAMP, log, say and die on the top level of `bin/`. It replaced 12 identical `STAMP()` copies with a source of `bin/lib/std/log.sh`. No file under `bin/lib/` or a `.d` dir changed, and no suite changed. `tests/std-log-bin-top.bh-10697-test.sh` pins the 12 files.

## Codemod report

Run on base origin/main 22da6956, from the repo root, one helper at a time, in this order:
`bin/std-codemod.sh <helper> bin --write` for STAMP, log, say, die. Every run exited 0.

Summary lines, first pass:

```
std-codemod: STAMP bin identical=12 differs=14 nested=0 multiple=0 shadow=0 unresolved=44 no-form=93 written=12
std-codemod: log bin identical=0 differs=75 nested=2 multiple=0 shadow=0 unresolved=9 no-form=0 written=0
std-codemod: say bin identical=0 differs=75 nested=2 multiple=0 shadow=0 unresolved=2 no-form=3 written=0
std-codemod: die bin identical=0 differs=27 nested=1 multiple=0 shadow=0 unresolved=0 no-form=0 written=0
```

| helper | identical (written) | differs | nested | multiple | shadow | unresolved-source | no-source-form |
|---|---|---|---|---|---|---|---|
| STAMP | 12 (12) | 14 | 0 | 0 | 0 | 44 | 93 |
| log | 0 (0) | 75 | 2 | 0 | 0 | 9 | 0 |
| say | 0 (0) | 75 | 2 | 0 | 0 | 2 | 3 |
| die | 0 (0) | 27 | 1 | 0 | 0 | 0 | 0 |

The numbers are the same as the plan's dry run on the same base.

### Files changed

- `bin/box-ssh-probe.sh`: `. "$HARNESS/bin/lib/std/log.sh" 2>/dev/null || true`
- `bin/cli-update.sh`: `. "$HERE/lib/std/log.sh"`
- `bin/cli-version-check.sh`: `. "$HERE/lib/std/log.sh"`
- `bin/console-preview-deploy.sh`: `. "$H/bin/lib/std/log.sh" 2>/dev/null || true`
- `bin/context-gate.sh`: `. "$HARNESS/bin/lib/std/log.sh" 2>/dev/null || true`
- `bin/fetch-artifact.sh`: `. "$(dirname "$0")/lib/std/log.sh" 2>/dev/null || true`
- `bin/fly-trial-kill.sh`: `. "$HARNESS/bin/lib/std/log.sh" 2>/dev/null || true`
- `bin/gh-ledger-push.sh`: `. "$H/bin/lib/std/log.sh" 2>/dev/null || true`
- `bin/grok-envelope-probe.sh`: `. "$HERE/lib/std/log.sh"`
- `bin/hub-move.sh`: `. "$SELF_DIR/lib/std/log.sh" || exit 2`
- `bin/pool-tick-summary.sh`: `. "$HARNESS/bin/lib/std/log.sh" 2>/dev/null || true`
- `bin/remote-results-retention.sh`: `. "$H/bin/lib/std/log.sh" 2>/dev/null || true`

Each file lost one line, `STAMP() { date -u '+%Y-%m-%d %H:%M:%SZ'; }`, and got the source line above at the same place. The codemod copied the form of each file's first plain lib source line.

### Definitions removed

- STAMP: 12
- log: 0
- say: 0
- die: 0

### differs

One line per file. The reason is the local body line(s) that differ from `bin/lib/std/log.sh` (the `+` lines of the codemod's diff, joined with ` ; `, cut to 120 characters). When the local body has no `+` line, the reason is the std line it does not have.

- STAMP bin/audit-tail.sh: `` date -u '+%F %TZ' ``
- STAMP bin/ci-batch-ledger.sh: `` date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ' ``
- STAMP bin/ci-batch-red-report.sh: `` date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ' ``
- STAMP bin/ci-minutes-watch.sh: `` date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ' ``
- STAMP bin/fly-pool-rows-parity.sh: `` date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ' ``
- STAMP bin/heartbeat-reaper.sh: `` date -u '+%F %TZ' ; } ; log() { printf '%s %s\n' "$(STAMP)" "$*" >> "$LOG" 2>/dev/null || true ``
- STAMP bin/iron-law-guard.sh: `` date -u '+%Y-%m-%d %H:%M:%SZ' 2>/dev/null || TZ=UTC printf '%(%Y-%m-%d %H:%M:%SZ)T\n' -1 ``
- STAMP bin/lane-alert.sh: `` date -u '+%F %TZ' ``
- STAMP bin/outcome-check.sh: `` date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ' ``
- STAMP bin/pr-url-reconcile.sh: `` date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ' 2>/dev/null || printf '%s' "$NOW_ISO" ``
- STAMP bin/prequeue-learned.sh: `` date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ' ``
- STAMP bin/red-twice-report.sh: `` date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ' ``
- STAMP bin/reference-shots.sh: `` date -u -d "@$NOW" +%Y-%m-%dT%H:%M:%SZ ``
- STAMP bin/webhook-rearm.sh: `` date -u '+%Y-%m-%dT%H:%M:%SZ' ``
- log bin/archie-cards.sh: `` printf '%s %s\n' "$(date -u -d "@$NOW" +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG" ``
- log bin/archie-fm.sh: `` afm_log "$@" ``
- log bin/archie-learn.sh: `` mkdir -p "$H/logs" 2>/dev/null ; printf '%s %s\n' "$NOWISO" "$*" >> "$LOG" ``
- log bin/archie-overlook.sh: `` printf '%s %s\n' "$(date -u -d "@$NOW" +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG" ``
- log bin/archie-replay-model.sh: `` mkdir -p "$H/logs" 2>/dev/null ; printf '%s replay-model %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LOG" ``
- log bin/archie-research.sh: `` printf '%s %s %s\n' "$(date -u +%FT%TZ)" "$MODE" "$*" >> "$LOG" ``
- log bin/backup-records-sync.sh: `` mkdir -p "$H/logs" 2>/dev/null ; printf '%s [backup-records-sync] %s\n' "$(date -u '+%F %T')Z" "$*" >> "$LOG" ``
- log bin/box-ops.sh: `` printf '%s [box-ops] %s\n' "$(now)" "$*" >> "$LOG" ``
- log bin/box-request.sh: `` printf '%s [box-request] %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$*" >> "$LOG" 2>/dev/null ``
- log bin/box-ssh-probe.sh: `` echo "$(STAMP) box-ssh-probe: $*" >> "$LOG" ``
- log bin/box-watch.sh: `` echo "$(STAMP) box-watch: $*" >> "$LOG" ``
- log bin/builds-merged-sweep.sh: `` printf '%s %s\n' "$(stamp)" "$*" >> "$LOG" ``
- log bin/ci-batch-ledger.sh: `` echo "$(STAMP) $*" >> "$LOG" ; [ -n "$DRY" ] && echo "$*" ; return 0 ``
- log bin/ci-batch-red-report.sh: `` if [ -n "$DRY$CAUSES" ] ; then echo "$*" ; else echo "$(STAMP) $*" >> "$LOG" 2>/dev/null ; fi ; return 0 ``
- log bin/ci-minutes-watch.sh: `` echo "$(STAMP) $*" >> "$LOG" ; [ -n "$DRY" ] && echo "$*" ; return 0 ``
- log bin/ci-nightly-full.sh: `` echo "$(date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG" ``
- log bin/ci-shard-watch.sh: `` echo "$(date -u -d "@$NOW" '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG" ; [ -n "$DRY" ] && echo "$*" ; return 0 ``
- log bin/claude-cli-pin.sh: `` local l ; l="$(date -u '+%Y-%m-%d %H:%M:%SZ') [claude-cli-pin] $VERB: $*" ; echo "$l" ; echo "$l" >> "$LOG" 2>/dev/null ``
- log bin/claude-cli-smoke.sh: `` echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') [$BOX] $*" >> "$LOG" 2>/dev/null ``
- log bin/cli-update.sh: `` echo "$(STAMP) [$BOX] $*" >> "$LOG" ``
- log bin/conflict-hotspots-fleet.sh: `` echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*" >> "$LOG" ``
- log bin/console-pages-deploy.sh: `` echo "$(STAMP) console-pages: $*" ``
- log bin/console-postmerge-qa.sh: `` echo "$(STAMP) console-postmerge-qa: $*" ``
- log bin/console-preview-deploy.sh: `` echo "$(STAMP) console-preview: $*" ``
- log bin/disk-guard.sh: `` printf '%s %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$*" >> "$LOG" 2>/dev/null ``
- log bin/envelope-consume.sh: `` printf '%s envelope-consume %s %s\n' "$(date -u +%FT%TZ)" "$ID" "$1" >> "$LOG" 2>/dev/null ``
- log bin/fleet-slo.sh: `` echo "$(STAMP) $*" >> "$LOG" ``
- log bin/fleet-version-check.sh: `` echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*" >> "$LOG" ``
- log bin/fly-dispatch.sh: `` echo "$(STAMP) [fly-dispatch${1:+/$1}] ${2:-$1}" ``
- log bin/fly-provision.sh: `` echo "$(STAMP) [fly-provision/$PROJECT] $*" ``
- log bin/harness-sync-timer.sh: `` echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') harness-sync-timer: $*" >> "$LOG" ``
- log bin/hotspot-split-ticket.sh: `` echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*" >> "$LOG" ``
- log bin/human-gate-reask.sh: `` printf '%s human-gate-reask: %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LOG" 2>/dev/null ``
- log bin/human-gate-sweep.sh: `` printf '%s human-gate-sweep: %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LOG" 2>/dev/null ``
- log bin/issue-state-ledger.sh: `` echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG" ``
- log bin/lane-reaper.sh: `` echo "$(STAMP) $*" >> "$LOG" ``
- log bin/lane-reprobe.sh: `` echo "$(utc "$(date +%s)") $*" >> "$LOG" ``
- log bin/launch-fastpath.sh: `` echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') [$project] $*" >> "$LOG" ``
- log bin/lead-review-land.sh: `` mkdir -p "$H/logs" 2>/dev/null ; echo "$(STAMP) $*" >> "$LOG" ``
- log bin/lead-review-precision.sh: `` mkdir -p "$H/logs" 2>/dev/null ; echo "$(STAMP) $*" >> "$LOG" ``
- log bin/lead-review.sh: `` mkdir -p "$H/logs" 2>/dev/null ; echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG" ``
- log bin/log-freshness.sh: `` printf '%s %s\n' "$(iso "$NOW")" "$*" >> "$LOG" ``
- log bin/main-red-bisect.sh: `` echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*" >> "$LOG" ``
- log bin/main-red-breaker.sh: `` echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*" >> "$LOG" ``
- log bin/main-red-detector.sh: `` echo "$(STAMP) $*" >> "$LOG" ; [ "$EXPLAIN" = 1 ] && echo "$*" ; return 0 ``
- log bin/main-red-pr-pair.sh: `` echo "$(STAMP) $*" >> "$LOG" ; [ "$EXPLAIN" = 1 ] && echo "$*" ; return 0 ``
- log bin/needs-sweep.sh: `` printf '%s %s\n' "$TS" "$*" >> "$LOG" ``
- log bin/onboard-canary.sh: `` printf '%s %s\n' "$(iso "$NOW")" "$*" >> "$LOG" ``
- log bin/orgo-state.sh: `` printf '%s [orgo-state] %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$*" >> "$LOG" ``
- log bin/orphan-reconcile.sh: `` echo "$(STAMP) [$PROJECT] $*" >> "$LOG" ``
- log bin/outcome-check.sh: `` echo "$(STAMP) $*" >> "$LOG" ; [ -n "$DRY" ] && echo "$*" ; return 0 ``
- log bin/pm-flesh.sh: `` printf '%s [%s] %s\n' "$(date -u +%FT%TZ)" "$P" "$*" >> "$LOG" ``
- log bin/pm-groom.sh: `` printf '%s [%s] %s\n' "$(date -u +%FT%TZ)" "$P" "$*" >> "$LOG" ``
- log bin/pool-tick-summary.sh: `` echo "$(STAMP) pool-tick-summary: $*" >> "$LOG" ``
- log bin/pr-state-reconcile.sh: `` mkdir -p "$H/logs" 2>/dev/null ; echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG" ``
- log bin/prequeue-learned.sh: `` echo "$(STAMP) $*" >> "$LOG" 2>/dev/null ; return 0 ``
- log bin/prompt-render.sh: `` echo "$(STAMP) prompt-render: $*" >> "$LOG" ``
- log bin/prr-sweep.sh: `` mkdir -p "$H/logs" 2>/dev/null ; echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG" ``
- log bin/registry-sync.sh: `` echo "$(STAMP) $*" >> "$LOG" 2>/dev/null ; return 0 ``
- log bin/replan-check.sh: `` echo "$(STAMP) [$P/$KEY] REPLAN $*" >> "$BUILD/pipeline.log" ``
- log bin/restore-lab.sh: `` printf '%s [restore-lab] %s\n' "$(now)" "$*" >> "$LOG" ``
- log bin/review-disprove-report.sh: `` echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') [review-disprove-report] $*" >> "$LOG" ``
- log bin/review-mode-expire.sh: `` printf '%s %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$*" >> "$LOG" ``
- log bin/rule-adopt.sh: `` mkdir -p "$H/logs" 2>/dev/null ; echo "$(STAMP) $*" >> "$LOG" ``
- log bin/selection-gate-prime.sh: `` if [ "$DRY" = 1 ] ; then echo "selection-gate-prime: $*" >&2 ; return 0 ; fi ; echo "$(date -u '+%Y-%m-%d %H:%M:%SZ')... ``
- log bin/stack-launch.sh: `` printf '%s [%s] %s\n' "$TS" "$PROJECT" "$*" >> "$HARNESS/logs/$PROJECT.log" 2>/dev/null ``
- log bin/staff-dispatcher-lever.sh: `` printf '%s %s\n' "$(nowiso)" "$*" >> "$LOG" ``
- log bin/staff-outcomes.sh: `` printf '%s %s\n' "$(nowiso)" "$*" >> "$LOG" ``
- log bin/staff.sh: `` printf '%s agent=%s %s\n' "$(nowiso)" "${AGENT:-all}" "$*" >> "$LOG" ``
- log bin/standby-verify.sh: `` printf '%s [standby-verify] %s\n' "$(now)" "$*" >> "$LOG" ``
- log bin/tailscaled-watchdog.sh: `` printf '%s %s %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$(hostname 2>/dev/null)" "$*" >> "$LOG" 2>/dev/null ``
- log bin/testhost-tick.sh: `` mkdir -p "$H/logs" 2>/dev/null || return 0 ; printf '%s testhost-tick: %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$*" ... ``
- log bin/unblock-metrics.sh: `` printf '%s %s\n' "$(date -u -d "@$NOW" +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG" ``
- log bin/unblock-reply.sh: `` printf '%s [unblock-reply] %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$*" >> "$LOG" 2>/dev/null ``
- log bin/web-task.sh: `` mkdir -p "$H/logs" 2>/dev/null ; echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') [$P/$KEY] $*" >> "$H/logs/web-task.log" 2>/de... ``
- say bin/agent-transcripts-clean.sh: `` printf '%s [agent-transcripts] %s\n' "$NOW" "$*" >> "$LOG" ``
- say bin/alerts-merge-resolve.sh: `` if [ "$DRY" = 1 ] ; then echo "merge-resolve: $*" ; else echo "$(STAMP) merge-resolve: $*" >> "$LOG" ; fi ``
- say bin/audit-install.sh: `` mkdir -p "$H/logs" 2>/dev/null ; echo "$(STAMP) audit-install: $*" >> "$LOG" ``
- say bin/audit-tail.sh: `` mkdir -p "$H/logs" 2>/dev/null ``
- say bin/batch-resolve.sh: `` echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') [$PROJECT] $*" >> "$LOG" ``
- say bin/board-closeout.sh: `` echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') [closeout/$PROJECT/$KEY] $*" >&2 ``
- say bin/box-chat.sh: `` mkdir -p "$HARNESS/logs" ; echo "$(STAMP) [box-chat] $*" >> "$LOG" ``
- say bin/box-housekeeping.sh: `` printf '%s [box-housekeeping] %s\n' "$NOW" "$*" >> "$LOG" ``
- say bin/box-lists-check.sh: `` FINDINGS="$FINDINGS$*"$'\n' ``
- say bin/break-it-probe.sh: `` printf 'break-it-probe: %s\n' "$*" ``
- say bin/ci-merge-reuse.sh: `` printf '%s\n' "$1" ; [ -n "$SUMMARY" ] && printf '%s\n' "$1" >> "$SUMMARY" ; return 0 ``
- say bin/clock-sync.sh: `` mkdir -p "$H/logs" 2>/dev/null ``
- say bin/deploy-rollback-board.sh: `` echo "$(STAMP) [$PROJECT] deploy-rollback-board: $*" ``
- say bin/disk-clean-full.sh: `` printf '%s [disk-clean-full] %s\n' "$NOW" "$*" >> "$LOG" ``
- say bin/disk-clean-stages.sh: `` printf '%s [disk-clean-stages] %s\n' "$NOW" "$*" >> "$LOG" ``
- say bin/disk-clean.sh: `` printf '%s [disk-clean] %s\n' "$NOW" "$*" >> "$LOG" ``
- say bin/doorbell-coverage-check.sh: `` [ "$QUIET" = 1 ] || printf '%s\n' "$*" ``
- say bin/ensure-box-gh-app-default.sh: `` echo "gh-app-default: $*" ``
- say bin/env-diff.sh: `` mkdir -p "$H/logs" 2>/dev/null ``
- say bin/flaky-tier.sh: `` printf '  %s\n' "$*" >> "$LOG" ; printf '  %s\n' "$*" >&3 ``
- say bin/flow-agent.sh: `` echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') $*" >> "$H/logs/flow-agent.log" ``
- say bin/fly-dispatch.sh: `` echo "$(STAMP) [fly-dispatch/${1:-}] ${2:-}" | tee -a "$DLOG" >&2 ``
- say bin/fly-idle-check.sh: `` echo "$(STAMP) $*" >> "$LOG" 2>/dev/null ``
- say bin/fly-idle-reaper.sh: `` echo "$(STAMP) $*" >> "$LOG" 2>/dev/null ``
- say bin/fly-onboard.sh: `` printf '%s\n' "$*" ; printf '%s [fly-onboard/%s] %s\n' "$(STAMP)" "$P" "$*" >> "$LOG" ``
- say bin/fly-pool-rows-parity.sh: `` echo "$(STAMP) [pool-parity] $*" >> "$LOG" ``
- say bin/fly-pool.sh: `` echo "$(STAMP) [pool/$P] $*" >> "$LOG" ``
- say bin/fly-results-ingest.sh: `` echo "$(STAMP) [fly-ingest/${1:-}] ${2:-}" | tee -a "$DLOG" >&2 ``
- say bin/fly-trial-kill.sh: `` echo "$(STAMP) [fly-kill] $*" ``
- say bin/gh-cache-sweep.sh: `` echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG" 2>/dev/null ``
- say bin/gh-pat-charge-alert.sh: `` echo "$(STAMP) $*" >> "$LOG" 2>/dev/null ``
- say bin/gh-quota-sustained-alert.sh: `` echo "$(STAMP) $*" >> "$LOG" 2>/dev/null ``
- say bin/greenfield.sh: `` printf '\033[1m== %s ==\033[0m\n' "$*" ``
- say bin/grok-envelope-probe.sh: `` echo "grok-envelope-probe: $*" ``
- say bin/hub-move.sh: `` echo "$(STAMP) [hub-move] $*" ``
- say bin/internal-token-for.sh: `` local FLAG="$HR/flags/alerted-token-$P-$(date -u +%Y%m%d)" ; [ -f "$FLAG" ] && return ; mkdir -p "$HR/flags" "$HR/log... ``
- say bin/lane-checkpoint.sh: `` [ -n "$BUILD" ] && [ -d "$BUILD" ] && echo "$(STAMP) [$TAG] CHECKPOINT $*" >> "$BUILD/pipeline.log" ; return 0 ``
- say bin/lane-wake-calendar.sh: `` mkdir -p "$H/logs" 2>/dev/null ; printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "lane-wake-calendar $*" >> "$LOG... ``
- say bin/mc-keyed-pool.sh: `` mkdir -p "$H/logs" 2>/dev/null ; echo "$(STAMP) [mc-keyed-pool] $*" >> "$LOG" ``
- say bin/merge-conductor-backstop.sh: `` printf '%s merge-conductor-backstop: %s\n' "$(date -u '+%F %T')Z" "$*" ``
- say bin/merge-conductor-wake.sh: `` mkdir -p "$HARNESS/logs" 2>/dev/null ; echo "$(STAMP) [merge-conductor-wake] $1" >> "$LOG" ``
- say bin/metrics-collect.sh: `` mkdir -p "$HARNESS/logs" 2>/dev/null ; echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG" ``
- say bin/model-route-gap-check.sh: `` [ "$QUIET" = 1 ] || printf '%s\n' "$*" ``
- say bin/orc-monitor.sh: `` mkdir -p "$H/logs" 2>/dev/null ; printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >> "$LOG" 2>/dev/null ; ret... ``
- say bin/orchestrate.sh: `` local text="$1" ; [ "$TG_OK" = 1 ] || return 0 ; text=$(printf '%s' "$text" | sed -e 's/^#\{1,4\} //' -e 's/^\* /- /'... ``
- say bin/overlap-guard.sh: `` mkdir -p "$HARNESS/logs" 2>/dev/null ; echo "$(STAMP) [$PROJECT/$KEY] $*" >> "$LOG" ``
- say bin/planned-files-cheap.sh: `` printf '%s [%s/%s] planned-files-cheap: %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$PROJECT" "$KEY" "$1" >> "$LOG" 2>/... ``
- say bin/pm-flesh-launch.sh: `` local rc="$1" prog="$2" ; shift 2 ; jq -nc "$@" "$prog" ; exit "$rc" ``
- say bin/pm-flesh.sh: `` printf 'pm-flesh: %s\n' "$*" >&2 ``
- say bin/pool-budget.sh: `` mkdir -p "$H/logs" 2>/dev/null ; printf '%s [pool-budget/%s] %s\n' "$(date -u '+%F %TZ')" "$1" "$2" >> "$LOG" ``
- say bin/pool-state-paths-lint.sh: `` echo "pool-state-paths: $*" >&2 ``
- say bin/pool-wake-poll.sh: `` mkdir -p "$H/logs" 2>/dev/null ; printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "pool-wake-poll $*" >> "$LOG" 2>... ``
- say bin/postmerge-qa.sh: `` echo "$(STAMP) [$P] $*" >> "$LOG" ``
- say bin/pr-url-reconcile.sh: `` printf '%s [pr-url-reconcile] %s\n' "$(STAMP)" "$*" >> "$LOG" ``
- say bin/rebase-train-ahead.sh: `` mkdir -p "$HARNESS/logs" 2>/dev/null ; echo "$(STAMP) [rebase-train-ahead${1:+/$1}] ${2:-$1}" >> "$LOG" ``
- say bin/repair-on-push.sh: `` mkdir -p "$HARNESS/logs" 2>/dev/null ; echo "$(STAMP) [repair-on-push] $1" >> "$LOG" ``
- say bin/restore-drill.sh: `` printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LOG" ``
- say bin/roadmap-render.sh: `` log "$*" ; echo "$*" ``
- say bin/rule-recur.sh: `` echo "rule-recur: $*" ``
- say bin/security-audit-launch.sh: `` local rc="$1" prog="$2" ; shift 2 ; jq -nc "$@" "$prog" ; exit "$rc" ``
- say bin/security-updates-ensure.sh: `` echo "$1" ; echo "$(STAMP) $1" >> "$LOG" 2>/dev/null ``
- say bin/served-sha-watch.sh: `` echo "$(STAMP) $*" >> "$LOG" 2>/dev/null ``
- say bin/size-remeasure.sh: `` if [ "$DRY" = 1 ] ; then printf '%s\n' "$1" ; else printf '%s %s\n' "$(iso "$NOW")" "$1" >> "$LOG" ; fi ``
- say bin/stale-build-reaper.sh: `` mkdir -p "$HARNESS/logs" ; echo "$(STAMP) [reaper] $*" >> "$LOG" ``
- say bin/state-backup.sh: `` mkdir -p "$H/logs" 2>/dev/null ; printf '%s [state-backup] %s\n' "$(stamp)" "$*" >> "$LOG" ``
- say bin/state-drain.sh: `` [ "$MODE" = report ] && return 0 ; printf '%s %s\n' "$NOW" "$*" >> "$LOG" ``
- say bin/state-paths-guard.sh: `` echo "STATE-PATHS-GUARD: $*" ``
- say bin/stranded-watch.sh: `` echo "$(STAMP) [stranded-watch] $*" >> "$LOG" ``
- say bin/sweep-stale-builds.sh: `` mkdir -p "$HARNESS/logs" ; echo "$(STAMP) [sweep] $*" >> "$LOG" ``
- say bin/testhost-tick.sh: `` log "$*" ; echo "testhost-tick: $*" ``
- say bin/tmp-sweep.sh: `` printf '%s %s\n' "$NOW" "$*" >> "$LOG" ``
- say bin/tmpfs-ensure.sh: `` local l ; l="$(date -u +%Y-%m-%dT%H:%M:%SZ) tmpfs-ensure$([ "$DRY" = 1 ] && printf ': dry-run') $*" ; printf '%s\n' "... ``
- say bin/triage-family-scripts.sh: `` echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') triage pass: REGISTRY $*" >&2 ``
- say bin/untriaged-wake.sh: `` echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') untriaged-wake $*" >> "$LOG" ``
- say bin/vendor-spend-pull.sh: `` echo "$(STAMP) vendor-spend: $*" >> "$LOG" 2>/dev/null ``
- die bin/always-eject-report.sh: `` echo "always-eject-report: $1" >&2 ; exit "${2:-1}" ``
- die bin/box-lists-check.sh: `` echo "box-lists-check: $*" >&2 ``
- die bin/ci-shellcheck.sh: `` echo "ci-shellcheck: $*" >&2 ``
- die bin/conflict-hotspots.sh: `` echo "conflict-hotspots: $1" >&2 ; exit "$2" ``
- die bin/ensure-box-gh-app-default.sh: `` echo "gh-app-default: $*" >&2 ; exit 1 ``
- die bin/feature-map-draft.sh: `` echo "feature-map-draft: $2" >&2 ; alert "$2" ; return "$1" ``
- die bin/fly-api.sh: `` echo "fly-api/$PROJECT FATAL: $*" >&2 ; exit 1 ``
- die bin/fly-envbundle.sh: `` echo "fly-envbundle/$PROJECT FATAL: $*" >&2 ; exit 1 ``
- die bin/fly-provision.sh: `` echo "$(STAMP) [fly-provision/$PROJECT] FATAL: $*" >&2 ; exit 1 ``
- die bin/harness-ctl.sh: `` echo "harness-ctl: $*" >&2 ``
- die bin/hub-load-report.sh: `` echo "hub-load-report: $1" >&2 ; usage >&2 ``
- die bin/lead-verdict.sh: `` echo "lead-verdict: $*" >&2 ; exit 1 ``
- die bin/machine-enroll.sh: `` echo "machine-enroll: $*" >&2 ; exit 1 ``
- die bin/pause.sh: `` echo "pause: $*" >&2 ``
- die bin/port-to-cromford.sh: `` local rc="$1" ; shift ; echo "port-to-cromford: $*" >&2 ; exit "$rc" ``
- die bin/prequeue-ledger.sh: `` echo "prequeue-ledger: $*" >&2 ; exit 125 ``
- die bin/prompt-eval.sh: `` echo "prompt-eval: $*" >&2 ``
- die bin/protected-setting.sh: `` echo "protected-setting: $*" >&2 ; exit 1 ``
- die bin/publish-share.sh: `` echo "publish-share: $*" >&2 ``
- die bin/qa-personas.sh: `` printf '%s: %s\n' "$SELF" "$1" >&2 ; exit 1 ``
- die bin/registry-seed.sh: `` echo "registry-seed: $*" >&2 ``
- die bin/registry.sh: `` echo "registry: $*" >&2 ``
- die bin/render-split.sh: `` local rc="$1" ; shift ; printf 'render-split: %s\n' "$*" >&2 ; exit "$rc" ``
- die bin/review-mode.sh: `` echo "review-mode: $*" >&2 ; exit "${RC_DIE:-2}" ``
- die bin/test-trace-safety.sh: `` echo "CHECK-ERROR $SELF_NAME: $*" >&2 ``
- die bin/trap-eval.sh: `` echo "trap-eval: $*" >&2 ``
- die bin/up10-lane.sh: `` echo "$(STAMP) [up10] $*" >> "$ALERTS" ; echo "up10-lane: $*" >&2 ``

### Not written, and why

The codemod refused these on purpose (docs/notes/2026-11-28-BH-10695-std-library.md, "For waves 2 to 5"). Some hold a body identical to std. This PR converts none of them by hand. The reason for each status is the codemod's own (bin/std-codemod.sh header):

- `nested`: an indented definition (inside if, function or ||).
- `unresolved-source <n>`: line <n> sources a file the codemod cannot resolve, so it cannot prove the write keeps the binding.
- `no-source-form`: the file has no lib source line to copy the form from.

#### STAMP unresolved-source (44)

- `bin/alert-triage.sh` line 22
- `bin/alerts-groom.sh` line 16
- `bin/alerts-medic.sh` line 21
- `bin/alerts-merge-resolve.sh` line 43
- `bin/alerts-resolve-closed-prs.sh` line 37
- `bin/audit-install.sh` line 53
- `bin/blocked-resolver.sh` line 232
- `bin/box-chat.sh` line 42
- `bin/box-watch.sh` line 100
- `bin/clock-sync.sh` line 52
- `bin/commented-mirror.sh` line 32
- `bin/cost-reconcile.sh` line 43
- `bin/cost-rows-push.sh` line 124
- `bin/decompose-parent-close.sh` line 87
- `bin/deploy-kind-resolve.sh` line 25
- `bin/deploy-train.sh` line 15
- `bin/env-diff.sh` line 51
- `bin/extra-usage-track.sh` line 79
- `bin/flaky-detect.sh` line 57
- `bin/flaky-quarantine.sh` line 29
- `bin/fly-idle-check.sh` line 58
- `bin/fly-idle-reaper.sh` line 146
- `bin/fly-pool.sh` line 75
- `bin/gh-pat-charge-alert.sh` line 58
- `bin/gh-quota-sustained-alert.sh` line 54
- `bin/lander.sh` line 18
- `bin/lead-review-land.sh` line 203
- `bin/lead-review-precision.sh` line 51
- `bin/locks-mint-digest.sh` line 10
- `bin/merge-queue.sh` line 25
- `bin/merged-ticket-advance.sh` line 150
- `bin/pr-owner-sweep.sh` line 141
- `bin/registry-sync.sh` line 48
- `bin/review-autopilot.sh` line 130
- `bin/review-rescue.sh` line 121
- `bin/rule-adopt.sh` line 39
- `bin/run-decompose.sh` line 105
- `bin/security-scan.sh` line 14
- `bin/served-sha-watch.sh` line 54
- `bin/stale-build-reaper.sh` line 68
- `bin/sweep-stale-builds.sh` line 44
- `bin/untriaged-digest.sh` line 17
- `bin/vendor-spend-pull.sh` line 78
- `bin/watchdog-poll.sh` line 11

#### STAMP no-source-form (93)

- `bin/agent-call.sh`
- `bin/apply-migrations.sh`
- `bin/board-invariants.sh`
- `bin/box-self-report.sh`
- `bin/cache-hit-report.sh`
- `bin/claude-auth-check.sh`
- `bin/codegraph-harness-index.sh`
- `bin/console-pages-deploy.sh`
- `bin/console-postmerge-qa.sh`
- `bin/cost-caps-seed-sync.sh`
- `bin/cost-rollup.sh`
- `bin/data-lane-apply.sh`
- `bin/deploy-rollback-board.sh`
- `bin/deploy-verify.sh`
- `bin/dns-guard.sh`
- `bin/docs-sync.sh`
- `bin/doorbell-coverage-check.sh`
- `bin/dora-digest.sh`
- `bin/draft-proposal.sh`
- `bin/feature-map-draft.sh`
- `bin/fetch-log.sh`
- `bin/fleet-propagate.sh`
- `bin/fleet-slo.sh`
- `bin/fly-dispatch.sh`
- `bin/fly-onboard.sh`
- `bin/fly-pool-rollout.sh`
- `bin/fly-provision.sh`
- `bin/fly-results-ingest.sh`
- `bin/gh-token.sh`
- `bin/guardrail-promote.sh`
- `bin/harness-sync.sh`
- `bin/healthcheck.sh`
- `bin/hotfix-after-deploy.sh`
- `bin/iron-law-arm.sh`
- `bin/jobs-watchdog.sh`
- `bin/lane-checkpoint.sh`
- `bin/lane-reaper.sh`
- `bin/lane-snapshot-publish.sh`
- `bin/lookback.sh`
- `bin/main-red-detector.sh`
- `bin/main-red-pr-pair.sh`
- `bin/mc-keyed-pool.sh`
- `bin/merge-conductor-wake.sh`
- `bin/merge-sweep.sh`
- `bin/mergify-sync.sh`
- `bin/migration-autopilot.sh`
- `bin/model-prices-deploy-sync.sh`
- `bin/model-prices-sync.sh`
- `bin/model-route-gap-check.sh`
- `bin/oauth-refresh.sh`
- `bin/orc-job.sh`
- `bin/orchestrator-burn.sh`
- `bin/orphan-reconcile.sh`
- `bin/outcome-metrics.sh`
- `bin/overlap-guard.sh`
- `bin/pipeline-health.sh`
- `bin/post-merge-verify.sh`
- `bin/post-proposal.sh`
- `bin/postmerge-qa.sh`
- `bin/product-cmd.sh`
- `bin/prompt-eval.sh`
- `bin/prompt-render.sh`
- `bin/qa-unbanned.sh`
- `bin/qa-wiring-sweep.sh`
- `bin/quiesce-for-resize.sh`
- `bin/rebase-train-ahead.sh`
- `bin/rebase-train.sh`
- `bin/registry-export.sh`
- `bin/registry-fields-sync.sh`
- `bin/repair-on-push.sh`
- `bin/replan-check.sh`
- `bin/review-prs.sh`
- `bin/review-tighten.sh`
- `bin/rule-miner.sh`
- `bin/rules-drift-check.sh`
- `bin/run-build.sh`
- `bin/run-preplan.sh`
- `bin/run-product.sh`
- `bin/security-updates-ensure.sh`
- `bin/stale-owed-tickets.sh`
- `bin/stranded-watch.sh`
- `bin/sync-agent-rules.sh`
- `bin/sync-skills.sh`
- `bin/tickets-snapshot-push.sh`
- `bin/triage-shard.sh`
- `bin/untriaged-sweep.sh`
- `bin/up10-lane.sh`
- `bin/update-model-prices.sh`
- `bin/update-runners.sh`
- `bin/vercel-deploy-snapshot.sh`
- `bin/wake-loop.sh`
- `bin/watchdog-responder.sh`
- `bin/with-job.sh`

#### log nested (2)

- `bin/heartbeat-reaper.sh`
- `bin/registry-export.sh`

#### log unresolved-source (9)

- `bin/archie-tg-send.sh` line 46
- `bin/archie.sh` line 124
- `bin/component-watch.sh` line 87
- `bin/lesson-classify.sh` line 59
- `bin/lesson-measure.sh` line 66
- `bin/lesson-propose.sh` line 62
- `bin/roadmap-file.sh` line 56
- `bin/roadmap-issue-sync.sh` line 46
- `bin/roadmap-render.sh` line 59

#### say nested (2)

- `bin/orphan-reconcile.sh`
- `bin/review-rescue.sh`

#### say unresolved-source (2)

- `bin/blocked-resolver.sh` line 232
- `bin/pr-owner-sweep.sh` line 141

#### say no-source-form (3)

- `bin/dora-digest.sh`
- `bin/fly-pool-rollout.sh`
- `bin/wake-loop.sh`

#### die nested (1)

- `bin/render-crontab.sh`

### Second run

A second `--write` pass of the four helpers, on the branch after the first pass:

```
std-codemod: STAMP bin identical=0 differs=14 nested=0 multiple=0 shadow=0 unresolved=44 no-form=93 written=0
std-codemod: log bin identical=0 differs=75 nested=2 multiple=0 shadow=0 unresolved=9 no-form=0 written=0
std-codemod: say bin identical=0 differs=75 nested=2 multiple=0 shadow=0 unresolved=2 no-form=3 written=0
std-codemod: die bin identical=0 differs=27 nested=1 multiple=0 shadow=0 unresolved=0 no-form=0 written=0
```

It wrote 0 files. The T5 run after the commit is in the PR body.
