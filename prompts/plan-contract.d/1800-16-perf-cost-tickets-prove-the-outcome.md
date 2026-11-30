applies: always
## 16. Perf/cost tickets prove the outcome (BH-6372)
- A ticket is perf/cost when `bin/lib/perf-ticket.sh` (`pt_classify`) says so. The rules are data in `catalog/perf-ticket.tsv`: a label, a title or body phrase, or a `Target metric:` line in the body.
- The plan carries a `## Target metric` section with one line `Target metric: <metric-id> from <current number> to <target number> [<unit>]`. The id is lower-case `a-z0-9-`. The two numbers differ.
- The `## Acceptance tests` section has ONE item for an outcome replay over the last `OUTCOME_REPLAY_N` real inputs (default 50, knob in `catalog/lanes.d/_lib.perf-ticket.json`). The item reports the metric and the top miss reasons.
- The same item names a hit rate for every fallback or escalation path the change adds or keeps.
- The plan says that the PR body reports the result in an `## Outcome replay` section. That section starts with the same `Target metric:` line and a `measured: <number>` line.
- `bin/lib/perf-plan-rule.sh` puts this rule into the plan prompt (`pt_plan_rule`). The plan stage passes `PLAN_GATE_PERF=1` to `bin/plan-gate.sh` for a perf ticket. A plan with a `## Target metric` heading is checked too.
- `bin/plan-gate.sh` refuses a perf plan with a gap: one `UNTRACED: outcome replay — <gap>` line per gap and `PLAN_OUTCOME_REPLAY: missing`. Then the same repair pass runs, then PLAN_MALFORMED. `PLAN_GATE_ENFORCE=0` makes it a warning, like every plan-gate refusal.

