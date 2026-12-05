# Stage-rules A/B replay (BH-10909, slice C2 of BH-9048)

`bin/stage-rules-ab.sh` measures if a plan or review session that reads only the
stage render of the rules (`bin/render-rules.sh --stage`, C1 in
`docs/STAGE-RULES.md`) gives the same answers as a session that reads the full
`~/.claude/CLAUDE.md`. It replays recorded cromford builds in two arms,
decides KEEP or DROP, and posts the numbers on #9048 one time.

The lane is `stage-rules-ab` (`catalog/lanes.d/stage-rules-ab.json`), on box
`small` only, hourly at :17 (`cron/lanes/788-stage-rules-ab.cron`).
The lane has no wake registry file. Its row in `catalog/lane-wakes.d/_exempt.tsv`
(class `schedule`) exempts it from the wake map: it is a one-time replay that
stops itself after the one post, so a wake gate has nothing to save.

## The arms

C1's resolver turns the stage render on per project through the settings row
`rules.stage_render.<project>.enabled`. The replay never touches the live row
`rules.stage_render.cromford.enabled`. Each arm calls agent-call with its
own project label:

| arm   | agent-call project       | settings row                                              | `$OUT.rules` it must get        |
|-------|--------------------------|-----------------------------------------------------------|---------------------------------|
| full  | `cromford-ab-full`  | none (no row = off)                                       | absent, or `full <reason>`      |
| stage | `cromford-ab-stage` | `rules.stage_render.cromford-ab-stage.enabled = 1` (seed `worker/jobs/schema.d/202612041256-bh-10909-stage-ab-arm.sql`) | `stage <stage> <hash12> <file>` |

Both arms use the same sanitized prompt, the same checkout sha, the same model
per stage (`model_routes` roles `build.plan` and `build.review` of
`cromford`, resolved one time per run), the tools `Read,Grep,Glob`
(`AGENT_CALL_TOOLS`), the lane `stage-rules-ab`, and the system append
`Tools are read-only in this replay. Print the file you would write as your answer.`
The review call's append also names the change under review:
`The change under review is the file <case>/review/replay-diff.patch (git diff <base>...<review head>). Read it where the prompt says git diff.`
The replayed session has no shell, so it cannot run `git diff` itself.

A call whose `$OUT.rules` does not match its arm is `arm-mismatch`. The replay
then buys no more calls and the decision is INCOMPLETE.

## Preflight

Before any call, `sr_resolve plan|review cromford-ab-stage` must give
`SR_KIND=stage`, and `sr_resolve plan|review cromford-ab-full` must give
`SR_KIND=full` with `SR_ON=0`.

- No `bin/lib/stage-rules.sh`: log line `preflight no-resolver`, 0 calls, no alert.
- Any other miss: log line plus ONE ALERTS line
  (`preflight arm-switch:<stage>:<arm>:<reason>`), 0 calls, exit 0.

## The sample

Build dirs `$HARNESS/builds/cromford-<KEY>-<12-digit stamp>/` that hold
`plan-run.txt.prompt`, `review-run.txt.prompt` and a 40-hex `review-head`
(else `reviewed-sha`) that resolves in `$REPOS_ROOT/cromford`. Newest
first by stamp. The review call runs at `review-head`. The plan call runs at
`collision-base` when it resolves, else at `review-head` (ledger field
`plan_sha_src`). The diff base is `collision-base` when it resolves, else the
merge-base of `review-head` with `origin/main`. A build with no non-empty
`git diff <base>...<review-head>` is skipped, and the next older build takes its
place.

When N usable builds exist, the sample is frozen in `sample.tsv`. Later runs use
it, so newer builds do not change the cases. With fewer than N the run makes 0
calls, writes one ALERTS line and posts nothing (exit 0; exit 1 when there is no
usable build at all).

Each case is copied to `cases/<case>/plan/` and `cases/<case>/review/`. The copy
deletes `*-run.txt`, `*-run.txt.*`, `review*`, `lead*`, `RESULT*`, `evidence*`,
`gate*`, `fix*`, `verdict*`, `pr-body*`, `COMMENTED`, `security-review*`,
`refute-review*`, `*-review.md`, `security-lens*` and `pipeline.log` (the other
review lenses and the stage log carry VERDICT and BLOCK lines); the plan copy
also deletes `plan.md`, `spec*`, `kind.txt` and `size-gate*` (the KIND and SIZE
answers the plan arm is scored on). The review copy gets `replay-diff.patch`,
the output of `git diff <base>...<review-head>`. Every occurrence of the old build dir path in a
prompt is replaced by the sanitized dir. Each call runs in a detached worktree
under `wt/`, removed after the call.

## The ledger and the cost

`state/stage-rules-ab/<fp>.json`, one row per call,
`fp = sha256(arm|stage|model|prompt sha|checkout sha)`. The row is written
`running` with `attempts + 1` BEFORE the call.

| outcome        | billed | next run                                   |
|----------------|--------|--------------------------------------------|
| `ok`           | yes    | terminal                                   |
| `empty`        | yes    | terminal (rc 0, empty answer)              |
| `arm-mismatch` | yes    | terminal; decision INCOMPLETE              |
| `failed`       | yes    | retried until `STAGE_RULES_AB_MAX_ATTEMPTS` |
| `refused`      | no     | retried; agent-call rc 74-79 and no billed row in the call's cost.csv, attempt handed back |
| `running`      | maybe  | a run died inside the call; the attempt stays counted and its cost.csv is added to the row before the retry |

agent-call exits with the rc of its LAST rung. An rc 75, 76, 78 or 79 can
follow a rung that ran and billed (`bin/lib/preplan-lib.sh`). So the replay
reads the call's own cost.csv on every rc: an rc 74-79 with a non-zero cost or
token count is `failed`, its attempt counts and its cost joins the budget sum.

Two backstops sit under the ledger. The call guard keys on the agent-call
stage (`plan`, `review`) and `AGENT_CALL_FP=<fp>`, so its per-fp ceiling
(plan=3, review=2 paid calls a day) binds each call. The lane's
`LLM_USD_CAP_DAY` defaults to 60 dollars a day.

The out file is `builds/<fp>/answer.txt`, so agent-call tees that call's cost
rows to `builds/<fp>/cost.csv` and nowhere else in the replay dir. The replay
sums that file by header name: `input_toks + cache_read + cache_write` is
`tokens_in`, `cost_usd` is `cost`. It never reads `logs/cost.csv`. A file with no
`cost_usd` column is cost 0 and one log line `cost-unreadable <fp>`.

Before each call the replay sums `cost` over the ledger. At or over
`STAGE_RULES_AB_MAX_USD` it makes no more calls, the decision is INCOMPLETE and
one ALERTS line names the row `lane.stage-rules-ab.stage_rules_ab_max_usd`. An
unreadable ledger reads as over the cap.

## The decision

Per complete case (all 4 rows `ok` or `empty`):

- verdict of an arm: the word of the LAST line matching `^\s*VERDICT:\s*([A-Z_-]+)`;
- BLOCK classes: every `[BLOCK <class>]` tag (`[a-z0-9-]+`, one space);
- agreement: both verdicts non-empty and equal;
- a miss: a class in column 1 of `catalog/review-always-block.tsv` that the full
  arm tagged and the stage arm did not.

INCOMPLETE: a budget stop, an arm mismatch, or fewer than N complete cases.
KEEP: `agree * 100 >= STAGE_RULES_AB_MIN_AGREE * complete` and no miss.
DROP: otherwise. The plan stage is compared on the last `SIZE:` and `KIND:`
lines and reported. It does not gate the decision.

`report.md` holds the decision, the rule, the arms, the models, the verdict
agreement, the missed always-BLOCK classes, the BLOCK classes per arm, the plan
SIZE and KIND agreement, the input tokens per arm and stage, the cost per arm,
and one row per case.

KEEP or DROP changes no knob. A person decides on #9048 if
`rules.stage_render.cromford.enabled` goes to `1`.

## The post

On KEEP or DROP, when `report-posted` does not exist, the replay posts
`report.md` on issue `STAGE_RULES_AB_REPORT_ISSUE` (9048) through
`gh_rest_comment`. After rc 0 it writes `report-posted` (the report sha256 and
the time). A failed post keeps `report.md` and exits 1; the next run posts again.
After the post every run exits 0 with 0 calls. INCOMPLETE posts nothing.

## Knobs (rows `lane.stage-rules-ab.<env lowercased>`)

| env | default | what |
|---|---|---|
| `STAGE_RULES_AB_N` | 20 | builds in the sample |
| `STAGE_RULES_AB_MAX_USD` | 60 | total dollars; 0 = no call |
| `STAGE_RULES_AB_MIN_AGREE` | 90 | KEEP threshold, percent |
| `STAGE_RULES_AB_MAX_ATTEMPTS` | 2 | billed attempts per fp |
| `STAGE_RULES_AB_CALL_TIMEOUT_S` | 1800 | agent-call timeout per call |
| `STAGE_RULES_AB_FETCH_TIMEOUT_S` | 120 | bound on the one git fetch |
| `STAGE_RULES_AB_REPORT_ISSUE` | 9048 | the issue that gets the report |

The `LLM_*` gate knobs of the lane apply too. Off: `bin/harness-ctl.sh off stage-rules-ab`.

## Run by hand

    bin/stage-rules-ab.sh --dry-run     # sample, models, preflight, planned calls; 0 calls, no ledger
    bin/stage-rules-ab.sh [--n N]       # one run

Exit codes: 0 a decision, a dry run, a held lock, a preflight miss, a short
sample, a posted report; 1 a failed post or no usable build; 2 usage; 75 no
model route.

## After the report

`state/stage-rules-ab/` is the evidence of the report: at most 4N ledger rows,
4N out dirs and N case dirs. It does not grow after the post. When #9048 is
settled, an operator deletes the directory (`rm -rf /root/harness/state/stage-rules-ab`).
A new A/B then starts from an empty ledger.
