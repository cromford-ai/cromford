# BH-11928: specialist reviews, their plan ledger and the access review

Doc: PR-OWNERSHIP, TESTING

## What changed

A router picks the specialist lenses of each PR head with no model call. It reads
the changed paths, the diff, the ticket and the risk tier. It stores one
`review_plan` row per lens and one `router` row, which proves that it ran. The
first lens is `access`: who can read or change data after this change, and through
which path that nobody closed.

- Trigger rules: settings rows `review.specialist.<lens>.<rule>`. The seed is
  `catalog/review-specialists.tsv`. Edit a live row on the console CONFIG screen.
- Router and lens run: `bin/lib/review-specialists.sh`. Gate
  `bin/lib/lead-gates.d/45-specialists.sh` calls the router on each tick, before
  every gate that can sign a head off.
- Prompt: `prompts/lead-review.d/access.md`. Model route: `review-access`.
- Readiness: `rs_ready` in `bin/lib/review-ready.sh`. `vs_publish`, the merge conductor (state
  `WAIT_SPECIALIST`), the batch train and the Mr Red requeue (`mru_conductor_hold`) ask it.
  So do the external-PR enqueue (`_ae_gates`), the Mergify ask itself (`mc_enqueue_mergify`:
  the console button, `archie-merge`, the queue doctor) and each lane that merges directly
  (`rs_merge_hold`: `review-prs`, the tier-1 merge, `merge-queue`, `merge-sweep`). The
  migration lane asks in `ml_gate_pr`, before it applies the migration to production.
- `verdicts.block_class` holds the classes of a BLOCK. The land lane takes them from
  the `- [BLOCK <class>]` lines of the report. A report that was not read whole sends
  no class.

## The mode

`review.specialists_mode` is `off`, `shadow` or `enforce`. The seed is `shadow`.
`review.specialists_mode.<project>` wins for one project.

- `shadow`: the lens runs and its result is stored. It holds no merge and adds no
  finding to the lead report.
- `enforce`: a head is merge-ready only when the lead verdict and every planned lens
  stand on it. A lens BLOCK goes into the lead report, so the fix round gets it. On a
  high-risk head one lens must come from another vendor than the author model. A
  human MERGE clears the hold.

If the readiness route does not answer, only a mode that is known to be `enforce`
holds. The mode then comes from the settings row (project row first), or from the box's
settings copy at any age. In `shadow`, in `off`, and when no mode can be read, the
merge goes on and one line says `no hold, review.specialists_mode is <mode>`.

## What a lens can reach

The prompt holds the ticket and the diff, which are untrusted text. So each runner has
a limit outside the model:

- claude: the tools Read, Grep and Glob, and no MCP server. Read is not tied to the
  worktree.
- codex, openrouter and fireworks (all three run the codex CLI): no tools at all. The
  prompt says so, and its reader pack holds the text of the closest files, not only their
  signatures. A path that is not in the prompt is `NOT READ` and a note, not a BLOCK.
- grok and gemini: no call. `bin/agent-call.sh` refuses with rc 78.

The codex CLI has no "no tools" flag. `bin/lib/codex-no-tools.sh` gives it a model
catalog with each tool field off, and turns the features off. Before each call a probe
(`bin/lib/codex-no-tools-probe.mjs`) runs the installed codex with the same arguments
against a server on 127.0.0.1 and reads the request. If the request offers a tool, or if
no request comes in `review.specialists.no_tools_probe_s` seconds (30), the call is
refused with rc 78. Nothing is billed. The mode is `AGENT_CALL_NO_TOOLS=1` with
`AGENT_CALL_NO_TOOLS_CODEX=1`; without the second name codex is refused as before.
A call under a launch policy (`UL_ON` in `bin/agent-call.sh`) ignores the second name, so it
runs on claude only.

The console merge button on a repo with no Mergify queue is a person's own merge. It
does not ask for the lenses.

## What one claim can cost

One claim buys one call. `AGENT_CALL_ONE_CALL=1` stops `bin/agent-call.sh` after the CLI
ran one time: no retry after a timeout, a kill or a vendor error, no other model and no
other account. So `call_budget_usd` and `timeout_s` bound the claim. The next claim is the
retry, and it uses an attempt.

## Which row of the route answers

`rs_pick_rung` prints the rows of route `review-access` in order. On a high-risk head it
prints only the rows of another vendor than the author model. One claim goes through
them:

| The call on a row | What happens |
|---|---|
| refuses with rc 78, nothing billed | the next row is tried |
| answers | the lens is `done`; the rows that refused are in `detail` |
| hits its time limit (rc 124) | `failed`; no other row is tried |
| rate limit, or rc 74 to 77 and 79 | `planned` again, and the attempt is given back |
| each row refused | `failed`, with each reason |

## Read a plan

`bin/lead-verdict.sh show <owner/repo> <pr> [<head-sha>]` prints one TAB-separated
line per row after the verdict rows: `plan`, head, lens, status, verdict, block
class, trigger rule, reason, model, vendor, cost. `plan: none stored` means that the
router did not run on that head. `review plan: unreadable` means that the read
failed. It does not mean that nothing is planned.

Log lines, all with the PR and the head:

| Line | Log | Meaning |
|---|---|---|
| `review plan: done, mode shadow: planned: access` | `logs/lead-review.log` | the plan is stored |
| `review plan: context unreadable` | `logs/lead-review.log` | no plan; the next tick tries again |
| `lens access not finished: <why>` | `logs/lead-review.log` | the lens is owed |
| `no hold, review.specialists_mode is <mode>` | `logs/merge-conductor.log`, stderr of the verdict post | the plan could not be read, and nothing was held |
| `WAIT_SPECIALIST <head>: <what is owed>` | `logs/merge-conductor.log` | enforce holds the PR |
| `MERGE_HELD specialist-review on <head>: <what is owed>` | the log of the lane that merges | enforce holds the PR on that lane |

## Check the prompt by hand

`bash bin/lib/review-specialists.sh replay <worktree> <base> <head> <project>` makes
one paid call on a checkout and prints the answer. It writes no plan row and no
verdict. Run it after an edit of the prompt.

It goes through the rows of the route as a lens run does. rc 78 = each row refused.

The build did not run it. The fixtures in `tests/fixtures/review-specialists.bh-11928/`
are synthetic: the code and the sample answers were written by hand. They prove the
routing, the reader pack and the parse. They do not prove that a model finds a fault.

## Before the flip to enforce

1. The operator runs `replay` on the two recorded project-6 heads,
   `83602d8e5c6a196f1c043d1756a9039596e00e8b` (#3305) and
   `c71711c2d0cbd735defd9cc73b001db8104d4543` (#3310), and posts the two verdict lines on
   the PR of BH-11928. Each answer must be a BLOCK that names `hubspot-deals` (#3305) or
   the agent-target brain write (#3310).
2. Read the shadow rows. Set `review.specialists.usd_cap_day` from their cost. The seed
   of 20 has no measured basis. In enforce a reached cap holds the other heads until
   the next UTC day.
3. Set the mode of one project:
   `bin/jobs-client.sh setting-set review.specialists_mode.<project> enforce`.

## Rollback

`bin/jobs-client.sh setting-set review.specialists_mode shadow` ends every hold on the
next tick, also when the readiness route is down. Do the same for each project row. `off` also stops the router and the
calls. The stored rows stay; retention deletes them after `retention.review_plan.days`
(400).
