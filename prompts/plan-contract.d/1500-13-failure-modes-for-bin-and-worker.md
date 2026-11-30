applies: always
## 13. Failure modes for bin/ and worker/ changes (BH-5800)

47 of the 66 logic-bug BLOCK findings in the 2026-10 review-block analysis
fell into six patterns a plan can answer before any code. A plan that changes
a file under `bin/` or `worker/` carries a `## Failure modes` section with one
bullet per heading below, in the form `- <Label>: <answer>. Test: <the
acceptance test>`, or `- <Label>: n/a — <why it does not apply>`. Each answer
becomes an acceptance test.

- **Decision rule:** for each decision rule, a table of 2 or more cases on
  each side, including the edge case (14 BLOCKs: a rule matched the wrong cases).
  The table includes the near misses for that rule: negated text ("NOT in
  C1"), partial or substring matches, other output formats and tool versions
  (npm "npm error" vs "npm err!", a bare HOLD line), data past the first page,
  state that children inherit, cases an earlier filter already removed
  (in-flight, other board types), and success lines that print next to
  errors. Take each case from production logs, live data or the real tool.
  When no live source can be read, use a fixture or the vendor docs and mark
  the case `source: assumed`. A case whose side is unknown stops the plan as
  PLAN_BLOCKED; a missing source does not. A test asserts every case (one
  table-driven test is enough).
- **Exit paths:** for each exit path, the state it leaves and the budget or
  counter it touches (9: a failure path left a stuck state or burned a budget).
- **Writer/reader round-trip:** for each new format, every writer and every
  reader, and a test that round-trips it (8: a short sha against a 40-hex).
- **Alert or freeze blast radius:** for each new alert or freeze, its
  worst-case count on the first tick and its scope (8: 665 pages on the first
  tick).
- **Defaults in prod:** for each new knob, its default in prod and why (4: the
  feature off in prod, or a shadow mode that does real work).
- **Status evidence:** for each status or report line, the evidence that makes
  it say "done" (4: done reported when nothing happened).

The headings are data in `catalog/plan-failure-modes.tsv`. `bin/plan-gate.sh`
refuses a plan that names a `bin/` or `worker/` path without them (an
`UNTRACED: failure modes — <label>` line, the same repair pass, then
PLAN_MALFORMED). The lead review checks each answer against the diff.

