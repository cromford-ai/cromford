# Trap-eval sandbox repo: auto-maintenance off (BH-11733)

Doc: TRUST-PROGRAM

## What changed

`bin/trap-eval.sh` builds a git repo in a scratch dir for each tools scenario
(trap 1 and trap 4). It now sets `maintenance.auto=false` and `gc.auto=0` in
that repo's local config.

## Why

Since git 2.47, `git commit` starts `git maintenance run --auto` detached. A
session commit in the sandbox left a background git process that wrote in
`$W/.git` while the judge ran `cp -a "$W"`. The copy failed and the judge
exited 2. CI run 48922308655 on main `edccea772` (git 2.55.0) went red on
`tests/trap-eval-e2e.bh-128-test.sh`: trap 4 confirm-dialog "judge error rc=2".
Git 2.29 to 2.46 runs the same maintenance in the foreground, so it did not race.

## Scope

Grading, judges and fixtures do not change. A no-tools scenario (trap 2,
trap 3) builds no repo and is not affected.

## Test

`tests/trap-eval-sandbox-no-auto-maintenance.bh-11733-test.sh` drives the real
CLI with a fake session. It asserts the two config values inside the session,
and asserts that a commit in the sandbox starts no `maintenance` child process
(GIT_TRACE2_EVENT).
