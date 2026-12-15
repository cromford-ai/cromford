# BH-11172: break-it sample of tests/*.sh (BH-10689, slice C2)

- Head: d67c5074dfd9 (contains main 2ca7332ec). This is the head the sample ran on, not the PR head: main merges and the review-fix round (usage line, rc 137 as could-not-run) landed after it. The population (3962 = 3967 suites minus the 6 C1 pins plus this PR's suite) still matches the PR head.
- Seed: BH-10689, SUITE_BREAK_SAMPLE_PCT=5, population tests/*.sh minus the 6 C1 source-text pins
- Command: `bin/suite-break-sample.sh run --out <build-dir>/break-sample.tsv` (repeated until 199 of 199 rows), then `bin/suite-break-sample.sh table --in <build-dir>/break-sample.tsv` (rc 0)
- Date: 2026-12-15 (run as nobody in a snapshot of the head; SUITE_BREAK_TIMEOUT_S=120)

| suite | break | result |
| --- | --- | --- |
| tests/fly-images.bh-2523-test.sh | bin/llm-sites-build.sh: exit-0 stub | passes-broken |
| tests/ci-flake-classify.bh-636-test.sh | bin/lib/gh-pr-list.sh: emptied (no functions) | fails-as-expected |
| tests/cli-update-pin.bh-9977-test.sh | bin/jobs-client.sh: exit-0 stub | fails-as-expected |
| tests/starved-ready-ticket-alarm.bh-3970-test.sh | bin/lib/starved-ready.sh: emptied (no functions) | fails-as-expected |
| tests/fly-image-build-probe-test.sh | bin/lib/cli-version.sh: emptied (no functions) | fails-as-expected |
| tests/lane-dedicated-placement.bh-7716-test.sh | bin/lib/mc/project-placement.sh: emptied (no functions) | fails-as-expected |
| tests/filers-dedupe-create.bh-11511-test.sh | bin/ci-nightly-full.sh: exit-0 stub | fails-as-expected |
| tests/stacked-child-onto-landed.bh-5234-test.sh | bin/lib/merge-conductor-lib.sh: emptied (no functions) | fails-as-expected |
| tests/mrb-act.bh-3685-test.sh | bin/lib/mrb-act.sh: emptied (no functions) | fails-as-expected |
| tests/gh-pr-list-test.sh | bin/lib/gh-pr-list.sh: emptied (no functions) | fails-as-expected |
| tests/prr-read-counter.bh-10211-test.sh | bin/lib/prr-shadow.sh: emptied (no functions) | fails-as-expected |
| tests/plan-overlap-touch.bh-5965-test.sh | bin/plan-overlap.sh: exit-0 stub | fails-as-expected |
| tests/archie-merge.bh-9212-test.sh | bin/archie-merge.sh: exit-0 stub | fails-as-expected |
| tests/ledger-archive-move.bh-6865-test.sh | bin/context-budgets-build.sh: exit-0 stub | fails-as-expected |
| tests/agent-call-fp-ledger.bh-9064-test.sh | bin/jobs-client.sh: exit-0 stub | baseline-red |
| tests/name-guard.bh-8918-test.sh | bin/name-guard.py: exit-0 stub | fails-as-expected |
| tests/orchestrate-queue-status.bh-5028-test.sh | bin/poll-commands.sh: exit-0 stub | fails-as-expected |
| tests/scope-trk-route.bh-8449-test.sh | bin/lib/rt/scope.sh: emptied (no functions) | fails-as-expected |
| tests/box-ops.bh-2518-test.sh | bin/box-ops.sh: exit-0 stub | fails-as-expected |
| tests/wake-deploy-drives-lanes.bh-1062-test.sh | bin/wake-loop.sh: exit-0 stub | fails-as-expected |
| tests/mc-ci-hung.bh-8417-test.sh | bin/lib/merge-conductor-lib.sh: emptied (no functions) | fails-as-expected |
| tests/blocked-resolver-discovery.bh-9029-test.sh | bin/blocked-resolver.sh: exit-0 stub | fails-as-expected |
| tests/lead-review-land-retry.bh-5773-test.sh | bin/lead-review-land.sh: exit-0 stub | fails-as-expected |
| tests/say-is-a-function-not-tts-test.sh | bin/lib/handoff-watch.sh: emptied (no functions) | fails-as-expected |
| tests/alerts-groom-ph-absent.bh-4056-test.sh | bin/alerts-supersede.py: exit-0 stub | fails-as-expected |
| tests/queue-sweep-dead-tickets.bh-9818-test.sh | bin/queue-line-drop.sh: exit-0 stub | fails-as-expected |
| tests/vercel-snapshot-push-host.bh-8545-test.sh | bin/vercel-deploy-snapshot.sh: exit-0 stub | fails-as-expected |
| tests/guardrail-promote-test.sh | bin/guardrail-promote.sh: exit-0 stub | fails-as-expected |
| tests/state-backup-lowpri.bh-6173-test.sh | bin/state-backup.sh: exit-0 stub | fails-as-expected |
| tests/mc-land-rebase-skip.bh-8021-test.sh | bin/lib/merge-conductor-lib.sh: emptied (no functions) | fails-as-expected |
| tests/test-determinism-lint.bh-1248-test.sh | bin/test-determinism-lint.sh: exit-0 stub | fails-as-expected |
| tests/prod-red-owner-mail.bh-8894-test.sh | bin/vercel-deploy-snapshot.sh: exit-0 stub | fails-as-expected |
| tests/sentry-report.bh-5617-test.sh | bin/lib/sentry-report.sh: emptied (no functions) | fails-as-expected |
| tests/claims-cross-box.bh-5002-test.sh | bin/plan-overlap.sh: exit-0 stub | fails-as-expected |
| tests/onboard-box-dedicated.bh-7939-test.sh | bin/lib/onboard-stations.sh: emptied (no functions) | fails-as-expected |
| tests/merge-conductor-e2e-red-hold.bh-9071-test.sh | bin/merge-conductor.d/bh-9071-e2e-red-hold.sh: exit-0 stub | fails-as-expected |
| tests/mc-backstop-unchanged-skip.bh-8310-test.sh | bin/merge-conductor-backstop.sh: exit-0 stub | fails-as-expected |
| tests/stuck-work.bh-3781-test.sh | bin/stuck-work.sh: exit-0 stub | fails-as-expected |
| tests/claude-auth.bh-9334-test.sh | bin/lib/claude-auth.sh: emptied (no functions) | fails-as-expected |
| tests/served-sha-alert.bh-4937-test.sh | bin/lane-alert.sh: exit-0 stub | fails-as-expected |
| tests/rt-split-layout-test.sh | bin/lib/triage-shards-lib.sh: emptied (no functions) | fails-as-expected |
| tests/conductor-claimed-page.bh-3630-test.sh | bin/lib/merge-conductor-lib.sh: emptied (no functions) | fails-as-expected |
| tests/mergify-flake-fix-queue.bh-7279-test.sh | bin/mergify-template.sh: exit-0 stub | fails-as-expected |
| tests/web-session-cli.bh-7597-test.sh | bin/lib/web-session.sh: emptied (no functions) | baseline-red |
| tests/review-dedupe-lanes.bh-3940-test.sh | bin/lib/review-model.sh: emptied (no functions) | fails-as-expected |
| tests/token-callers.bh-1955-test.sh | bin/triage-gate.sh: exit-0 stub | fails-as-expected |
| tests/evidence-block.bh-535-test.sh | bin/evidence-summary.sh: exit-0 stub | fails-as-expected |
| tests/pipeline-health-tmp-guard-test.sh | bin/pipeline-health.sh: exit-0 stub | fails-as-expected |
| tests/lookback-followup.bh-3691-test.sh | bin/lib/lookback-followup.sh: emptied (no functions) | fails-as-expected |
| tests/lead-review-fly-placement.bh-8027-test.sh | bin/lib/queue-row-job.sh: emptied (no functions) | fails-as-expected |
| tests/render-cron.bh-1185-test.sh | bin/render-cron.sh: exit-0 stub | timeout |
| tests/fleet-status-harness-head.bh-2529-test.sh | bin/fleet-conf.sh: exit-0 stub | fails-as-expected |
| tests/run-rollout.bh-984-test.sh | bin/run-rollout.sh: exit-0 stub | fails-as-expected |
| tests/alerts-claims.bh-1071-test.sh | bin/alerts-medic.sh: exit-0 stub | fails-as-expected |
| tests/test-determinism-lint.bh-1901-test.sh | bin/test-determinism-lint.sh: exit-0 stub | fails-as-expected |
| tests/flaky-parse-harness.bh-3686-test.sh | bin/lib/flaky.sh: emptied (no functions) | fails-as-expected |
| tests/block-gate-lib-test.sh | bin/lib/block-gate.sh: emptied (no functions) | fails-as-expected |
| tests/mc-eject-handoff.bh-11152-test.sh | bin/lib/mc-eject-cause.sh: emptied (no functions) | fails-as-expected |
| tests/scratch-closure-lint-grace.bh-4632-test.sh | bin/lanes-build.sh: exit-0 stub | fails-as-expected |
| tests/shared-files.bh-10004-test.sh | bin/lib/stage-iron-laws.sh: emptied (no functions) | fails-as-expected |
| tests/pr-dep-gate-contract-test.sh | bin/lib/merge-conductor-lib.sh: emptied (no functions) | fails-as-expected |
| tests/repo-change-mark.bh-10218-test.sh | bin/lib/repo-change-mark.sh: emptied (no functions) | fails-as-expected |
| tests/video-fallback.bh-10112-test.sh | bin/ticket-video-context.sh: exit-0 stub | fails-as-expected |
| tests/cost-autohalt-publish.bh-2397-test.sh | bin/lib/cost-budget.sh: emptied (no functions) | fails-as-expected |
| tests/ci-test-tiers-db.bh-5653-test.sh | bin/llm-sites-build.sh: exit-0 stub | baseline-red |
| tests/prr-seen.bh-9937-test.sh | bin/lanes-build.sh: exit-0 stub | fails-as-expected |
| tests/scratch-install-closure.bh-4552-test.sh | bin/lib/file-children.sh: emptied (no functions) | fails-as-expected |
| tests/triage-noise-budget.bh-1168-test.sh | bin/lib/cost-row.sh: emptied (no functions) | passes-broken |
| tests/ci-batch-escalate-retired.bh-8649-test.sh | bin/lib/ci-batch-escalate.sh: emptied (no functions) | fails-as-expected |
| tests/lead-authority-ungoverned.bh-6695-test.sh | bin/lead-verdict.sh: exit-0 stub | fails-as-expected |
| tests/staff-quartermaster.bh-5564-test.sh | bin/jobs-client.sh: exit-0 stub | fails-as-expected |
| tests/pool-hold-yield.bh-6091-test.sh | bin/lib/hold.sh: emptied (no functions) | fails-as-expected |
| tests/doorbell-dead-letter.bh-9934-test.sh | bin/doorbell-coverage-check.sh: exit-0 stub | fails-as-expected |
| tests/decompose-extractor-failure.bh-1343-test.sh | bin/fleet-conf.sh: exit-0 stub | fails-as-expected |
| tests/triage-trigger-facts.bh-8933-test.sh | bin/lib/tracker.sh: emptied (no functions) | fails-as-expected |
| tests/mrb-contract.bh-3685-test.sh | bin/lib/mrb-probe.sh: emptied (no functions) | fails-as-expected |
| tests/triage-gate-self-comments.bh-2133-test.sh | bin/lanes-build.sh: exit-0 stub | fails-as-expected |
| tests/selection-gate-host-notes.bh-9047-test.sh | bin/selection-gate.sh: exit-0 stub | fails-as-expected |
| tests/gh-ledger-per-repo.bh-9933-test.sh | bin/gh-ledger-report.sh: exit-0 stub | fails-as-expected |
| tests/ci-health-contract.bh-2631-test.sh | bin/lib/d1-schema.sh: emptied (no functions) | fails-as-expected |
| tests/blocked-resolver-family.bh-1471-test.sh | bin/blocked-resolver.sh: exit-0 stub | fails-as-expected |
| tests/pr-snapshot-wakes.bh-6799-test.sh | bin/lanes-build.sh: exit-0 stub | passes-broken |
| tests/update-model-prices.bh-1361-test.sh | bin/alert-line.sh: exit-0 stub | fails-as-expected |
| tests/claude-cost-followups.bh-2603-test.sh | bin/llm-sites-build.sh: exit-0 stub | fails-as-expected |
| tests/codegraph-harness-index.bh-113-test.sh | bin/codegraph-harness-index.sh: exit-0 stub | fails-as-expected |
| tests/cost-caps-worker.bh-2564-test.sh | bin/llm-sites-build.sh: exit-0 stub | fails-as-expected |
| tests/verdict-latest.bh-9558-test.sh | bin/context-budgets-build.sh: exit-0 stub | fails-as-expected |
| tests/ci-plan-settings.bh-6838-test.sh | bin/ci-plan-settings.sh: exit-0 stub | fails-as-expected |
| tests/agent-call-own-account.bh-1657-test.sh | bin/agent-call.sh: exit-0 stub | fails-as-expected |
| tests/drain-doctor.bh-11225-test.sh | bin/drain-doctor.sh: exit-0 stub | fails-as-expected |
| tests/onboard-run-box.bh-7975-test.sh | bin/onboard-run.sh: exit-0 stub | fails-as-expected |
| tests/registry-seed-idempotent.bh-5649-test.sh | bin/registry-seed.sh: exit-0 stub | fails-as-expected |
| tests/ph-retract-closes-row.bh-4054-test.sh | bin/beat.sh: exit-0 stub | fails-as-expected |
| tests/ci-batch-red-causes.bh-9410-test.sh | bin/ci-batch-red-report.sh: exit-0 stub | fails-as-expected |
| tests/triage-queue-closed.bh-9286-test.sh | bin/queue-line-drop.sh: exit-0 stub | fails-as-expected |
| tests/fix-round-fly-placement.bh-8065-test.sh | bin/lanes-build.sh: exit-0 stub | timeout |
| tests/triage-gate-board-triage-comment.bh-3970-test.sh | bin/lib/board-creds.sh: emptied (no functions) | fails-as-expected |
| tests/overlap-read-mostly.bh-6299-test.sh | bin/overlap-schedule.sh: exit-0 stub | fails-as-expected |
| tests/render-rules-stages.bh-9048-test.sh | bin/render-rules.sh: exit-0 stub | fails-as-expected |
| tests/merge-sweep-identity.bh-800-test.sh | bin/merge-sweep.sh: exit-0 stub | fails-as-expected |
| tests/red-twice-causes.bh-10974-test.sh | bin/red-twice-causes.sh: exit-0 stub | fails-as-expected |
| tests/queue-client-test.sh | bin/jobs-client.sh: exit-0 stub | fails-as-expected |
| tests/cost-row-header.bh-2665-test.sh | bin/llm-sites-build.sh: exit-0 stub | fails-as-expected |
| tests/reconcile-prs-project-test.sh | bin/reconcile-prs.sh: exit-0 stub | fails-as-expected |
| tests/kill-not-failover-test.sh | bin/agent-call.sh: exit-0 stub | fails-as-expected |
| tests/triage-intake-jira.bh-7920-test.sh | bin/fleet-conf.sh: exit-0 stub | passes-broken |
| tests/schema-fragment-lint.bh-5788-test.sh | bin/lib/rules-pack-checks.sh: emptied (no functions) | fails-as-expected |
| tests/main-red-queue-arm-test.sh | bin/main-red-detector.sh: exit-0 stub | fails-as-expected |
| tests/br-rung-bound.bh-9952-test.sh | bin/blocked-resolver.sh: exit-0 stub | fails-as-expected |
| tests/lane-liveness.bh-7304-test.sh | bin/lib/lane-gate.sh: emptied (no functions) | fails-as-expected |
| tests/landing-direct.bh-6745-test.sh | bin/lib/mc/landing.sh: emptied (no functions) | fails-as-expected |
| tests/triage-spool-db.bh-2316-test.sh | bin/alert-triage.sh: exit-0 stub | fails-as-expected |
| tests/lead-verdict-same-head.bh-6548-test.sh | bin/lead-verdict.sh: exit-0 stub | fails-as-expected |
| tests/utilization-tickets.bh-3988-test.sh | bin/lanes-build.sh: exit-0 stub | fails-as-expected |
| tests/lanes-build-lib-files.bh-1937-test.sh | bin/lanes-build.sh: exit-0 stub | fails-as-expected |
| tests/fly-pool-spawn-reap.bh-8742-test.sh | bin/result-prefix-ok.sh: exit-0 stub | passes-broken |
| tests/onboard-builder-gate.bh-10544-test.sh | bin/onboard-canary.sh: exit-0 stub | fails-as-expected |
| tests/unblock-change-gate.bh-10197-test.sh | bin/lib/unblock/collectors/review.sh: emptied (no functions) | timeout |
| tests/ready-queue-scope.bh-4120-test.sh | bin/fleet-conf.sh: exit-0 stub | fails-as-expected |
| tests/overlap-siblings.bh-6374-test.sh | bin/sibling-serial.sh: exit-0 stub | fails-as-expected |
| tests/llm-build-lane.bh-2578-test.sh | bin/llm-sites-build.sh: exit-0 stub | fails-as-expected |
| tests/mergify-template.bh-1673-test.sh | bin/mergify-template.sh: exit-0 stub | fails-as-expected |
| tests/preplan-cadence-order.bh-2992-test.sh | bin/lib/preplan-lib.sh: emptied (no functions) | fails-as-expected |
| tests/test-impact-gate.bh-1554-test.sh | bin/test-impact-gate.sh: exit-0 stub | fails-as-expected |
| tests/switch-convert-pipeline.bh-2435-test.sh | bin/lib/lane-gate.sh: emptied (no functions) | fails-as-expected |
| tests/rules-stages-lint.bh-9048-test.sh | bin/render-rules.sh: exit-0 stub | passes-broken |
| tests/heartbeat-reaper.bh-638-test.sh | bin/heartbeat-reaper.sh: exit-0 stub | fails-as-expected |
| tests/generated-path-conflicts-test.sh | bin/lib/merge-conductor-lib.sh: emptied (no functions) | fails-as-expected |
| tests/gh-quota-credential.bh-4717-test.sh | bin/gh-token.sh: exit-0 stub | fails-as-expected |
| tests/rb-gates-fragments.bh-8957-test.sh | bin/lib/rb/gates.sh: emptied (no functions) | fails-as-expected |
| tests/cmd-machine-ctl.bh-6737-test.sh | bin/cmd-machine-ctl.sh: exit-0 stub | fails-as-expected |
| tests/pool-wait-gates.bh-9283-test.sh | bin/lib/defer-after-stop.sh: emptied (no functions) | fails-as-expected |
| tests/pr-gate-verbs.bh-4950-test.sh | bin/jobs-client.sh: exit-0 stub | fails-as-expected |
| tests/hot-files.bh-9925-test.sh | bin/hot-files.sh: exit-0 stub | fails-as-expected |
| tests/main-red-detector.bh-636-test.sh | bin/main-red-detector.sh: exit-0 stub | fails-as-expected |
| tests/vendor-budget.bh-7939-test.sh | bin/fly-pool-secrets-sync.sh: exit-0 stub | passes-broken |
| tests/ci-batch-red-report.bh-8267-test.sh | bin/ci-batch-red-report.sh: exit-0 stub | fails-as-expected |
| tests/suite-quarantine-nightly.bh-10649-test.sh | bin/lib/jobs/cost.sh: emptied (no functions) | fails-as-expected |
| tests/up10-remote-token-test.sh | bin/up10-lane.sh: exit-0 stub | fails-as-expected |
| tests/wake-pr-closed-retracts.bh-4055-test.sh | bin/lib/wake-class-pr-closed.sh: emptied (no functions) | fails-as-expected |
| tests/prequeue-reuse.bh-5572-test.sh | bin/merge-conductor.sh: exit-0 stub | timeout |
| tests/closeout-sweep.bh-11584-test.sh | bin/lib/triage-shards-lib.sh: emptied (no functions) | fails-as-expected |
| tests/daily-digest-read-cap.bh-6727-test.sh | bin/daily-digest.sh: exit-0 stub | fails-as-expected |
| tests/br-capped-block.bh-11152-test.sh | bin/blocked-resolver.sh: exit-0 stub | fails-as-expected |
| tests/gh-rest-quota.bh-1509-test.sh | bin/lib/gh-rest.sh: emptied (no functions) | fails-as-expected |
| tests/spend-alerts.bh-5526-test.sh | bin/spend-alerts.sh: exit-0 stub | fails-as-expected |
| tests/stage-iron-laws.bh-6557-test.sh | bin/lib/stage-iron-laws.sh: emptied (no functions) | fails-as-expected |
| tests/pool-cap-test.sh | bin/pool-cap.sh: exit-0 stub | fails-as-expected |
| tests/gh-rest-etag.bh-1322-test.sh | bin/lib/gh-rest-etag.sh: emptied (no functions) | fails-as-expected |
| tests/review-rescue-test.sh | bin/review-rescue.sh: exit-0 stub | fails-as-expected |
| tests/gh-budget-rest-test.sh | bin/merge-sweep.sh: exit-0 stub | fails-as-expected |
| tests/run-rollout-unnumbered-wave.bh-4061-test.sh | bin/fleet-conf.sh: exit-0 stub | fails-as-expected |
| tests/rebase-on-pool-contract-test.sh | bin/lib/gh-repo-token.sh: emptied (no functions) | passes-broken |
| tests/prr-read-on-change-psr-br.bh-10351-test.sh | bin/lib/prr-shadow.d/pr-state-reconcile.sh: emptied (no functions) | fails-as-expected |
| tests/extra-usage-stale.bh-9068-test.sh | bin/extra-usage-track.sh: exit-0 stub | fails-as-expected |
| tests/lead-review-delta-scope.bh-6391-test.sh | bin/lib/lead-prev.sh: emptied (no functions) | fails-as-expected |
| tests/fly-pool-vm-size.bh-8318-test.sh | bin/lanes-build.sh: exit-0 stub | fails-as-expected |
| tests/onboard-run.bh-7934-test.sh | bin/onboard-run.sh: exit-0 stub | fails-as-expected |
| tests/telegram-topics-sync-test.sh | bin/jobs-client.sh: exit-0 stub | fails-as-expected |
| tests/ci-plan-prompt-markers-spa.bh-8193-test.sh | bin/lib/ci-batch-escalate.sh: emptied (no functions) | fails-as-expected |
| tests/lead-review-land-block.bh-3479-test.sh | bin/jobs-client.sh: exit-0 stub | timeout |
| tests/pr-url-reconcile-per-project.bh-6894-test.sh | bin/pr-url-reconcile.sh: exit-0 stub | timeout |
| tests/remote-result-relay-once.bh-1041-test.sh | bin/lib/builder-direct.sh: emptied (no functions) | fails-as-expected |
| tests/dequeue-watch-act.bh-3719-test.sh | bin/lib/dequeue-watch/act.sh: emptied (no functions) | fails-as-expected |
| tests/regenerated-path-conflicts.bh-1162-test.sh | bin/lib/merge-conductor-lib.sh: emptied (no functions) | fails-as-expected |
| tests/lanes-registry.bh-7949-test.sh | bin/lanes-build.sh: exit-0 stub | fails-as-expected |
| tests/dup-main.bh-5802-test.sh | bin/lib/dup-main.sh: emptied (no functions) | fails-as-expected |
| tests/prequeue-ledger.bh-6925-test.sh | bin/lanes-build.sh: exit-0 stub | fails-as-expected |
| tests/remote-gate.bh-1836-test.sh | bin/remote-gate.sh: exit-0 stub | fails-as-expected |
| tests/rr-cursor-rows.bh-7803-test.sh | bin/lib/rr-cursor.sh: emptied (no functions) | fails-as-expected |
| tests/fly-pool-reuse-defer.bh-5025-test.sh | bin/result-prefix-ok.sh: exit-0 stub | passes-broken |
| tests/hub-move-tick-safety.bh-8038-test.sh | bin/hub-move.sh: exit-0 stub | fails-as-expected |
| tests/preplan-relay-test.sh | bin/jobs-client.sh: exit-0 stub | fails-as-expected |
| tests/fleet-status-lease-alert.bh-1000-test.sh | bin/fleet-conf.sh: exit-0 stub | fails-as-expected |
| tests/br-verify-prep.bh-11149-test.sh | bin/blocked-resolver.d/bh-11149-verify-prep.sh: exit-0 stub | fails-as-expected |
| tests/fetch-log-test.sh | bin/fetch-log.sh: exit-0 stub | fails-as-expected |
| tests/rules-writers.bh-10696-test.sh | bin/render-split.sh: exit-0 stub | fails-as-expected |
| tests/flag-source.bh-2643-test.sh | bin/jobs-client.sh: exit-0 stub | fails-as-expected |
| tests/br-fix-family.bh-11152-test.sh | bin/blocked-resolver.d/bh-11225-merged-tree-red.sh: exit-0 stub | fails-as-expected |
| tests/dora-subagent-share.bh-10209-test.sh | bin/dora-digest.sh: exit-0 stub | fails-as-expected |
| tests/overlap-yield-test.sh | bin/lib/hotfix-lib.sh: emptied (no functions) | fails-as-expected |
| tests/routing-dispatch-readers.bh-1371-test.sh | bin/jobs-client.sh: exit-0 stub | fails-as-expected |
| tests/impact-learn-regression.bh-9439-test.sh | bin/test-impact.sh: exit-0 stub | fails-as-expected |
| tests/utilization-push.bh-3988-test.sh | bin/utilization-push.sh: exit-0 stub | timeout |
| tests/wake-pr-lead-record.bh-9938-test.sh | bin/wake-loop.sh: exit-0 stub | timeout |
| tests/landing-eligible.bh-6744-test.sh | bin/lib/main-red-gate.sh: emptied (no functions) | fails-as-expected |
| tests/web-task-vault.bh-8250-test.sh | bin/lib/web-signin-step.mjs: exit-0 stub | passes-broken |
| tests/main-red-bisect.bh-3685-test.sh | bin/main-red-bisect.sh: exit-0 stub | fails-as-expected |
| tests/remote-gate-fly-pin.bh-8725-test.sh | bin/remote-gate.sh: exit-0 stub | fails-as-expected |
| tests/lead-worklist-default-on.bh-5878-test.sh | bin/lead-review.sh: exit-0 stub | fails-as-expected |
| tests/silence-scan.bh-5797-test.sh | bin/lib/silence-scan.sh: emptied (no functions) | fails-as-expected |
| tests/lane-fleet-cpu-class.bh-9065-test.sh | bin/lanes-build.sh: exit-0 stub | fails-as-expected |
| tests/suite-break-sample.bh-11172-test.sh | bin/suite-break-sample.sh: exit-0 stub | fails-as-expected |
| tests/env-path-fly-test.sh | bin/fly-api.sh: exit-0 stub | fails-as-expected |
| tests/pr-record-files.bh-9935-test.sh | bin/lib/pr-record.sh: emptied (no functions) | fails-as-expected |
| tests/lanes-registry-stamp-owner.bh-1304-test.sh | bin/lanes-build.sh: exit-0 stub | fails-as-expected |
| tests/lane-switch-readers-backup.bh-2438-test.sh | bin/lib/backup-freshness.sh: emptied (no functions) | fails-as-expected |
| tests/roadmap-import.bh-7243-test.sh | bin/roadmap-import.sh: exit-0 stub | passes-broken |
| tests/prr-sweep-comments.bh-11177-test.sh | bin/lanes-build.sh: exit-0 stub | fails-as-expected |

Passes with the code broken:
- tests/fly-images.bh-2523-test.sh (bin/llm-sites-build.sh: exit-0 stub)
- tests/triage-noise-budget.bh-1168-test.sh (bin/lib/cost-row.sh: emptied (no functions))
- tests/pr-snapshot-wakes.bh-6799-test.sh (bin/lanes-build.sh: exit-0 stub)
- tests/triage-intake-jira.bh-7920-test.sh (bin/fleet-conf.sh: exit-0 stub)
- tests/fly-pool-spawn-reap.bh-8742-test.sh (bin/result-prefix-ok.sh: exit-0 stub)
- tests/rules-stages-lint.bh-9048-test.sh (bin/render-rules.sh: exit-0 stub)
- tests/vendor-budget.bh-7939-test.sh (bin/fly-pool-secrets-sync.sh: exit-0 stub)
- tests/rebase-on-pool-contract-test.sh (bin/lib/gh-repo-token.sh: emptied (no functions))
- tests/fly-pool-reuse-defer.bh-5025-test.sh (bin/result-prefix-ok.sh: exit-0 stub)
- tests/web-task-vault.bh-8250-test.sh (bin/lib/web-signin-step.mjs: exit-0 stub)
- tests/roadmap-import.bh-7243-test.sh (bin/roadmap-import.sh: exit-0 stub)

suite-break-sample: 199 sampled of 3962 suites (seed BH-10689, 5%), 177 fail as expected, 11 pass with the code broken, 3 baseline red, 8 timeout, 0 could-not-run
