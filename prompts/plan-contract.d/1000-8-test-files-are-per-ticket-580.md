applies: always
## 8. Test files are per-ticket (#580)

Test files are the fleet's largest merge-conflict surface: 20 of 24 unresolvable
conductor cases were siblings appending cases to the same shared
`tests/<tier>/<area>.test.ts`. Two builds that touch no product file in common
still collide there, and the conflict surfaces at merge time, hours after either
of them could cheaply have been told.

- **New test cases go in a NEW file named for the ticket**:
  `tests/<tier>/<area>.<key-lower>.test.ts`, shell suites
  `tests/<area>.<key-lower>-test.sh`. Name that file in the plan's
  files-to-touch — it is what the executor is handed.
- **One exception**: the ticket's scope is to CHANGE an existing test's
  behaviour — a bug reproduction that belongs next to the case it fixes, a spec
  change to a case that already exists. Then the shared file is the right file
  and the plan says which case it is changing.
- The rule is applied twice before a planner ever sees it, from one definition
  in `bin/lib/test-home-lib.sh`: `bin/planned-files-cheap.sh` rewrites a shared
  test path in the pre-plan list to this ticket's own name (recording the swap
  at `state/preplan-files/<project>-<KEY>`, and leaving a `KIND: bug` ticket
  alone), and `bin/run-preplan.sh` interpolates the same sentence into the
  pre-plan prompt.
- **Kill switch**: `flags/test-reroute-off` — the file form, which works from
  any lane because the pre-plan pass reads it off `$HARNESS` — or
  `TEST_REROUTE=0` in the environment that lane runs with. Either one turns the
  list rewrite off. It does not silence the planner sentence, which is a
  sentence and costs nothing to ignore.

- **Fixtures in the plan's tests look fake on purpose (BH-5789).** Name RFC 5737 addresses (`192.0.2.x`, `198.51.100.x`, `203.0.113.x`) and tokens with `fixture` in the value. Never a tailnet `100.64/10` or RFC1918 address, a real hostname or a client name. `bin/fixture-hygiene.sh` refuses the new test lines that break this.

