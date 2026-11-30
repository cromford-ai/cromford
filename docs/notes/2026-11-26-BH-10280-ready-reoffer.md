# BH-10280: a ready ticket that never got a build is offered to triage again

Doc: TRIAGE-STATE

## Why

project-3, 2026-11-26: 10 tickets were todo + waitingOn team + triageVerdict ready with no build. 4 had no blocker.

- TK-751 and TK-752: no shard decision line at all, then `skip unchanged:triaged` for 7 days.
- TK-757: its shard of 17:55Z ended rc=1 (the runner CLI was broken); not offered again.
- TK-885: its shard deferred on a GitHub rate limit; `skip unchanged:queued` for 2 days.

The change gate asks "did the board move?", never "did this ready ticket ever get a build?".

## What changed

- New lib `bin/lib/ready-reoffer.sh`. `rt_gate` runs `rro_scan` once per tick before the gate. It lists in-app tickets that are ready on the team's turn, applies the drop rules (lock, running build, queue row or phase, open PR, client-court, HOLD, cross-harness lock 409) and writes `state/ready-reoffer/<p>/keys.tsv`.
- `bin/triage-gate.sh` step 1g answers `RUN ready-unbuilt` on a fresh keys file.
- `bin/lib/rt/scope.sh`: `ready-unbuilt` joins the scoped arm. `inapp_released_lines` appends one `board gate: REOFFER <id>` shard unit per key.
- `bin/triage-shard.sh`: a shard that ends rc != 0 writes `<id>.shardfail`, so the next tick offers the key again.
- A rate-limit defer is offered again `TRIAGE_READY_REOFFER_RL_WAIT_MIN` minutes after it, with no board change.
- At most `TRIAGE_READY_REOFFER_MAX` offers per key in 24h, then one warn alert `ready-reoffer-<p>-<KEY>`.
- Knobs in `catalog/lanes.d/_lib.ready-reoffer.json`. The full rule is in docs/TRIAGE-STATE.md "Ready re-offer (BH-10280)".

## Off switch

Settings row `lib.ready-reoffer.TRIAGE_READY_REOFFER = 0` (fleet) or `lib.ready-reoffer.<p>.TRIAGE_READY_REOFFER = 0` (one project). Every function then returns before any read or write.

## How to check

`grep READY_REOFFER logs/project-3.log`. `READY_REOFFER <KEY> age=<min> last=<state>` is one re-offer; `READY_REOFFER_DROP <KEY> <why>` is a ticket that has an owner or a hold.

## Not in scope

The plan_blocked phase reset, a project cap on parallel builds, the overlap guard and the planner.
