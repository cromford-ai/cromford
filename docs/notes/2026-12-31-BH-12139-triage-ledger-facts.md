# A triage shard gets the build ledger as facts (BH-12139)

Doc: OPERATING

## What was wrong

Since BH-11957 a triage session runs in the egress fence. It has no `HARNESS_SECRET`, so each `jobs-client.sh` read in the session fails. On 2026-12-31 the session for project-3 TK-986 wrote "the ledger could not be read this tick" and deferred. A released ticket could stay deferred, because the session could not see the release.

## What changed

- `bin/triage-shard.sh` runs outside the fence. After it owns the ticket, it reads the ticket's abandon ledger row and its build queue row, one GET for each and no retry.
- `bin/lib/triage-ledger-facts.sh` adds them to the end of the prompt as the `BUILD LEDGER FACTS` section: status, times and reason.
- Each row has one of three answers: the row, `no row`, or `could not be read`. A failed read is never `no row`. A ticket whose board key is not known is not read.
- The advice in the section follows the launch gate (`bin/lib/rb/gates.sh`). A `released` ledger row outranks an old queue row that says `ABANDONED by the blocked-resolver`.
- The triage contract has a `BUILD LEDGER:` line for every triage session. The single-session tick gets this line and no section.
- The session still has no secret. The launch gate still decides at launch.

## Look for

`grep 'ledger facts:' /root/harness/logs/<project>.log`:

`[project-3/TK-986] ledger facts: TK-986 abandon=released queue=none`

`unreadable` for both rows with `(the ticket's board key is not known)` means that the shard's key has no board label: no prefix in `prompts/<project>.md`, or no entry in `state/<project>.keymap.json`.

## The switch

Knob `TRIAGE_LEDGER_FACT_CHARS` on the `run-triage` lane (row `lane.run-triage.triage_ledger_fact_chars`, default 300) is the most characters of each reason. 0 turns the section and its reads off.

## Not changed

A release alone does not start a new shard. The fingerprint brake waits for a change on the ticket or for its time limit. The next shard then sees the release.
