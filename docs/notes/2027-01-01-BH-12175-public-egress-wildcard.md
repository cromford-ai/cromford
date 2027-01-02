# BH-12175: the public copy of the egress seed test was red

Doc: TESTING

## Cause

The nightly `tests/public-ci-green.bh-4083-test.sh` was red with 1 failure in
6,314 tests. The failing test was S4 in
`worker/jobs/test/egress-seed.bh-4492.test.js`. It wants the qa egress row to
cover every production host in `fleet.conf`. Two of those hosts are covered by
the row's `*.vercel.app` entry. The publish rewrite maps both hosts to
`project-7.example` and `project-14.example`, and the wildcard does not cover
those names. S4 stops at its first miss, so the log named the first host only.

## Change

- `bin/share/public_test_fixes.py`: one row names both placeholders in the
  public qa row. The docstring names this shape, `wildcard`.
- `tests/share-public-fixes-egress.bh-12175-test.sh` pins it.

The private seed and the live settings rows do not change. A new `fleet.conf`
project on a host that only a wildcard covers needs its placeholder in this row.
The suite reports it before the nightly does.
