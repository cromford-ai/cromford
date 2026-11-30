applies: tests/** test/** **/__tests__/** **/*.test.* **/*.spec.* e2e/** **/fixtures/** **/testdata/**
- **D47 A fixture secret carries a visible marker inside the value**, a word like `fixture` or `example`, so the leak guard and a reader both know it is not real. Never a realistic key with nothing in it that says fake.
