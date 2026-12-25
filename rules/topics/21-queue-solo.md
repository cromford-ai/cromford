stages: all

## Queue-solo (BH-10643)

QUEUE-SOLO (operator rule, the operator, 2026-11-28). The `solo` queue runs one PR at a time. A hand-added `queue-solo` label costs the queue a full CI run per PR.
1. Do not add the `queue-solo` label by hand. Queue a PR with the `merge-queue` label only.
2. Exception: a PR that touches `.github/`, the Mergify config (`.mergify.yml`, `config/mergify/`) or the merge conductor and queue code. The settings row `queue_risk.globs.solo_paths` lists these paths, and such a PR routes solo by itself.
3. To change routing, change a `queue_risk.*` settings row. Do not add a label.
4. A lead session's PR that is not a harness PR (a `mac/*` branch, no build record, no `harness build` marker) gets no Mergify scopes from the conductor. After the lead verdict is on its head, run `bin/queue-scopes-put.sh <owner/repo> <pr>` on the hub, then add the `merge-queue` label.
- The conductor records the source of each `queue-solo` label (scorer, batch-victim, manual). A manual label on a PR outside the exception paths sends one `QRISK_MANUAL_SOLO` warn alert. Nothing removes it.
