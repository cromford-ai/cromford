# Human gates: merge conductor

owner: BH-9559.2

The merge conductor asks a person a question when a PR parks on a reason that
only a person can lift. Since BH-9581 that question is a human gate
(`bin/lib/human-gate.sh` `hg_ask`, lane `conductor`): one `human_gates` row with
a recommended answer, 1-2 reasons, a default and a deadline.

## Where the gate is asked

`mc_transition` (`bin/lib/mc/settle.sh`) asks it on a state change, at the same
place where it records the hand-off. It calls `mc_human_gate_ask` when:

| New state | Reason word | Gate reason | Class (settings row) |
|---|---|---|---|
| `NEEDS_HUMAN_VERDICT` | any | `nhv` | defaultable |
| `BLOCKED_HUMAN` | `migration-gated` | `migration-gated` | irreversible |
| `BLOCKED_HUMAN` | `hotfix-migration-hold` | `hotfix-migration-hold` | irreversible |
| `BLOCKED_HUMAN` | `provenance` | `provenance` | irreversible |
| `BLOCKED_HUMAN` | `tightened` | `tightened` | defaultable |
| `BLOCKED_HUMAN` | `verdict-contradiction` | `verdict-contradiction` | defaultable |

The reason word is the text before the first `:` or space of the park reason.
Any other reason (`review-block`, `conflict-unresolvable`, a resolver hand-off)
asks nothing. A same-state refresh asks nothing.

The gate key is `PR-<n>` and the gate repo is the PR's `owner/repo`. The
question names the PR and the reason only, so a re-park of the same PR on the
same reason re-asks the same row (it stamps `asked_again_at`).

The gate never changes a conductor state, the row, `alerted`, the hand-off
record or `hold-reminder-at`. A failed gate write changes nothing.

## The page text

`mc_human_gate_ask` writes the 5-field block, on one line, to
`state/merge-conductor/human-gates/<key>`. `merge-conductor.sh` appends
`mc_human_gate_note` to the `mc_budget_check` detail, so the page reads:

    <age>m in BLOCKED_HUMAN: migration-gated: ... (verdict=... mode=...) | Question: ...; Recommended answer: ...; Reasons: ...; Default: keep the PR parked; Deadline (UTC): 2026-11-14 09:00 UTC — <url>

A state change to any other state removes the note file. Each tick that the
park holds touches the note file, so `mc_handoff_gc` deletes only a note file
that no park touched for 14 days (a PR the conductor no longer sees). With `human_gate.format.enabled=0` the
page is the old text, byte for byte.

## Deadline and default

Every conductor gate carries a deadline (`human_gate.deadline_hours` after the
ask) and the default `keep the PR parked`. The default never merges a PR:

- An irreversible reason (`migration-gated`, `hotfix-migration-hold`,
  `provenance`) is never applied by default. The sweep
  (`bin/human-gate-sweep.sh`) never selects it, and the release guard
  `hg_release_allowed` refuses a `default` answer on it (rc 4). Irreversible
  reasons never auto-apply.
- A defaultable reason past its deadline is defaulted by the sweep, but its
  default is "keep the PR parked", so the release seam does nothing.

## The release

`hg_release conductor <owner/repo> PR-<n> <answer>` calls `hgr_conductor`
(`bin/lib/human-gate-release.d/conductor.sh`). An answer never forces a park
open. The conductor re-derives each of these parks every tick from its cause
(the migration is not applied, two verdicts disagree, the head has foreign
commits, a rule got stricter, no human verdict), and the park lifts when that
cause changes.

The release path is the conductor's own re-check (BH-9581 r2). A person's
answer (`HG_ANSWERED_BY` console or reply) starts ONE keyed conductor run for
that PR now: `kw_conductor` (`bin/lib/keyed-wake.sh`), that is
`MC_ONLY_PR=<owner/repo>#<n> bin/merge-conductor.sh` with every gate on. If the
cause is gone (the person applied the migration, a verdict stands, a new head),
that run moves the PR out of the park, and the gate closes (below). If the
cause stands, the PR stays parked and the answer stays a note. rc 0 when the
run launched; rc 6 when it did not (`MC_KEYED_WAKE=0`, a second answer inside
`MC_KEYED_WAKE_MIN_S`, no conductor on the box), and the next cron tick
re-checks. Any other answer source is rc 4, so an irreversible reason never
moves on a default.

The seam writes no label, no verdict and no state, and makes no GitHub call:
the `conductor-release` label (`MC_RELEASE_LABEL`) acts only on a hand-off
park (`mc_handoff_owns`), and a label left on the PR would release a later,
unrelated hand-off park on it. One line goes to `logs/merge-conductor.log`
(`released=recheck` or `released=no`).

The answer route keeps a conductor row open after an answer: the answer is
stored as a note (`answer`, `answered_by`, `asked_again_at`), and the sweep
never defaults over it. The row closes when the park ends (below). The note
comes from the owner-checked console (`Gate g-<id> <note>`) only: the sweep
does not read `ANSWER:` comments for a conductor gate, because a PR thread is
open to read-only members. The digest line names the next step and offers the
note form, never `Gate g-<id> 1`.

## When the park ends

A PR whose park had a gate closes its open conductor gates on the next state
change. "Had a gate" comes from the conductor's own row (the previous state and
reason ask a gate), so a lost note file does not keep a gate open. A
same-state re-reason off a gated reason (for example `migration-gated` to
`review-block`) also closes it. `mc_human_gate_ask` sends
`POST /api/human-gates/close {repo, key: PR-<n>, lane: conductor,
keep_reason: <the new reason>}`. So a PR that left BLOCKED_HUMAN or
NEEDS_HUMAN_VERDICT, merged or closed has no open gate in the digest or the
reply intake. A close changes no PR state and releases nothing.

If the close gets no 2xx answer, `mc_human_gate_ask` writes the close-pending
file `state/merge-conductor/human-gates/<key>.close` (key, TAB, keep reason).
`mc_handoff_gc` runs `mc_human_gate_retry` every tick: it sends each pending
close again and removes the file only when the worker answers. The 14-day GC
never deletes a close-pending file. The close is idempotent, so a retry of a
close that did land changes 0 rows.

See also [defaults.md](defaults.md) and [digest-and-replies.md](digest-and-replies.md).
