applies: tests/** test/** **/__tests__/** **/*.test.* **/*.spec.* e2e/** **/fixtures/** **/testdata/**
- **D48 No `$RANDOM` in a test; the determinism lint is red on it.** Use a fixed value or the test's name. And don't name a test variable `D`, `DIR` or `ROOT` and pass it to `find`: the test-impact scanner reads that as a whole-tree scan, and the suite runs on every diff.
