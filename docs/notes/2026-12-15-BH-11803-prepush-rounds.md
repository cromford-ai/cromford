# BH-11803: the pre-push gate runs the missed lint checks, with bounded fix rounds

## Cause

PRs #11782, #11791 and #11798 went red on CI's lint step for a cause that a
check on the box can find. The build path already had one
pre-push gate: `bin/prepush-gate.sh` (BH-7187), run by the `# >>> prepush gate`
span of `bin/lib/rb/pr.sh` before `# >>> pr push`. Its `rules-pack` component
already runs `plan-diff-bind`. Its `fast-lints` component runs
`bin/fast-lints.sh --run --set catalog/prepush-fast-lints.d` (BH-10014). That
set did not hold two checks that CI's lint step runs:

- the hub-load ratchet, `tests/suite-hub-load-ratchet.bh-11460-test.sh` R1
  (#11791, #11798);
- `bin/lib/gh-reason-diff.sh` (#11782). `bin/fast-lints.sh` runs it only with
  no `--set`.

A red gate got exactly 1 fix round, in a new session, then the push was
refused (`REVIEW_BLOCKED prepush-gate`).

## Change

- The existing gate was extended. No second gate was added: the span still
  calls `bin/prepush-gate.sh` only, and the blocked-resolver fix round reads
  the same set directory.
- `catalog/prepush-fast-lints.d/hub-load-scan.txt` and `gh-reason-diff.txt`
  add the two checks. `bin/lib/hub-load-scan.sh` is the R1 scan only (a parity
  copy of the suite's `shl_scan` and `shl_check`). The whole suite ran 220 s on
  a 2-CPU box. The R1 scan ran 0.8 s.
- `bin/lib/prepush-rounds.sh` (prefix `pprd_`) reads the rows and writes the
  fix brief with the exact finding lines.
- The span runs up to `prepush.fix_rounds` rounds. Each round resumes the
  build's execute session (`LADDER_RESUME_SID`) when it can, else a fresh fix
  call. Red at the bound: `prepush.at_bound` = `push` pushes the head, adds a
  PR body section, posts one PR comment that names each red check, and posts
  one `prepush-red` stage event. `block` keeps the old refusal.
- Counter: `GET /api/prepush-red/count?days=<n>` counts the `prepush-red`
  events per project. `bin/pipeline-health.sh` (fragment
  `config/pipeline-health.d/4850-prepush-red-pushed.txt`) writes one line per
  hour to `logs/pipeline-health.log`. It is a measurement, never a page.
- Prompt rules: D75 in `prompts/build-discipline.d/`, and
  `prompts/fix-round.d/plan-paths.md` (a fix round names its new paths in the
  plan's `## Files to touch`).

## Knobs

| Row | Seed | Fallback | Meaning |
|-----|------|----------|---------|
| `prepush.fix_rounds[.<project>]` | 1 | 1 | Fix rounds before the bound, 0..3 |
| `prepush.at_bound[.<project>]` | push | block | What a red head does at the bound |
| `prepush.time_budget_s[.<project>]` | 300 | 300 | Gate time budget, a NOTE only |
| `PREPUSH_RED_EVERY` (pipeline-health knob) | 3600 | 3600 | Seconds between counter reads |
| `PREPUSH_RED_DAYS` (pipeline-health knob) | 7 | 7 | Counter window in days, 1..30 |

## Rollback

Set `prepush.at_bound` = `block` and `prepush.fix_rounds` = `1`. That restores
the old behavior: 1 fix round, then the push is refused. To remove the two new
checks, delete their two files in `catalog/prepush-fast-lints.d/`.

## Not in this slice

Slice C1: the blocked-resolver fix round gets the same same-session loop and
the at-bound push.

## Tests

- `tests/prepush-rounds.bh-11803-test.sh`
- `worker/jobs/test/prepush-red.bh-11803.test.js`
- `tests/prepush-fast-lints-set.bh-10014-test.sh` (S5: 4 to 6 set entries)
