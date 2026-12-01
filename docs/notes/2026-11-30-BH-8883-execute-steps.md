# a big plan runs its execute stage as per-step sessions, one commit per step (BH-8883)

Doc: CHECKPOINTS

## Why

project-6-os TK-3225: one execute session got an 8-step, 48.5 KB plan. It read
54.2M cache-read tokens, changed 0 files and cost $17.10. BH-8868 (#8878)
stops such a session early. This note covers the rest of that ticket, Fix 3:
a big plan does not go to one session at all.

## What changed

- `bin/lib/execute-steps.sh` (new). `es_want_split` counts the plan's steps
  (one colon-anchored `VALIDATE:` line per task, outside fences and the
  contract sections) and its bytes, and makes no call. `es_run` deals the
  steps into sessions and runs each one through the stage's own
  `CC execute`, with a step note before the unchanged execute prompt.
- `bin/lib/rb/execute.sh`. The `# >>> execute prompt` block runs `es_run`
  when `es_want_split` says split, and the one `CC execute` call otherwise. A
  checkpoint-brief start (BH-9123) and a replan on branch (BH-9672) always run
  whole. The checkpoint skip also requires that `es_resume_pending` is false.
- `config/rb-plan.d/0300-defer-top.txt` (rendered to `bin/lib/rb/plan.sh`).
  `CC()` gives the outfile `execute-step-<s>-run.txt` the call fingerprint
  `$BUILD_CALL_FP:execute-step-<s>-run.txt`. Step s of a rebuild of the same
  ticket on the same main is the same work to the call guard (K3) and the
  agent-call ledger.
- `catalog/lanes.d/_lib.execute-steps.json` (new): the 3 knobs.

## The knobs

| Knob | Default | Settings row | Meaning |
|---|---|---|---|
| `EXECUTE_STEP_SPLIT_STEPS` | 8 | `lib.execute-steps.execute_step_split_steps` | Split when the plan has more steps. 0 = off. |
| `EXECUTE_STEP_SPLIT_KB` | 40 | `lib.execute-steps.execute_step_split_kb` | Split when the plan is larger (KB of 1024 bytes). 0 = off. |
| `EXECUTE_STEP_MAX_SESSIONS` | 8 | `lib.execute-steps.execute_step_max_sessions` | The most sessions. Under 2 reads as 2. |

A plan with fewer than 2 steps always runs whole. Both split knobs 0 = never
split. All sessions share `EXECUTE_TIMEOUT_SECS`, so the stage bound does not
grow.

## The step lines

After each session the harness writes:

- rc 0: one commit `<KEY> step <s>/<N> [p<hash8>]: <label>`. It is an empty
  commit when the session changed nothing or committed its own work, so every
  finished step, the last one too, has its line.
- rc not 0, with work: one commit `<KEY> step <s>/<N> [p<hash8>] partial: <label>`.
- rc not 0, with no work: no commit.

`<hash8>` is the first 8 hex of the sha256 of `execute-steps.plan.tsv` plus
the session count. It binds the line to the plan and the split.

## The resume rule

`es_resume_point` reads every message line of `$BASE..HEAD` (`%B`, not only
the subjects) and keeps the highest k of the lines
`^<KEY> step k/N [p<hash8>]: ` for the current plan. `CKPT_SQUASH_WIP` keeps
every non-wip message line in the squashed body, so the answer is the same
before and after a squash. These lines never count as done: a `partial` line,
another KEY, another hash, another N, a line that does not start the message
line.

`es_resume_pending` is true only when the plan splits, the branch carries a
`<KEY> step` line (done or partial) of THIS plan hash, and the highest done k
is less than N. A branch with step lines of another plan hash only is not
pending: the ordinary checkpoint skip fires. When it is true, the checkpoint
skip does not fire, and `es_run` starts at session k+1.

A whole execute call that ends rc 0 while the split is open (a BH-9123
relaunch in this build, or a checkpoint-brief start or a replan on branch in a
later build) finished the plan. `es_relaunch_done` then writes the split's
`N/N` done line, so a later entry of `rb_execute` skips and pays for nothing.

## A stop

`es_run` stops at the first step with rc not 0, and before a session when the
time budget is spent. Then `execute-run.txt` and its sidecars (`.json
.session .class .noprogress .ctxkill`) are a copy of the last step that ran,
and `es_run` returns its rc. The result block and the BH-9123 relaunch loop
then act as for one whole session: 124/143/a context kill relaunch from the
checkpoint brief (one whole session, no new split), 0/1/74/75 end the loop, a
call-guard refusal defers or parks, a no-progress stop ends
`EXECUTE_EMPTY EXECUTE_NO_PROGRESS`. A spent budget returns 124, and
`execute-run.txt` holds the one line
`EXECUTE_STEPS time budget spent before session <s> of <N>`.

## Build-dir files

- `execute-steps.plan.tsv`: one row per step (`n`, label, VALIDATE line).
- `execute-steps.txt`: one row per session (`s N first last rc outcome sha12 seconds`).
- `execute-step-<s>-run.txt` and its sidecars: the output of session s.
- `execute-steps-all.txt`: every session's output, in order, each with an end line.
- `pipeline.log`: the `EXECUTE_STEPS:` lines (the decision, each commit, a stop).

## Not built

- The sizer path that files child tickets ("or the sizer splits the ticket").
- The gates stage's branch adopt path still takes only branches with wip
  commits. A dead split with step commits and no wip commit is not adopted.
  The next build starts a fresh branch, and its step calls count on the same
  step fingerprints.

## Test

`HARNESS_TEST_SANDBOX=1 bash tests/execute-steps.bh-8883-test.sh`
