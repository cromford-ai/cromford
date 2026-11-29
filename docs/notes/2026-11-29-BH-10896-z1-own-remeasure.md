# BH-10896: the Z1 own bound is re-measured (234 own, bound 257)

Doc: TESTING

## Why

The nightly corpus on main was red on one case of
`tests/test-impact-size.bh-8050-test.sh`:
`FAIL: Z1: a lane script + its suite must select at most 233 non-always suites (got 234 own, 80 always ...)`.
Z2 (38 own, bound 46) and Z3 (12 own, bound 17) passed. The selection rules in
`bin/test-impact.sh` and `bin/lib/test-impact-dir-rows.sh` did not change. The
corpus grew: new suites that scan or copy `bin/` for real. The BH-8050
dir-row rules keep such a read as a `bin/` directory row by design, so each
new suite is selected by the Z1 lane diff (`bin/stuck-work.sh`).

## Numbers

| measure | head | Z1 own |
|---|---|---|
| BH-8099 first measure | e93faad1 | 208 |
| BH-8853 own-row re-shape | bd9f7537 (2026-10-31) | 218 |
| this ticket | b2eecfa0 (nightly) and d1641d3d (build head) | 234 |

The new bound is the measured number plus at most 10%: floor(234 x 1.1) = 257.
This is the same rule as BH-8098, BH-8473 and BH-9729. Z2_OWN_MAX (46),
Z3_OWN_MAX (17) and the Z4 rollback checks did not change.

## The 18 own suites added after 2026-10-31

Each one reads `bin/` for real. 2 older own suites left the tree, so the net
growth is 16.

| suite (added) | the bin/ read |
|---|---|
| branch-delete-order.bh-1715 (11-01) | `grep -rlIE -- "$VERBS" "$DIR/bin"` |
| triage-trigger-facts.bh-8933 (11-02) | bin/ directory row (fake PATH bin + harness bin) |
| gh-issue-create.bh-8962 (11-03) | `grep -rlF 'gh issue create' ... bin worker` |
| auth-canary-daily.bh-9125 (11-06) | `chmod +x "$R"/bin/*.sh` over a copied bin |
| bootstrap-tool-pins.bh-9266 (11-09) | `HERE="$DIR/bin"` |
| gh-quota-sustained-alert.bh-9417 (11-11) | `for f in "$DIR"/bin/*; do ln -s ...` |
| orphan-reconcile-phase-gate.bh-9457 (11-11) | `grep -rln 'pb_stranded_skip' bin` |
| mc/dequeue-requeue.bh-9557 (11-12) | `cp -rs "$DIR/bin" "$H/bin"` |
| cli-update-pin.bh-9911 (11-23) | bin/ directory row |
| deny-guardrails.bh-9912 (11-23) | `grep -rn "pulls/5/merge" bin/` |
| contract-change-lane.bh-9929 (11-25) | `grep -rn 'fc-contract-change\.sh' bin/ fly/ cron/` |
| cost-sub-usd.bh-10209 (11-26) | `cd "$DIR/bin" && python3 -c 'import dora_subagent'` |
| dora-subagent-share.bh-10209 (11-26) | `python3 - "$DIR/bin"` |
| repair-suite-guard.bh-10204 (11-26) | bin/ directory row |
| triage-shard-concurrency.bh-10267 (11-26) | runs `$H/bin/run-triage.sh` from a copied bin |
| br-merged-record.bh-10350 (11-27) | `cp -r "$DIR/bin" "$H/"` |
| tick-steps.bh-10303 (11-27) | `chmod +x "$H"/bin/*.sh` over a copied bin |
| pr-state-table.bh-10455 (11-28) | bin/ directory row |

## The bound still bites

- The bound at 233 fails at 234 own. The REPRO run on d1641d3d, before the
  edit, is that mutation: `FAIL: Z1: ... at most 233 ... (got 234 own`.
- The rollback map still fails Z1: with `TI_DIR_ROWS=0` on d1641d3d the Z1
  own count is 356, over 257 (it was 328 on 2026-10-31). In that run Z4 also
  fails (436 on, 436 off), as expected: the env var turns the dir rows off
  for both maps the suite builds.

## How the numbers were produced

```bash
HARNESS_TEST_SANDBOX=1 bash tests/test-impact-size.bh-8050-test.sh              # Z1 own 234
HARNESS_TEST_SANDBOX=1 TI_DIR_ROWS=0 bash tests/test-impact-size.bh-8050-test.sh  # Z1 own over 257
bin/test-impact.sh map --out /tmp/map
printf 'bin/stuck-work.sh\ntests/stuck-work-classify.bh-3781-test.sh\n' > /tmp/z1
bin/test-impact.sh select --map /tmp/map --changed /tmp/z1 --why   # the source row of each suite
```

TEST-CHANGE: `tests/test-impact-size.bh-8050-test.sh` Z1_OWN_MAX 233 -> 257.
The premise "a lane diff selects at most 233 own suites" changed because the
corpus holds 234 own suites for Z1 that read bin/ for real. No check was
removed or softened in shape.

## Not done

A narrower dir-row rule for whole copies (`cp -r "$DIR/bin"`, `cp -rs`) and
symlink loops over `"$DIR"/bin/*` changes the map, and so the merge-queue
selection, for every diff. That is a separate ticket.
