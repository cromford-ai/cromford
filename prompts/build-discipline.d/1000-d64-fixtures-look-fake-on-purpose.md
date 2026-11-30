applies: tests/** test/** **/__tests__/** **/*.test.* **/*.spec.* e2e/** **/fixtures/** **/testdata/**
- **D64 Fixtures look fake on purpose.** An IP in a test is RFC 5737 (`192.0.2.x`, `198.51.100.x`, `203.0.113.x`), never a tailnet `100.64/10` or an RFC1918 address. A fake token or secret has the word `fixture` in its value (`tok-fixture-1`). No real hostname, tailnet name or client name. `bin/fixture-hygiene.sh` (rules pack) is red on a new test line that breaks this, and the verify step runs gitleaks with `GITLEAKS_REQUIRED=1`.
The reasons and knobs for D64 are in docs/notes/2026-10-10-BH-5789-fixture-hygiene.md.

