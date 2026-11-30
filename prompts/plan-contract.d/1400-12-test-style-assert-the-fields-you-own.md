applies: always
## 12. Test style: assert the fields you own (BH-5792)

- An acceptance test asserts the fields this ticket owns (`.ready`, `body.accounts`, the rows it writes), never the whole payload. A whole-output pin breaks when another ticket adds an unrelated key (#4126 after BH-4010).
- A whole-output pin is allowed only in a contract test: a file named `*.contract.test.*`, or a file with a `# contract-test` (or `// contract-test`) line in its header.
- An acceptance test in a plan names the fields it asserts.
- `bin/test-payload-pin-lint.sh` reports a new whole-payload compare. It is a warning (`mode warn` in `catalog/payload-pin-lint.conf`), not a gate. docs/TESTING.md has the reasons.

