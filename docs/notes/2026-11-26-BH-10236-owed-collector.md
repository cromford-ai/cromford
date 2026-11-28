BH-10236: every open fleet PR outside the queue is read each tick, and the step it owes is dispatched

Doc: UNBLOCK

Refs #10236 (the PR rows). The ticket rows for ready tickets and stale board state are not in this change.

## The stall

On 2026-11-26, 8 project-3 PRs sat 2 to 27 hours at job stage `pr_created` with a box APPROVE (#1750, #1735, #1719, #1718, #1717, #1696, #1685, #1522). Each one owed a step that needs no person:

- a required check red after main moved (#1750, #1685)
- a merge conflict (#1735, #1719, #1685)
- a CHANGES_REQUESTED review with no fix round (#1696)

The job row read "approved" as done. The unblock collectors start from an event (a failed batch, a lead verdict, a conductor park). No collector read the open PR list.

## What changed

1. New collector family `owed`: `bin/lib/unblock/collectors/owed.sh`.
   - One open-list read per repo per tick.
   - It reads each open, non-draft fleet PR (branch `ticket/*`, or a bot author) that has no `merge-queue`, `queued` or `checking` label. At most `UNBLOCK_OWED_PR_MAX` (30).
   - 5 `gh_rest GET` reads per PR: the PR, the head's check runs, the reviews, the compare with the base, the PR commits.
   - The pure function `ub_owed_state` names the one owed step. It prints one `pr-owed` record, or nothing.
   - A PR whose state was not read prints one `queue-unreadable` record. It is never "nothing owed".
2. Four rules in `catalog/unblock-rules.d/`:

| Rule | Owed state | Action | Bound |
|---|---|---|---|
| `U15-CR` | `changes-requested`: a CHANGES_REQUESTED review on the current head, by a person who can write to the repo | `fix_round`, the review text in the brief | fix rounds of the PR under `UNBLOCK_FIXROUND_MAX` |
| `U15-CONFLICT` | `conflict`: `mergeable_state` dirty | `fix_round`: merge the base in, resolve, normal push | the same |
| `U15-BEHIND` | `behind-red`: checks red, the branch behind its base, fewer than `UNBLOCK_OWED_UPDATE_MAX` merges of the base in the PR | `update_branch` (GitHub merges the base in; no model call) | one per head, 3 per PR |
| `U15-RED` | `red`: checks red, and the branch is level with its base or took it 3 times | `fix_round`, the failing check names in the brief | fix rounds under `UNBLOCK_FIXROUND_MAX` |

3. Two knobs: `UNBLOCK_OWED_PR_MAX` (30), `UNBLOCK_OWED_UPDATE_MAX` (3).

## The order of the owed states

The first rule that holds answers.

1. A `hold`, `human-required` or `parked` label: nothing. A person owns it.
2. A CHANGES_REQUESTED review on this head: `changes-requested`. A review on an older head waits for its reviewer.
3. `mergeable_state` dirty: `conflict`.
4. Checks red, behind the base, fewer than 3 merges of the base: `behind-red`.
5. Checks red: `red`.
6. A `dequeued` or `merge-queue-paused` label on a green, clean PR: `stale-queue-label`.
7. Anything else: nothing.

## One state, one action

The decision key is the rule id plus repo, PR and head. The decisions table has a UNIQUE key, so one (PR, head, owed state) gets one action. A new head gets a new key.

## The alert for a PR that keeps coming back

A fix-round rule matches only while the PR had fewer than `UNBLOCK_FIXROUND_MAX` fix rounds (default 2, all heads). At the limit no rule matches and the record goes to U12: one escalation card. The PR is not stopped.

## What this change does NOT do

- It does not queue a PR. `stale-queue-label` has no act rule and becomes one U12 card. The conductor's re-entry arm and READY arm own the way into the queue, with their gates (see BH-10201).
- The row "approved + green + not queued" is the existing `pr-approved-idle` record and rule U4. U4 needs the row `unblock.standing_approval.<project> = 1` and a MERGE verdict on the head.
- It does not act for a project whose row `unblock.project.<p>.mode` is `off`. The seed row for project-3 is `off` (`worker/jobs/schema.d/202610210022-bh-7727-unblock-projects.sql`). An operator sets it to `shadow` (WOULD lines only) or `act`.

## How to see it on a live hub

- `grep -E 'WOULD_(UPDATE_BRANCH|FIX_ROUND)|U15-' logs/unblock.log`
- `bin/unblock.sh tick --project project-3` in shadow mode prints the WOULD lines and writes nothing to GitHub.

## Tests

`tests/unblock-owed-rules.bh-10236-test.sh`: the pure function as a table (S1-S16), then the production pipe `ub_collect_owed | ub_rules_eval` on the shipped rules over the project-3 list of 2026-11-26 (C1-C12). `tests/unblock-rules-contract.bh-8418-test.sh` S3 runs each new rule through the real tick and act layer in shadow.

No user-facing entry point.
