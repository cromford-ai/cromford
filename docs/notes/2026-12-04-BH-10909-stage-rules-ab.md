# BH-10909: the stage-rules A/B replay and report (slice C2 of BH-9048)

Ticket: example-org/cromford#10909. Parent: #9048.
Doc: STAGE-RULES-AB

## What changed

- `bin/stage-rules-ab.sh` (new): replays the 20 newest recorded cromford
  builds (plan + review) with the full rules and with the stage rules, on the
  same model per stage. Ledger per call fingerprint, written before the call.
  Cost from each call's own `cost.csv`. Budget knob. KEEP or DROP, posted on
  #9048 one time.
- The replayed review reads the change from `cases/<case>/review/replay-diff.patch`
  (`git diff <base>...<review-head>`), because the session has no shell. The
  sanitized inputs also lose the other review lenses' answers and, for the plan
  arm, the recorded KIND and SIZE answers.
- Lane `stage-rules-ab` on `small`, hourly (`catalog/lanes.d/stage-rules-ab.json`,
  `cron/lanes/788-stage-rules-ab.cron`).
- Seed row `rules.stage_render.cromford-ab-stage.enabled = 1`, the stage
  arm's switch. The live `cromford` row is not touched.
- LLM site `catalog/llm-sites.d/9048-stage-rules-ab.json`; state path class
  `stage-rules-ab` (`box-local`).
- Seed fragment `worker/jobs/schema.d/202612041256-bh-10909-stage-ab-arm.sql`
  also seeds the lane's day cap `lane.stage-rules-ab.llm_usd_cap_day = 60`. The
  registry default of `LLM_USD_CAP_DAY` stays 0.
- Row `stage-rules-ab<TAB>schedule<TAB>...` in `catalog/lane-wakes.d/_exempt.tsv`.
  The lane has a cron cadence and no wake registry file, so the census suites
  (`tests/cron-shrink.bh-9073-test.sh` C1, `tests/lane-wake-map.bh-9073-test.sh`
  M1) need the row. Class `schedule`: the lane stops itself after the one post.

## Why

#9048: "A/B before keeping it". A stage session must give the same review
verdicts and must not miss an always-BLOCK class before the stage render is
turned on for a real project.

## Default

The lane is on. It makes 0 calls until C1's resolver and the seed row answer
the preflight, and 0 calls after the one post.

## Test change

`tests/stage-rules.bh-10908-test.sh` K1 asserted that the jobs schema seeds no
`rules.stage_render.%.enabled` row. This slice seeds exactly one, for the replay
label `cromford-ab-stage`, which no fleet.conf project uses. K1 now refuses
every other `.enabled` row, asserts the replay row is exactly `1`, and fails if
the label ever becomes a fleet.conf project. `tests/stage-rules-ab.bh-10909-test.sh`
case P4 runs the real C1 resolver against the rows the schema seeds.
