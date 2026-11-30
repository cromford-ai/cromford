applies: tests/** test/** **/__tests__/** **/*.test.* **/*.spec.* e2e/** **/fixtures/** **/testdata/**
- **D63 Prove each new test can fail, on fixtures in the format the real code writes (3 BLOCKs).** Run it red first, or break the code it pins (mutation) and watch it go red (D1). Build fixtures with the real writer, or copy a real sample, never a shape the production code never emits (D4). Seen in #5086, #4977, #4942.

