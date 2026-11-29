stages: fix

## Repair runs only the tied tests (BH-10204)

REPAIR TESTS (BH-10204, 2026-11-26). A repair is a fix round on a branch that a review, a CI run or a queue run found red. It runs only the tests that its changed files map to.
- A repair push runs the tied set plus the always set. It never runs the whole suite.
- The tied set is the changed test files, the tests mapped from the changed source files, and the tests that failed on the earlier head.
- The map comes from file paths. It never comes from a description of the change.
- A path that the map does not cover runs everything.
- An empty tied set with a changed source file runs everything. A run never has 0 tests.
- The whole suite runs one time on the tree that lands (the queue) and nightly on main.
- A re-run with no new commit runs only the failed tests.
- Only the owner changes the always set or the run-all list.
Verify a repair with `"$HARNESS/bin/verify-repair.sh"`. Never `npm run build`, `pnpm test:unit` or `npx vitest run` with no file in a fix round. A PreToolUse hook refuses those commands in a fix round. The knob `REPAIR_SELECT=0` (row `lib.repair-tests[.<project>].repair_select`) turns the rule off.
- A project selector is `scripts/ci/plan.mjs`: input `--changed <file>` (one path per line) and an optional `--failed <file>`, output JSON `{"plan":"all"|"files","reason":"...","files":[...]}`. Without it, `bin/lib/test-select.sh` uses its own map (`tests/impact-map.json`, `tests/static-guards.txt`).
- In cromford the always set (`catalog/test-impact-always.txt`) holds the whole-repo lints `tracker-direct-calls-ratchet.bh-7919` and `gh-rest-no-subshell-lint.sh`. The other whole-repo lints, `lanes-registry-test.sh`, `no-state-files.bh-4159`, `no-flag-files.bh-4154`, `say-is-a-function-not-tts-test.sh` and `bin/render-split.sh --check` (`tests/render-split.bh-9704-test.sh`), are not in the always set (it has a size bound). The merge queue runs them.
