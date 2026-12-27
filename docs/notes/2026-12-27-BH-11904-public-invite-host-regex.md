# BH-11904: the public copy of the hosted-board invite test was red

Doc: TESTING

## Cause

The nightly `tests/public-ci-green.bh-4083-test.sh` was red with 1 failure in
6,009 tests. The failing test was I1 in
`worker/jobs/test/hosted-board-members.bh-8920.test.js`. It matches the invite
link in a `RegExp` template, so the dots of the console host are escaped. The
publish rewrite maps the plain host only. The public code used the public host
and the public test expected the private one.

The nightly log did not name the test. The suite printed the last 25 lines of
a red step, and those lines are the summary of a node run.

## Change

- `bin/share/public_test_fixes.py`: one row writes the public host in I1's
  regex, with the same escapes. The docstring names this shape, `escaped`.
- `tests/lib/node-tap-failures.sh`: `node_tap_failures <file>` prints each
  failing test of a TAP log with its detail.
  `tests/public-ci-green.bh-4083-test.sh` calls it before the tail.
- `tests/public-ci-green-names.bh-11904-test.sh` pins both.

A host inside a regex with escaped dots is not rewritten in general. A new one
needs its own row.
