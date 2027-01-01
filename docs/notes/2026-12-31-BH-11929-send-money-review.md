# BH-11929: the send and money review

Doc: PR-OWNERSHIP, TESTING

## What changed

The review router has a second lens, `send-money`. Its one question: can this change
send or pay twice, never, without a bound, or with a record that is not true? The
router, the ledger, the modes and the hold are those of BH-11928
([note](2026-12-28-BH-11928-review-specialists.md)) and did not change.

- Prompt: `prompts/lead-review.d/send-money.md`. Model route: `review-send-money`, a
  copy of the `review-access` rows, which end with a row of another vendor.
- `_RSP_ROUTES` in `bin/lib/review-specialists.sh` lists the lenses that can be called.
  A new lens needs a line there, a call line in `rs_lens_call`, a prompt, trigger rows
  and a route.
- The mode is still `shadow` in the seed: the lens runs, and it holds no merge.

## What starts it

Each rule is a settings row `review.specialist.send-money.<rule>`. The seed is
`catalog/review-specialists.tsv`.

| Rule | It matches |
|---|---|
| `money-diff` | a changed line with a payment, a price, a cap or a spend limit |
| `send-diff` | a changed line with a send, a send gate or a send log |
| `send-path` | a changed file with a send, webhook or billing word in its path |
| `ticket` | a ticket about a double send, billing, a spend cap or a metered call |
| `vendor-diff` | a changed line with a call to a paid vendor or to `agent-call.sh` |

To turn one rule off, set its row to `off`:
`bin/jobs-client.sh setting-set review.specialist.send-money.<rule> off`.

A path such as `src/components/sentence.tsx` matches too, because `sent` has no right
edge. It costs one review.

## The day cap is shared

`review.specialists.usd_cap_day` (20) is now the cap of all the lenses together. Before
this change the code read the spend of one lens. Before each call the run adds the spend
of today on each route of `_RSP_ROUTES`. If one of these reads fails, no call is made.
`access` runs first, so it can use the room of `send-money`. The report line says
`the day cap: $<sum> spent by all lenses`, and the lens stays owed.

## Check the prompt by hand

`bash bin/lib/review-specialists.sh replay <worktree> <base> <head> <project> send-money`.
With no fifth argument the lens is `access`.

The build did not run it on a model. The fixtures in
`tests/fixtures/review-specialists.bh-11929/` are synthetic: the code and the sample
answers were written by hand. They prove the routing, the reader pack and the parse. They
do not prove that a model finds a fault.

## Operator steps

1. In a project-6 checkout, find the full shas of `acbd08df` (#3287) and `86e35ef6`
   (#3363). Make sure that each one is the head with the fault. If it is the repair, use
   its parent.
2. For each head run
   `bash bin/lib/review-specialists.sh replay <worktree> <base> <head> project-6-os send-money`.
   Post the two verdict lines on the PR. Each must be a BLOCK with `money` or `wrong-data`.
   Each replay costs at most `review.specialists.call_budget_usd` (3 USD).
3. Before `review.specialists_mode` goes to `enforce`, read the shadow cost of both lenses
   and set `review.specialists.usd_cap_day`. The lenses share it now.

## Rollback

To stop this lens only, set its five `review.specialist.send-money.*` rows to `off`.
