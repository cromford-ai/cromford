# 2026-11-13 — BH-9581: human gates for the conductor, Tackler and needs-human lanes, the default sweep, the digest and reply path, HOLD review dates

Doc: MERGE-CONDUCTOR, GATES-VS-REPORTS

## What changed

- Asks. `mc_transition` (`bin/lib/mc/settle.sh`) calls `mc_human_gate_ask`
  on a state change into NEEDS_HUMAN_VERDICT (reason `nhv`) or into
  BLOCKED_HUMAN with reason `provenance`, `tightened`, `migration-gated`,
  `verdict-contradiction` or `hotfix-migration-hold`. It writes one
  `human_gates` row (lane `conductor`, key `PR-<n>`) and a note file that
  `bin/merge-conductor.sh` appends to the page text. The Tackler card
  (`bin/lib/unblock/act.sh` `_ub_ask`) and the needs-human step 8 alert
  (`bin/needs-human-hold.sh`) ask through `hg_ask` too. With
  `human_gate.format.enabled=0` each text is the text from before.
- Release seams. `hgr_conductor` starts one keyed conductor re-check of the
  PR for a person's answer (`kw_conductor`; rc 0 launched, rc 6 not
  launched). It writes no label and no verdict, and no answer forces a park
  open. `hgr_tackler` runs `bin/unblock-reply.sh gate-answer`.
  `hgr_needs_human` posts one tagged `HUMAN-STEP-DONE:` comment as the App
  for a person's `done: <what>` answer, then closes the gate. It writes no
  stage row. `hgr_plan` posts a console
  answer on the ticket thread through `bin/trk` before it requeues, because
  the planner reads the thread and not the queue line; a failed post
  requeues nothing and writes one alert line (rc 8). The shared guard
  `hg_release_allowed` (`bin/lib/human-gate.sh`) makes the default "keep"
  answer a no-op and refuses a `default` answer on an irreversible reason
  (rc 4). The answer source comes in `HG_ANSWERED_BY` and `HG_REASON`.
- Defaults. New routes `POST /api/human-gates/sweep` and
  `POST /api/human-gates/comment-posted`, and the hub lane
  `bin/human-gate-sweep.sh` (every 15 min). An open defaultable gate past
  its deadline moves to `defaulted` once, gets one "No reply by" comment,
  then its release runs. An irreversible gate is never defaulted.
- Digest and replies. New routes `GET /api/human-gates/open` and
  `POST /api/human-gates/answer`. The daily digest gets an "Open questions
  for you" section (`bin/lib/daily-digest-human-gates.sh`). The console
  takes `Gate g-<id> 1` or `Gate g-<id> <answer>`; the sweep lane takes a
  ticket comment whose first line starts `ANSWER:` (one gate only) or
  `ANSWER g-<id>:`, from an OWNER, MEMBER or COLLABORATOR. A needs-human gate
  releases only on a `done` answer. `POST /api/human-gates/close` closes a
  gate whose cause went away (the label was removed, the PR left its gated
  state, merged or closed).
- Review dates. New routes `GET /api/human-gates/reask-due`,
  `POST /api/human-gates/review-date`, `POST /api/human-gates/reasked`, and
  the hourly hub lane `bin/human-gate-reask.sh`. A `hold` or undated `parked`
  item gets a gate with a review date, and is asked again once per window.
  The lane never removes a label.
- Knob rows (`worker/jobs/schema.d/202611260645-bh-9581-human-gate-knobs.sql`):
  `human_gate.sweep_lanes`, `sweep_max_rows`, `reply_scan_max`,
  `reask_max_per_tick`, `open_max_rows`.

## Why

BH-9559 slice 2: every question to a person carries a deadline and a
default, a defaultable question takes its default when nobody answers, and
an irreversible one stays open and shows in the digest.

## Limits

- A non-issues board gets no default comment (`comment_posted=2`); its
  release still runs. Exception: a `plan` gate there is never defaulted
  (see the 2026-11-14 round 2 fixes).
- A conductor answer only starts a re-check. The fact behind the park (a
  migration applied, a verdict posted) must still change before the park
  lifts. `kw_conductor` dedupes a second answer inside `MC_KEYED_WAKE_MIN_S`.

## Review fixes (refute review, 2026-11-14)

- A plan gate whose client replied in plain words is not defaulted. At the
  deadline the sweep reads the ticket thread. A person's comment after the
  ask (not a bot, not a harness App, not the plan-blocked notice) closes the
  ticket's plan gates through `POST /close`. No "No reply" comment, no
  requeue. `/close` now also closes a defaulted row whose comment is not
  posted yet.
- Contract-era gates do not default on the first tick. The settings row
  `human_gate.sweep_epoch` holds the time the knob migration was first
  applied. An open gate created before it gets a deadline of at least
  epoch + `deadline_hours`.
- A defaulted or answered gate gets `question_fp` `<fp>:closed:<id>`, like a
  closed one. The same question asked again is a new open row with a new
  deadline.

## Review fixes (round 2, 2026-11-14)

- A `plan` gate with no comment channel (a product board, a slice key) is
  never defaulted. The client answers on the board, and the sweep cannot read
  that turn. At the deadline the sweep POSTs `/close` (lane `plan`), posts no
  comment and requeues nothing. The summary line counts it as `nochannel`. An
  owner's console answer (`Gate g-<id>`) still releases a board plan gate
  through `hgr_plan`.
- `bin/human-gate-sweep.sh` reads `HARNESS_SELF_JQ_DEF` with no
  `${VAR:-default}` form, so `tests/lanes-registry-test.sh` does not count it
  as an unregistered env knob.
- Spec change: `hgr_conductor` releases nothing (rc 6). The conductor
  re-derives each `BLOCKED_HUMAN` and `nhv` park from its cause on every
  tick, and `conductor-release` acts only on hand-off parks. The answer is a
  note, and the gate closes when the park ends (`docs/human-gates/conductor.md`).

## Review fixes (r2, 2026-11-24)

The lead review lr-9724-b8ed46ffdda0 blocked the needs-human seam as a dead
end (core-flow-broken). This round fixes it, and the conductor HUMAN finding.

- `hgr_needs_human` (`bin/lib/human-gate-release.d/needs-human.sh`). For a
  person's console or thread answer `done: <what>` (or
  `human-step-done: <what>`), it reads the thread once
  (`nh_release_evidence`). If no done is there, it posts ONE comment as the
  App: `HUMAN-STEP-DONE: <what>`, the answerer line, and
  `<!-- hg-done:g-<id> -->`. Then it closes the gate (`POST /close`). `1`
  and any other text is rc 6 and posts nothing. A `default` answer source
  is rc 4. A product board (no thread) is rc 5. A failed read or POST is
  rc 1, and the gate stays open.
- The two pause readers hear that tagged done. `bin/lib/hold.sh`
  `hold_classify` and `bin/lib/needs-human/release.sh` `nh_release_evidence`
  keep a bot comment only when it opens with `HUMAN-STEP-DONE:`, carries the
  `hg-done:g-<n>` tag, and its author is an App in `HARNESS_SELF_APPS`. A
  third-party bot, an untagged App done and a quoted done stay dropped.
  `bin/lib/needs-human/step-done.sh` is not changed. Test:
  `tests/hold-hg-done.bh-9581-test.sh`.
- `hgr_conductor` starts the conductor's own keyed re-check (above). The
  console reply says the conductor re-checks the PR now.
- The ask (`bin/needs-human-hold.sh` step 8), the digest line and the console
  note name the `done:` answer.
- `catalog/state-paths.d/9581-human-gate-reask.json` classes
  `state/human-gate-reask/` as a cache (`tests/no-state-files.bh-4159-test.sh`).
