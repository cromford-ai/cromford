# BH-11961: a badly typed settings row no longer reaches a lane, and a runner for PR code

Doc: OPERATING

## Cause

`lane_knob` in `bin/lib/lane-gate.sh` clamped a settings row only when the row
was a number. It passed any other text through, and `lane_env_apply` exported
it. A lane then used it in `$(( ))`, where bash runs `a[$(cmd)]`. One settings
row could run a command as root on every box. `bin/cost-rollup.sh` is the proven
case.

## Change

- `bin/lib/typed-value.sh` (new): `tv_is`, `tv_or` and `tv_env` check a whole
  value against a type: int, float, enum, slug, path, sha40 or url. A value with
  a newline or another control character fails for every type. The lane gate
  sources the file, so each lane has the functions.
- `bin/lib/lane-gate.sh`: a settings row on a knob whose registry `type` is
  `int` must be a whole integer. If it is not, it counts as absent. The next
  source answers: lane row, env, registry default. A required knob with no
  source left stops the lane with exit 75, as before.
- A box that has the new lane gate and not the new lib uses the same check
  inline. The row never passes.
- `bin/pipeline-health.sh`: `cost.autohalt.effective` says "settings" only when
  the row is a whole integer. A bad row gives the next source, for example "env".
- The runner for PR code (`ur_run`) is not in this PR. BH-11949 adds one,
  `bin/lib/pr-tree-run.sh`, and BH-11962 and BH-11963 use it.

Env values are not checked: they come from a root-only file. `float` and
`number` knobs are not checked here. BH-11962 adds them.

## What to look for

`logs/lane-gate.log`, at most one line per lane, knob and project each hour:

    [lane-gate] <id>[/<project>] <ENV> has a settings row that is not a valid int. IGNORED.

The line never holds the value. To correct the row, set the knob again with
`bin/harness-ctl.sh set <id> <ENV> <n>`.

## Tests

`tests/typed-value.bh-11948-test.sh`, `tests/knob-type-gate.bh-11948-test.sh`
and the case `e` of `tests/cost-autohalt-publish.bh-2397-test.sh`.
