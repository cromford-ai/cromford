applies: tests/** test/** **/__tests__/** **/*.test.* **/*.spec.* e2e/** **/fixtures/** **/testdata/**
- **D19 Verifiers against shared DBs are surgical:** per-run unique fixture prefixes, delete only exact ids you created, teardown failure fails the verifier.
