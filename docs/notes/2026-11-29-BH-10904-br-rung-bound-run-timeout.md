# BH-10904: br-rung-bound suite run timeout under the slow rung

Ticket: example-org/cromford#10904 (suite quarantine of
`tests/br-rung-bound.bh-9952-test.sh`).
Doc: FLAKY-TESTS

## What changed

The suite ran each `bin/blocked-resolver.sh` tick under a fixed `timeout 60`.
On a loaded gate host the driver needs about 25 s to start. One run passed
60 s, and R1, R2 and R3 went red while main was correct. The nightly runs of
2026-11-28 and 2026-11-29 were green (23 s each).

The bound is now `RUN_TO=${BRRB_TEST_RUN_TIMEOUT:-240}`, a test-only env knob.
A setup guard accepts only an integer from 30 to 290 and exits 1 otherwise.
The bound must stay under the 300 s slow rung of R1: at 300 or more an
unbounded rung also ends inside the timeout, and R1 cannot see the bug.

## What did not change

No assertion changed. With `BR_OPT_OFF=bh-9952-rung-bound` in R1 (scratch
copy), the suite fails `R1: THE BUG: the tick did not end inside timeout 120`.
The quarantine row is not edited; flaky-tier step 5b lifts it.
