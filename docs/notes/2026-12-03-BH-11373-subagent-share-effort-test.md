# BH-11373: subagent share (Part 1) and effort test (Part 4) of BH-10209

Doc: COST, SESSION-PROFILE, PROMPT-EVALS

BH-11373 holds the two open items of BH-10209 "Session economics". Parts 2 and 3
are on main (PR #10609, PR #11370). This note records the Part 1 decision and the
state of the Part 4 effort test. It changes no code, no settings row and no route.

## Subagent share (7d)

The share is `sub_usd / measured_usd` from `bin/dora_subagent.py` `block()` over
stage `execute` rows. A row with no `sub_usd:` note token is not measured, and
never counts as zero.

Source: the plan-time probe, as of 2026-12-03 21:30Z. Window 2026-11-26T21:00Z to
2026-12-03T21:30Z. Method: `GET /api/metrics/cost-rows?stage=execute&since=…&until=…&limit=2000`
(1 page, 1,776 rows), dedupe on `(box,row_hash)`, a CSV with the header
`ts,project,stage,cost_usd,note`, then `dora_subagent.block(path, until, 7, ["execute"])`.

| scope | execute rows | execute USD | measured rows | measured USD | sub_usd | share |
|---|---|---|---|---|---|---|
| fleet | 1,771 | 8,455.92 | 1,376 | 6,616.37 | 101.35 | 1.53% |
| cromford | | | 605 | | | 1.90% |
| project-3 | | | 179 | | | 2.75% |
| project-2 | | | 68 | | | 2.38% |
| project-6-os | | | 468 | | | 0.00% |
| every other project | | | | | | 0.00% |

- Coverage (measured USD / execute USD): 78.25%. The `sub_usd` token exists only
  since the PR #10271 deploy (about 2026-11-27), so the window is not fully measured.
- 35 rows carry a non-zero `sub_usd` token.
- Empty cells: the plan-time probe recorded no figure for them.

Not re-measured at execute time. The execute sandbox of this build denied egress
to the jobs worker (`DENY harness-jobs…:443 via=proxy` in the build's
`egress.log`, 2026-12-03 21:47Z), and this pool box has no `state/cost/fleet-cost.csv`.
So the numbers above are the plan-time numbers, as of 21:30Z.

Claude CLI on the build box: `2.1.335 (Claude Code)`.

Decision: 1.53% is under the 10% threshold, by a factor of 6.5. Part 1 takes the
"under 10%" branch. No `model_routes` role was added, and no
`tests/agent-call-subagent-route-test.sh` was written.

## Effort test

Status: not run. All four cells failed to start in the build sandbox. No cell
spent money, and no cell produced a pass rate.

Owner: issue #11374 owns the run of the four cells and the result table
(https://github.com/example-org/cromford/issues/11374). The runbook below is
its body. This note does not close Part 4.

| lane | effort | scenarios graded | passed | pass rate | nulls | USD | wall s | mean s/call |
|---|---|---|---|---|---|---|---|---|
| triage (prompt-eval, project-3) | none | could not run: no model route (rc 75) | | | | | 3 | |
| triage (prompt-eval, project-3) | medium | could not run: no model route (rc 75) | | | | | 2 | |
| trivial review (trap-eval, trap 2) | none | could not run: `review.trivial` route unreadable (rc 75) | | | | | 0 | |
| trivial review (trap-eval, trap 2) | medium | could not run: `review.trivial` route unreadable (rc 75) | | | | | 0 | |

Causes, from this build's tool output:

1. The model route reads need the jobs worker. The sandbox denied it. This box has
   no cached `triage` or `review.trivial` ladder in `state/model-routes/`. So
   `prompt-eval.sh` printed `no model route for gate 'board-changed' (rc 75)` and
   `lane_model TRIVIAL_MODEL review.trivial` returned rc 75.
2. A child `claude` session has no credentials in the sandbox. A smoke call with
   the plan-time `triage` model passed as `PROMPT_EVAL_MODEL` ran scenario
   `project-3-board-changed-ready-launch`. Its cost row says
   `end=success/1/Not logged in`, `row_source=unbilled`, $0. The 0/1 grade of
   that call measures the missing login, not the prompt. Run dir:
   `/root/harness/state/prompt-eval/project-3/20261203214910-1590` (on the build box).

Smoke evidence for the effort flag (T2). An argv shim in front of `claude` on
`PATH` logged the smoke call. The line holds `--effort medium`. So
`SESSION_PROFILE_STAGES=eval SESSION_PROFILE_EFFORT_MAP=eval=medium` does reach
the CLI on stage `eval`. The trapeval stage and the `review.trivial` model were
not reached, so no evidence exists that the CLI accepts `--effort` for that model.

To run the test, use a box that has claude credentials and reaches the jobs
worker (the hub). Run each cell in the foreground, one at a time:

1. `SESSION_PROFILE_STAGES=eval SESSION_PROFILE_EFFORT_MAP= bin/prompt-eval.sh project-3`
2. `SESSION_PROFILE_STAGES=eval SESSION_PROFILE_EFFORT_MAP=eval=medium bin/prompt-eval.sh project-3`
3. For each trap `t` in 2, 3, 1, 4: `SESSION_PROFILE_STAGES=trapeval SESSION_PROFILE_EFFORT_MAP= bin/trap-eval.sh --model "$TRIVIAL_MODEL" --trap <t>`, then the same with `SESSION_PROFILE_EFFORT_MAP=trapeval=medium`. Stop after the pair that passes 45 minutes of trap-eval wall time.
4. Get `$TRIVIAL_MODEL` from `lane_model TRIVIAL_MODEL review.trivial` (`bin/lib/lane-model.sh`).

Noise: one run per cell over 4 to 16 scenarios. A difference of 1 scenario is in
the noise.

## Recommended row

No measured difference exists yet (#11374 measures it), so the interim
recommendation is no effort for both lanes: leave `lib.session-profile.session_profile_effort_map` unset. The decision
rule from the plan: recommend `medium` for a lane only when its passed count is
equal to or more than the none cell AND its USD is lower. A cell with no result
gives "no effort".

If a later run meets the rule for a lane, the row is
`lib.session-profile.session_profile_effort_map = <stage>=medium`. The row
`lib.session-profile.session_profile_stages` must also list that stage, or the
map does nothing.

## Not changed

- No settings row was written. `SESSION_PROFILE_EFFORT_MAP` stays unset in prod.
- No `worker/jobs/schema.d` fragment and no `model_routes` row.
- No file under `bin/`, `worker/`, `catalog/`, `config/` or `tests/`.
