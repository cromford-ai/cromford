# BH-11902: the closed-ticket sweep reads an issue through the lane

## Cause

The nightly run on main was red for `tests/lane-scoped-knob-lint.bh-7436-test.sh`,
case C0. BH-11869 added `bin/lib/pool-closed-ticket.sh`. Its line 59 set
`POOL_GH_READ_TIMEOUT_S` for one read. That knob is for the fly-pool lane only
(BH-7436). `bin/lane-scoped-knob-lint.sh` refuses a line of code in any other
file that names it.

## Fix

- `pool_hold_issue_read <n>` is a new function in
  `config/fly-pool.d/1200-hold-cache.sh` (render: `bin/fly-pool.sh`). It reads one
  issue with the cut of a hold read, `POOL_HOLD_READ_TIMEOUT_S` (fallback 45).
- `pool_closed_ticket_sweep` calls it. The path, the token and the cut are the
  same as before.
- The lint did not change.

`tests/pool-closed-ticket.bh-11902-test.sh` runs one real pool tick and records
the limit of each read. Before this change, no test failed if the sweep lost its
cut.

## Rule for the next library

A `bin/lib` file that needs a read with a different cut calls a function of the
lane. It does not set the lane-only knob.
