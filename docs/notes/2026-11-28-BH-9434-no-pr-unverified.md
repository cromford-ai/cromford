# BH-9434: no PR on an unverified head

Doc: OPERATING

A build opened its PR on a head it knew was unverified, and CI was the first
real test. project-6-os: 353 of 982 builds recorded `HARNESS_EXIT:
could-not-run`. 13 of 34 rebase typechecks were INCONCLUSIVE. 11 builds opened
a PR after `pr self-check: still refused after 2 tries`.

## What changed

- `bin/lib/prepr-verify.sh` (new). `bin/lib/rb/pr.sh` sources it in
  `# >>> prepr verify lib (BH-9434)`.
- `# >>> pre-pr verify (BH-9434)`, before `# >>> pre-pr squash`: `pv_block`
  runs the builder gate (`HARNESS_SUITE_RUN … prepr`) on the head that is
  pushed. A green record of this exact clean head is reused.
  - red: `fix_rounds` fix rounds, then `REVIEW_BLOCKED prepr-verify`, exit 6.
  - could-not-run: `cnr_retries` retries on a clean state, then
    `BUILD_DEFERRED prepr-verify could-not-run`, exit 3, one
    `BOX FAULT on <host>` ALERTS line. Nothing is pushed.
- `# >>> rebase verify` and `rebase_recheck`: an INCONCLUSIVE typecheck gets
  `cnr_retries` retries on a clean state (`pv_tc_retry`). Still INCONCLUSIVE:
  `pv_block` defers the build.
- `# >>> self-check stop (BH-9434)`, after `# <<< pr body fix round`: a new
  `open … verdict=refused` line ends the build `REVIEW_BLOCKED pr-self-check`,
  exit 6, before `gh pr create`.
- `HARNESS_SUITE_RUN`'s npm arm writes `HARNESS_HEAD: <sha>|dirty`, as the
  impact arm does.
- Six settings rows, `run_build.verify.*`
  (`worker/jobs/schema.d/202611291509-bh-9434-run-build-verify-knobs.sql`).

## Knobs and rollback

`stop_on_red`, `stop_on_could_not_run`, `stop_on_self_check_refusal`: 1 (on)
by default. Unreadable = on. Set a row to 0 to restore the old behaviour of
that stop. `fix_rounds` 0..3 (1), `fix_timeout_s` 60..7200 (1800),
`cnr_retries` 0..3 (1).

## Not changed

`EVIDENCE_GATE_ENFORCE` stays at its code default 0 (`bin/lib/rb/result.sh`).
Turning it on is an operator decision. The 14-day fleet count of builds it
would have stopped was not measured on this box (no hub build dirs here).

Tests: `tests/prepr-verify.bh-9434-test.sh`, `tests/self-check-stop.bh-9434-test.sh`.
