# Jira parity sweep, fixture recorder and live-proof runbook (BH-7925)

Doc: connecting-a-board, tracker-adapter

## What changed

Wave 7 of #7916. This PR is the offline half. It is built, not yet exercised
live: no box in the build pool has the sandbox env file.

- `bin/tracker-parity.sh` drives the 11 contract verbs (list, read, comment,
  transition, label_add, label_remove, link_pr, close_out, create, search,
  waiting_on) against the offline Jira and Linear stubs and prints verb x
  adapter x rc. Today every cell is 0. `--check` fails an rc 3 with no
  "`- … Jira has no <verb>`" line in `docs/connecting-a-board.md`, and any
  other non-0 rc. The table is in `docs/verification-map/tracker-jira.md`
  between `<!-- tracker-parity:begin -->` and `<!-- tracker-parity:end -->`;
  `--doc` checks it and `--write-doc` rewrites it.
- `bin/tracker-jira-record.sh record` records real fixtures from a Jira site
  with GET requests only, through `_trk_jira_http`. It scrubs identities and
  writes nothing if a credential or the real site identity is left.
  `compare` lists the paths a hand-written fixture has and a recording lacks.
- Decision for "wave 7 decides" (comment 6329844937): SCRUM has no In Review
  column, so `review` maps to `In Progress`. No Jira console change is needed.

## Findings

- No verb is rc 3 on Jira or Linear for a valid input.
- A decompose or a rollout on a Jira or Linear project files no children.
  `bin/lib/file-children.sh` answers `FILE_CHILDREN no child-filing lane for
  jira|linear`. The lane (`bin/lib/fc-tracker.sh`) was slice C2 of BH-7922. It
  was never filed, and #7922 is closed.

## Runbook: the live proof (NEEDS_HUMAN)

The sandbox projects are `cromford-sandbox-jira` (Jira project SCRUM) and
`cromford-sandbox-linear` (Linear team CRO). Their env files are on the hub
and on `box-small`. Run these steps on one of those boxes, from a
checkout of main that has this PR.

1. Record the fixtures. Run
   `bin/tracker-jira-record.sh record cromford-sandbox-jira /tmp/scrum-rec SCRUM-<n> [SCRUM-<m>...]`
   with one or more SCRUM issues that have comments.
2. Compare the recording with each hand-written set. Run
   `bin/tracker-jira-record.sh compare /tmp/scrum-rec tests/fixtures/tracker-jira`,
   then the same for `tests/fixtures/triage-intake.bh-7920/jira` and
   `tests/fixtures/run-build-tracker.bh-7921/jira`. Each `MISSING` line is a
   path the hand-written file has and Atlassian did not send.
3. Record again with `--rename SCRUM-<n>=CROM-1` (and one `--rename` per key
   the suites use) into a new directory. Copy those files over the
   hand-written set. Run `tests/tracker-contract-test.sh`,
   `tests/tracker-jira.bh-4076-test.sh`, `tests/triage-intake-jira.bh-7920-test.sh`
   and `tests/run-build-jira-stub-test.sh`. Fix the adapter for each MISSING
   path that the adapter reads. Open that as its own PR.
4. Set the status map row:
   `bin/jobs-client.sh setting-set tracker_jira.cromford-sandbox-jira.status_map "todo=To Do;in_progress=In Progress;review=In Progress;done=Done" "BH-7925: SCRUM has no In Review column"`.
5. Create one SCRUM issue and put the label `ai-build` on it. Record the links
   from the triage comment, the build, the PR comment, the merge and the Done
   transition on #7925.
6. Decompose into two children with a Blocks link. This step is blocked: no
   Jira child-filing lane exists (see Findings). File the lane first.
7. Run `bin/tracker-parity.sh --check` again after any adapter change, and run
   `bin/tracker-parity.sh --write-doc docs/verification-map/tracker-jira.md`
   when the table moves.
