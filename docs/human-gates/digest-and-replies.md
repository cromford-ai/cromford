# Human gates: digest and replies

owner: BH-9559.4

## The digest

The daily digest (`bin/daily-digest.sh`) carries one section, "Open questions
for you (<n>)", from `GET /api/human-gates/open?order=digest`
(`worker/jobs/src/routes/human-gates-answer.js`). The section is built by
`dg_human_gates_section` (`bin/lib/daily-digest-human-gates.sh`) and rides on
the one existing send (`bin/archie-tg-send.sh`). There is no second channel.

- Irreversible gates come first, oldest first, each with its age
  ("open 3d 4h") and the reply line.
- Then each defaultable gate, oldest first, with its recommended answer, its
  default and deadline, and the one-tap reply `Gate g-<id> 1`.
- A conductor gate shows its next step and the note form `Gate g-<id> <note>`,
  never `Gate g-<id> 1`: no answer forces a conductor park open (BH-9581
  review); an answer starts the conductor's own re-check.
- A needs-human gate offers `Gate g-<id> done: <what you did>`, or
  `HUMAN-STEP-DONE: <what you did>` on the ticket, never `Gate g-<id> 1`.
- `human_gate.digest.enabled=0`, a 404 from the route, or another failure:
  no section (a note line in `logs/daily-digest.notes.log`). The digest is
  still sent.

## Console replies

`bin/unblock-reply.sh intercept` (called by `bin/orchestrate.sh`) reads one
line, with the same owner check as a `Tackler` reply:

    Gate g-<id> 1          take the gate's recommended answer
    Gate g-<id> <text>     answer with <text>

A `needs-human` gate releases only on a done answer (BH-9581 r2):
`Gate g-<id> done: <what you did>` on the console, or
`ANSWER g-<id>: done: <what you did>` on the ticket. The seam then posts ONE
comment on the ticket as the App, tagged with the gate id:

    HUMAN-STEP-DONE: <what you did>

    <answerer> answered gate g-<id> through the console.
    <!-- hg-done:g-<id> -->

`bin/lib/hold.sh` and `bin/lib/needs-human/release.sh` hear that comment as a
done only when it opens with `HUMAN-STEP-DONE:`, carries the `hg-done` tag
and comes from an App in `HARNESS_SELF_APPS`. The pause lifts on the next
read, and the gate closes. The reply says "HUMAN-STEP-DONE is posted on
<KEY>". `Gate g-<id> 1` (the recommended text) or any other text is a note:
the row stays open, and the reply names the `done:` form. A person can still
post `HUMAN-STEP-DONE:` on the ticket by hand; `bin/human-gate-sweep.sh`
reads it and closes the gate.

The reply posts `POST /api/human-gates/answer {id, by: console}`, then runs
`hg_release <lane> <repo> <key> <answer>` once per changed row, with
`HG_ANSWERED_BY=console` and `HG_ANSWERER=<owner email>`. A second reply finds
nothing open and says "already answered". A `hold` or `parked` gate stays open
after an answer: the answer is stored and its review date moves one
`human_gate.hold_review_days` window. Only removing the label closes it. A non-owner gets one line and no
request. `Tackler u-<hex> …` replies keep their own path.

## Ticket replies

`bin/human-gate-sweep.sh` also reads the ticket thread of open answerable
gates (lane not `hold`/`parked`; issues boards only, at most
`human_gate.reply_scan_max` tickets per tick, oldest gate first). A comment
counts only when its author is a person (never a bot) with
`author_association` OWNER, MEMBER or COLLABORATOR, the filter of
`bin/lib/console-qa-gate.sh`. One comment answers one gate:

    ANSWER g-<id>: <text>   answers gate <id> of this ticket
    ANSWER: <text>          answers the ticket's gate only when it has exactly
                            one open answerable gate; with two or more it
                            answers nothing (one log line)

The gate must be older than the comment. The newest such comment per gate
wins: `POST /api/human-gates/answer {id, by: reply}`, then `hg_release` for
that row's lane, with `HG_ANSWERED_BY=reply` and
`HG_ANSWERER=<login>@users.noreply.github.com`.

## The release seams

| Lane | Seam | What a person's answer does |
|---|---|---|
| `plan` | `hgr_plan` | a console answer is first posted on the ticket thread through `bin/trk` (the planner reads the thread, not the queue line), then the ticket is requeued (`bin/queue-line-put.sh`) under its resolved board id; rc 7 when the id does not resolve ([defaults.md](defaults.md)); rc 8 when the thread post fails: nothing is requeued, one alert line names the answer, and the reply says so |
| `conductor` | `hgr_conductor` | starts one keyed conductor re-check of the PR (`kw_conductor`): rc 0 launched, rc 6 not launched. No label, no verdict, no GitHub call. The park lifts only when its cause is gone; the row stays open with the answer as a note, and the sweep reads no `ANSWER:` comment for it (docs/human-gates/conductor.md) |
| `tackler` | `hgr_tackler` | `bin/unblock-reply.sh gate-answer <p> <KEY> 1 <email>` records option 1 on the open card |
| `needs-human` | `hgr_needs_human` | a `done: <what>` answer from the console or the thread: reads the thread once (`nh_release_evidence`); if no done is there, posts ONE `HUMAN-STEP-DONE:` comment as the App, tagged `<!-- hg-done:g-<id> -->`, then closes the gate. rc 6 for `1` or any other text (nothing posted), rc 4 for a `default` source or no answerer, rc 5 with no ticket thread (a product board), rc 1 when the read or the POST fails (the gate stays open). It writes no `human-step-done` row |

Every seam calls the guard `hg_release_allowed` first: the default answer or
`hold` does nothing (rc 0); a `default` answer on an irreversible reason, or
no `HG_ANSWERED_BY`, is refused (rc 4).
