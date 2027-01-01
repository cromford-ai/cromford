# Human gates: defaults at the deadline

owner: BH-9559.3

Every human gate has a deadline (`deadline_at`). When nobody answers before
the deadline, the hub lane `bin/human-gate-sweep.sh` applies the gate's default,
once, if the gate is defaultable.

## The lane

`bin/human-gate-sweep.sh` runs every 15 minutes on the hub
(`cron/lanes/781-human-gate-sweep.cron`, registry
`catalog/lanes.d/human-gate-sweep.json`, off switch
`flags/lane-off-human-gate-sweep`). Each tick:

1. `POST /api/human-gates/sweep` (`worker/jobs/src/routes/human-gates-sweep.js`):
   - An open gate with no deadline gets `now + human_gate.deadline_hours`. It
     is never defaulted in the same call.
   - An open gate created before `human_gate.sweep_epoch` (the time the
     BH-9581 knob migration was first applied) gets a deadline of at least
     `sweep_epoch + human_gate.deadline_hours`. A gate the contract (BH-9580)
     wrote before this lane existed is not defaulted on the first tick.
   - An open, defaultable gate past its deadline, in a lane of
     `human_gate.sweep_lanes`, moves to `status=defaulted`,
     `answer=default_answer`, `answered_by=default`, `comment_posted=0`. At most
     `human_gate.sweep_max_rows` rows per call; the rest wait for the next tick.
     Its `question_fp` gets `:closed:<id>`, so the same question asked again
     later is a new open gate with a new deadline.
   - The answer also holds the retry list: defaulted rows with
     `comment_posted=0`.
2. A `plan` gate with a comment channel: read the ticket thread first. The
   plan-blocked notice asks the client to "reply here" in plain words, so a
   person's comment of any shape after the gate was asked (not a bot, not one
   of the harness's own Apps, not the notice itself) is the client's answer.
   The lane calls `POST /api/human-gates/close` (lane `plan`): the gate is
   closed, no "No reply" comment, no release, and the plan-blocked flow
   (BH-7719) plans the ticket again from the reply. An unreadable thread: no
   comment, no release, the row is read again next tick.
3. For each other row, write then send: one ticket comment as the App ("No reply by
   <deadline> UTC, so we applied the default: <answer>."), then
   `POST /api/human-gates/comment-posted` (1). A `plan` gate with no comment
   channel (a product board, a slice key such as `BH-9581.1`) is never
   defaulted: the client answers on the board, and this lane cannot read that
   turn. The sweep POSTs `/close` (lane `plan`) and releases nothing. A gate of
   any other lane with no comment channel gets `comment_posted=2` and no
   comment.
4. `hg_release <lane> <repo> <key> <answer>` with `HG_ANSWERED_BY=default`.

A failed comment: no stamp, no release. The row comes back in the retry list on
the next tick. The status move already happened, so the default is never
applied twice. A failed release: one log line and one ALERTS line
(`bin/alert-line.sh --id human-gate-release-<id>`). The row is already
defaulted, so nothing else would show that the ticket did not requeue.

The plan release (`hgr_plan`) runs on a product board only from an owner's
console answer (`Gate g-<id>`), never from a default. It never guesses the
ticket id. On a product board
the board id is not the key's number. The id comes from the tracker (a
GitHub-Issues key's number; a Jira or Linear key itself), then
`state/<project>.keymap.json`, then the key's existing `READY-QUEUE.log` line.
If none of these resolves, the release is refused with rc 7 and nothing is
requeued. The existing queue line's size and kind are kept; with no line they
are `M` and `feature`.

## What is never defaulted

- An irreversible gate (`gate_class=irreversible`): `migration-gated`,
  `hotfix-migration-hold`, `provenance`, `security-allowlist`, and every reason
  with no `human_gate.class.<reason>` row. It stays open after its deadline.
- A gate in a lane outside `human_gate.sweep_lanes` (default
  `plan,conductor,tackler,needs-human`). HOLD and parked gates are asked again
  at their review date instead ([review-dates.md](review-dates.md)).

## Knobs (settings rows)

| Row | Default | Meaning |
|---|---|---|
| `human_gate.default.enabled` | 1 | 0 = the sweep defaults nothing |
| `human_gate.deadline_hours` | 24 | hours from the ask to the deadline |
| `human_gate.sweep_lanes` | `plan,conductor,tackler,needs-human` | lanes the sweep may default |
| `human_gate.sweep_max_rows` | 50 | rows per sweep call |
| `human_gate.sweep_epoch` | first apply time | gates created before it get a deadline of at least this + `deadline_hours` |

The summary line per tick in `logs/human-gate-sweep.log`:
`defaulted N, posted P, released R, retry Q, more=<bool>, replied C, nochannel X, stepdone D; replies: scanned S, answered A`
(C = plan gates closed because the client replied; D = needs-human gates
closed because a person posted `HUMAN-STEP-DONE:` or `RESUME` on the thread).

## A needs-human gate whose step is done

The hold comment tells the person to reply `HUMAN-STEP-DONE: <what you did>`
or `RESUME` on the ticket. That comment lifts the pause (`bin/lib/hold.sh`).
The sweep reads the thread before it defaults a `needs-human` gate, and the
reply intake reads it on every tick. Such a comment after the ask from a
trusted author closes the gate (`POST /close`, lane `needs-human`). No "No
reply" comment is posted and nothing is released. An unreadable thread defaults
nothing; the row is read again next tick.

A trusted author is an OWNER, MEMBER or COLLABORATOR, or a person GitHub says
can write to the repo (`bin/lib/comment-trust.sh`). Anyone else's word counts as
no word, so the gate stays open and its default applies at the deadline. If the
permission of an author cannot be read, the gate is not closed and not
defaulted. One log line names the author, and the next tick asks again.
