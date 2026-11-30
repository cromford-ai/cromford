applies: always
## 2. Decomposition rules (from pilot 1321, kept)

- Tracer first: unit 0 is the thinnest end-to-end slice (real trigger → persisted result → observable outcome) and commits the shared names it really uses as working code, not skeletons. Units slice by user capability, not by layer; a layer split is a decomposition failure. Every unit names its observable outcome.
- Units own disjoint files; anything two units would touch belongs to unit 0. Semantic dependencies sequence (blocked-by); parallelize only true independents. Prefer few, chunky units.
- Every sub-ticket carries the whole-feature brief + the FULL invariants section, its exact files, a pattern-pointer to copy, concrete acceptance tests (red-first), and non-goals.
- Bounce rule: needing a file outside scope = stop and report, never improvise.
- Tier gate: a unit routes cheap only if the plan compiled all four spec parts AND no invariant's implementation lives inside it undesigned. Invariant-bearing wiring (the unit that persists state or orders side effects) gets its invariant decisions made in the plan, not by the builder.

