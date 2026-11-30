applies: always
## 14. `## Spec changes from comments` (BH-5799)

- Read the ticket thread newest first. The plan carries a `## Spec changes from comments` section with one line per comment that changes scope: a new or removed column or field, a cadence, "do not merge", an input folded in, a narrowed or reversed body item.
- Each line starts with the comment id (the number after `#issuecomment-` on a GitHub issue), then the author, then what changed and which task delivers it. If no comment changes scope, the section is the single line `none`.
- On a GitHub-issue project, `bin/lib/plan-thread.sh` refuses a plan when a comment by a person or our App is newer than the plan's stamp (`plan-thread-at`) and plan.md does not cite its id. A reused or adopted plan is refused before the checkpoint and planned fresh in the same run. A plan refused at the top of the review stage ends `PLAN_STALE` with plan.md moved to `plan.md.thread-refused`. `PLAN_THREAD_GATE_ENFORCE=0` makes both a warning.
- The section rides into the PR body. The lead review checklist (item 1) compares it with the thread.
- `bin/plan-gate.sh` never scores this section as tasks.

