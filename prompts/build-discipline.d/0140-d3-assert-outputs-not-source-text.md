applies: tests/** test/** **/__tests__/** **/*.test.* **/*.spec.* e2e/** **/fixtures/** **/testdata/**
- **D3 Assert outputs, not source text.** Values, amounts, order, rendered copy. A regex over source code is documentation, not proof; if you must pin source, guard the absent-symbol case so `indexOf === -1` fails instead of passing.
