applies: tests/** test/** **/__tests__/** **/*.test.* **/*.spec.* e2e/** **/fixtures/** **/testdata/**
- **D1 Mutation-check before you claim a test.** Deliberately break each core ticket behavior (return null, swap the formula, hardcode a branch) and confirm a test goes red. A suite that stays green under mutation is not done.
