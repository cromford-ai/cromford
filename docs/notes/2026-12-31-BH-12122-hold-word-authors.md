# BH-12122: three more readers of hold words check the author

Doc: OPERATING

BH-11957 made `bin/lib/hold.sh` count a hold word only from an author who may write to the repo.
Three other readers still took the word of any person who could comment. They now use the same rule.

## What changed

| reader | before | now |
|---|---|---|
| `bin/human-gate-sweep.sh` (steps 3b and 4) | any person's `HUMAN-STEP-DONE:` or `RESUME` closed a needs-human gate | a trusted author's word closes it |
| `bin/lib/ticket-edges.sh` (`te_holds_from_comments`, the `ticket-holds` wake class) | any person's HOLD or RESUME was a `ticket_holds` row | a trusted author's word is a row |
| `worker/jobs/src/lib/pr-gate-intake.js` (the `issue_comment` webhook) | any non-bot's HOLD, ABANDON or RESUME wrote the `held` gate fact | an OWNER, MEMBER or COLLABORATOR writes it |

The words that match did not change.

## Who is trusted

The two shell readers call `hold__trust` and `believed` in `bin/lib/hold.sh`. An OWNER, MEMBER or
COLLABORATOR counts. For a CONTRIBUTOR or an absent association they read the author's permission on
GitHub, once per login and thread. An author with association NONE is never asked about.

The worker makes no permission read. A CONTRIBUTOR, or a comment with no association, records nothing
there. `bin/pr-state-reconcile.sh` reads the permission and settles `held` on its next sweep (every 15 minutes).

## A permission that could not be read

It is "not known". It is never "no word". Nothing changes, and one log line names the author:

- `logs/human-gate-sweep.log`: `not known if <login> may write to <repo>, so the done word on <repo>#<n> is not counted`.
  The gate is not closed and gets no default comment. The next tick asks again.
- `logs/ticket-edges.log`: `holds <repo>#<n>: cannot read if <login> may write to the repo`. The next wake on the ticket asks again.
- The jobs worker's log: `[pr-gate-intake] hold word not recorded, author not known to have write access: <repo>#<n> by <login>`.

## Limits

- An outsider's done word on a gate past its deadline is as if it were not there, so the default applies.
- If a permission can never be read, the gate waits and writes one line per tick. A trusted author's done word ends it.
- Any person can still hold a ticket with HOLD (`hold_classify`). Only the `ticket_holds` row is not written.
- `ticket_holds` rows from before this change stay.
- `bin/lib/needs-human/release.sh` and `bin/lib/lead-step-done.sh` also read `HUMAN-STEP-DONE:`. This ticket does not change them.

## Tests

`tests/human-gate-author.bh-12122-test.sh`, `tests/ticket-holds-author.bh-12122-test.sh` and
`worker/jobs/test/pr-gate-author.bh-12122.test.js`.
