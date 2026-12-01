# BH-10978: a deploy-host refusal of the commit author is BLOCKED_HUMAN with 0 rungs

Ticket: example-org/cromford#10978 (slice C1 of #9211, item 4 and acceptance test 2).

## Problem

Vercel refuses to deploy a commit whose author email is not a verified account
in its team. Its commit status says "GitHub couldn't verify an account for
commit <sha>". Before this change, the harness read that head as an ordinary
red. The conductor struck it and re-ran it, then parked it RED_TWICE. The
blocked-resolver ran reruns, a rebase and rebuilds, then abandoned it. The
review autopilot bought a review that said `[BLOCK red-build]`. #9211 counted
11 PRs, 11 reviews and 0 merges. Every rebuild commits with the same identity,
so no rung can clear this block.

## What changed

- **Merge conductor** (`bin/merge-conductor.d/bh-10978-deploy-author-refused.sh`,
  call line in `config/merge-conductor.d/1400-*`, rendered into `pr_worker`
  after the hung-CI check and before the strike and red ladder). On a red head,
  or a head that the BH-9071 E2E hold marked red, the conductor reads the head's
  commit statuses and then the PR's `vercel[bot]` comments
  (`bin/lib/deploy-author-refused.sh`, `dar_check`). On a refusal it parks the
  row `BLOCKED_HUMAN` with why
  `deploy-author-refused: deploy host refused the commit author (<bot text>) head=<sha8>`,
  writes one log line and posts one PR comment per (PR, head). It does not
  strike or re-run the head. A green head costs 0 reads. A failed read holds the
  head for that tick and writes no row.
- **Blocked-resolver** (`bin/blocked-resolver.d/bh-10978-deploy-author-skip.sh`,
  one arm in `br_from_conductor`, one gate line in `br_one`). It takes 0 rungs
  on such a PR, from any source, and logs one skip line per 6 h window. It
  raises no "unmapped reason" alert. It reads only the conductor's row file.
- **Review autopilot** (`bin/review-autopilot.sh`). It buys no review for a
  head the conductor parked this way. It records
  `skipped <stamp>: deploy-author-refused (conductor BLOCKED_HUMAN)`. It reads
  only the conductor's row file.

Only the conductor reads GitHub for this. The resolver and the autopilot read
`state/merge-conductor/pr-state.tsv`; all three lanes run on the hub.

## Knobs (lane `merge-conductor`, per project)

- `MC_DEPLOY_AUTHOR_HOLD` (row `lane.merge-conductor[.<project>].mc_deploy_author_hold`,
  default 1). 0 turns the behavior off. The resolver and autopilot skips then
  stop too, because they only follow the conductor's row.
- `MC_DEPLOY_AUTHOR_RE` (row `lane.merge-conductor[.<project>].mc_deploy_author_re`).
  The case-insensitive regex for Vercel's refusal text. An empty value or a
  regex that does not compile reads as the default.

## How an operator clears a park

1. Make `HARNESS_GIT_EMAIL` a verified email on a GitHub account in the deploy
   host's team (BH-9211).
2. Push a new commit to the PR. The park names its head, so a new head clears
   it in all three lanes, and the conductor reads the new head again.

Tests: `tests/deploy-author-refused.bh-10978-test.sh`.
