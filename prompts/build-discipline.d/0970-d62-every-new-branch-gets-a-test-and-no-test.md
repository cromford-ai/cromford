applies: always
- **D62 Every new branch gets a test, and no test gets weaker (4 BLOCKs).** Each new `if`, `case` arm or exit path has a case that drives it. Never loosen an assertion, a count or an expected string to get green; a changed expectation is a `TEST-CHANGE:` block with the reason (D42). Seen in #5302, #4977, #4761.
