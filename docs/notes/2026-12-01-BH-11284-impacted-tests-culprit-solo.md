# BH-11284: impacted tests before the queue, and repeat-culprit quarantine

Hotfix, approved by the operator on 2026-12-01. About 60% of merge batches failed
(11-27: 115 of 156; 11-30: 76 of 119). Most culprits had their own bug, which a
run on PR head + main catches.

## What existed

- The pre-queue gate already merges PR head onto the main tip, runs a workflow
  (`.github/workflows/prequeue-gate.yml`), holds `prequeue-red: <suites>` on a
  red, and caches one verdict per (PR, head, main). A green pair is not run again.
- Since BH-9178 (`MC_PREQUEUE_IMPACT_LEDGER=1`) the impact step only reads the
  suite ledger. A suite with no ledger row (a new or changed suite of the PR)
  was "left to the batch". The batch was its first run.
- `queue_risk` scores `ejected_before`, but `queue_risk.mode` is `shadow`, so it
  writes no label.

## What changed

1. `impact=ledger-run-<cap>-<budget_s>` (hub hook
   `bin/lib/mc-prequeue.d/impact-ledger.sh`). The workflow runs main's
   `catalog/prequeue-ci-lints.txt`, then the unverified impacted suites when
   there are at most `<cap>` of them, inside `<budget_s>`
   (`bin/prequeue-ledger.sh --run-cap`). A red is `red ... why=ledger-red`, the
   existing `prequeue-red` hold. Over the cap: the rule before.
2. `qr_culprit_route` (`bin/lib/queue-risk.sh`). A PR named culprit in
   `MC_CULPRIT_SOLO_AFTER` distinct batches gets `queue-solo` at its next
   enqueue, in shadow and enforce. Ledger mark: `cqsolo <slug>#<n> <head> <count>`.
   A new head removes the label (`QRISK_CQ_END`). A victim never counts.

## Knobs (lane merge-conductor, settings rows)

| Knob | Default | 0 means |
|---|---|---|
| `MC_PREQUEUE_IMPACTED_TESTS` | 1 | `impact=ledger`, the rule before |
| `MC_PREQUEUE_IMPACTED_TESTS_CAP` | 12 suites | no suite runs |
| `MC_PREQUEUE_IMPACTED_TESTS_BUDGET_S` | 480 s | no suite runs |
| `MC_CULPRIT_SOLO_AFTER` | 2 batches | no quarantine |

`queue_risk.mode=off` also turns the quarantine off.

## Probes on the hub

- `grep 'prequeue-ledger' logs/merge-conductor.log | tail` and the
  `prequeue-ledger` notice of a gate run: `ran=K run=on|over-cap lints=L`.
- `grep -E 'QRISK_CULPRIT_SOLO|QRISK_CQ_END' logs/merge-conductor.log | tail`.
- After deploy: failed batches per day on `/api/ci-batches` against the
  11-25..12-01 baseline (61%).
