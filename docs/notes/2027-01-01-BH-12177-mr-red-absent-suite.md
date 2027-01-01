# BH-12177: a suite that main does not have is never main-red

Doc: OPERATING

## Cause

Mr Red runs each failing suite of a failed batch on plain main first. For a
suite file that is not there, `mrm_proof_run` prints 127, and the lever recorded
every rc other than 0 as `main-red`. Batch #12176 failed on
`tests/video-limits.bh-12080-test.sh`, which only a member PR adds. Mr Red filed
a false hotfix issue (#12177), tested no member and requeued every member.

## Change

This note supersedes one sentence of the BH-9540 note: "Plain main first: red in
any run = `main-red`". The rule is now:

| Plain main (`checking_base_sha`) | `main` proof row | Next |
|---|---|---|
| has no regular file at the suite path | `absent`, `runs: []` | the suite is proved on each bound member whose merged tree has the file |
| has the suite, and it is red in any run | `main-red`, or `main-slow` for rc 124 | main-side, as before |
| has the suite, and it is green | `green` | the candidates are proved, as before |

- A suite on main that itself exits 127 is still `main-red`. The file decides,
  not the rc (`mrm_has_suite` in `bin/lib/mr-red-map.sh`).
- For an absent suite the signal map is not used, and a member whose merged tree
  has no such file gets no run and no proof row.
- A member that removes a suite that main has is still proved, and is red (127).
- If no bound member carries the suite, the suite is `unproven`. If it is the only
  suite, nothing is requeued or filed, and the lever uses one of its `proof_tries`.
- If the carrier is green alone, the verdict is `flaky`, as for any other suite.
- The culprit comment marks such a suite `(not on plain main: this PR adds it)`
  and says "green" only for the suites that are on plain main.

No knob, table or lane changes.

## Test

`tests/staff-mr-red-absent-suite.bh-12177-test.sh`.
