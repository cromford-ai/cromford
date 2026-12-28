# BH-11899: a fix round whose only red is a pre-push lint goes back to its own session

Doc: OPERATING

This is slice C1 of BH-11803. Slice C0 is
[2026-12-15-BH-11803-prepush-rounds.md](2026-12-15-BH-11803-prepush-rounds.md).

## Cause

A `bin/blocked-resolver.sh` fix round runs the rules pack and the pre-push fast
lints on its head. A red lint ended the round. The next round bought a new agent
call to fix a finding of one line. The build path already had a bounded loop in
the same session (C0). The fix round did not.

## Change

- `bin/blocked-resolver.d/bh-11803-lint-retry.sh` (prefix `brlr_`) is new. The
  driver calls it at two places in
  `config/blocked-resolver.d/5200-br-preflight-after-push.txt`.
- `brlr_retry` runs after the verify block. It acts only when
  `RULES_PACK_EXIT: 1` or `FAST_LINTS_EXIT: 1` is the only red. It resumes the
  round's agent session (`LADDER_RESUME_SID`) with the exact finding lines, then
  runs both lints again on the new commit. It does this up to
  `prepush.fix_rounds` times.
- When the lints are green, the rest of the verify runs on the new commit before
  the push: typecheck, unit, closure lint, ci-local, selection gate, repro.
- Red at the bound with `prepush.at_bound` = `push`: the exit line becomes
  `<WORD>_EXIT: at-bound-push (was 1)` and the rest of the verify runs. Any
  other red still refuses the push. After the push, `brlr_after_push` posts one
  PR comment and one `prepush-red` stage event, and writes one
  `PREPUSH-RED-PUSHED` line. `block` refuses the push, as before.
- The loop spends only the round's verify budget (`BR_FIX_VERIFY_TIMEOUT`). The
  bound of a round in `bin/fix-round-claim.sh` does not change.
- Each round brief carries `prompts/fix-round.d/plan-paths.md`.

A round that is also red on the typecheck, the unit suite, the closure lint,
ci-local, the selection gate, the repro or the commit author gets no retry.

## Knobs

| Row or knob | Default | Meaning |
|-----|------|---------|
| `prepush.fix_rounds[.<project>]` | seed 1, fallback 1 | Agent calls before the bound, 0..3 |
| `prepush.at_bound[.<project>]` | seed push, fallback block | What a red head does at the bound |
| `run_build.verify.fix_timeout_s[.<project>]` | fallback 1800 | The longest time of one call |
| `BR_LINT_RETRY_MIN_S` (blocked-resolver knob) | 120 | The least time for a call. Below it: no call, and the push is refused |

## Rollback

Set `prepush.at_bound` = `block` to refuse every red head again. Set
`BR_OPT_OFF=bh-11803-lint-retry` to turn the retry off for fix rounds only.

## Evidence in logs

- `LINT-RETRY round r/n session=<sid|fresh> rc=<rc> red=[...]` in
  `logs/blocked-resolver.log`.
- `PREPUSH-RED-PUSHED project= key= head= ids= rounds=` in
  `logs/prepush-gate.log`.
- `state/blocked-resolver/<project>/<key>.lint-retry/`: `verify-first.txt`,
  `gate-<r>.txt`, `run-<r>.txt`, `lints.txt`, `uncommitted.patch`.

## Tests

- `tests/br-lint-retry.bh-11899-test.sh`
