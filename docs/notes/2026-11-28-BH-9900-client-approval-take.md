# BH-9900 C1 — take the client's approval from the product board

Doc: MERGE-CONDUCTOR

## The defect

Slice C0 (BH-9887) asks the product board for the client's approval of a
withheld client-mode head and tells the client on the ticket. Nothing read the
answer. Only a `--source human` MERGE cleared the hold, so a client who pressed
Approve on the board still waited for a person on our side.

## The change (slice C1)

1. Jobs worker, `POST /api/client-approvals {repo, pr, head_sha}`
   (`worker/jobs/src/routes/client-approvals.js`). The WORKER reads the board
   itself: one `GET {board}/approvals?prNumber=<pr>&headSha=<head>` with the
   board token (`worker/jobs/src/lib/client-approval-board.js`, the only worker
   file that calls a board). It writes a `verdicts` row with source
   `client-approval`, verdict `MERGE`, auth `board-confirmed` and the note
   `approved by <approverName>: <approvalUrl>` only when the answer says
   `approved` for the same PR, head and repo. Any other field in the box's body
   is ignored: a box asserts nothing.
2. `POST /api/verdicts` refuses source `client-approval` (it is not in
   `VERDICT_SOURCES`). The source is not in `STANDING_SOURCES` either, so the
   merge verdict of the PR stays the lead or human row.
3. `la_decide` (`bin/lib/lead-authority.sh`, the client-approval hook, logic
   in `bin/lib/client-approval-verdict.sh`): in client mode with a protected
   hit, a `client-approval` MERGE row on the EXACT head clears the hold. For
   the conductor a lead or human MERGE must also stand on the head, so a lead
   or human BLOCK still stops the merge. For a lead review it clears on the
   row alone, so a lead MERGE posted after the approval publishes its status.
   Any read failure keeps the hold.
4. The poll. `mc_ca_withheld` (C0 fragment) calls `mc_ca_take`
   (`bin/merge-conductor.d/bh-9900-client-approval-take.sh`) once the head's
   request is settled. It spawns `bin/client-approval-take.sh` at most once
   per head per `client_approval_board.poll_s`. When the approval clears the
   hold, `la_decide` answers rc 0 and the poll stops.
5. `bin/client-approval-take.sh <project> <owner/repo> <pr> <head>` asks the
   worker, keeps the answer in the C0 marker, and on `approved` publishes
   `lead-verdict` success (after `vd_standing` shows a MERGE and `la_decide
   ... conductor` is rc 0). It writes the hub ledger row status `approved`, so
   the console's "waiting for client approval" tag hides.
6. On `hold`: no row. ONE fixed ticket comment with the approver and the
   reason (every value escaped, no model). The head is not asked again. A new
   head of the PR gets its own marker and is asked again.

## The board contract (TK-805)

`GET {board}/approvals?prNumber=<n>&headSha=<sha40>`, `Authorization: Bearer
<token>`. Answers:

| board answer | worker result | row |
|---|---|---|
| 200 `{decision:"approved", approverName, decidedAt, approvalUrl, prNumber, headSha[, project]}`, all matching | 201 `approved` | client-approval MERGE |
| 200 `{decision:"hold", approverName, reason, prNumber, headSha}`, matching | 200 `hold` | none |
| 404 | 200 `pending` | none |
| 200 with another `prNumber`, `headSha` or `project`/`repo`, or none | 409 `mismatch` | none |
| any other `decision` word, a body that is not a JSON object, 3xx, 401, 403, 5xx, timeout | 502 `board-error` | none |

`decision` words are exact lowercase. `prNumber` may be a number or a digit
string. `headSha` is compared case-folded. `project` may be the repo
(`owner/name`) or its name part. Shapes: `tests/fixtures/client-approval/approval-answers.bh-9900.json`.

## The take answers (bin/client-approval-take.sh)

| worker answer | marker `take` | next |
|---|---|---|
| `approved` | `approved` (+ approver, approval_url, verdict_id) | publish; `published` = 1, 0 or no-standing |
| `pending` | `pending` | asked again after `poll_s` |
| `hold` | `hold` (+ hold_reason) | one ticket comment; never asked again for this head |
| 409 `mismatch` | `mismatch` | asked again after `poll_s` |
| 409 `off` / `not-client-mode` | `off` | terminal for this head |
| 503 `not-configured` | `not-configured` | ONE ALERTS line per project; asked again after `poll_s` |
| 404 (no route) | `absent-route` | asked again after `absent_recheck_s` |
| 502, other, transport | `failed`, attempts+1 | at `retry_max`: `cap-spent` + ONE ALERTS line |

## Knobs (settings rows)

`client_approval_board.poll_s` (60), `client_approval_board.hold_reason_max_chars`
(500), `client_approval_board.confirm_timeout_ms` (10000), seeded by
`worker/jobs/schema.d/202612101448-bh-9900-client-approval-take-seed.sql`.
Reused from C0: `retry_max`, `absent_recheck_s`, `approver_name_max`,
`marker_keep_d`, `prune_max`. The switch is the C0 row
`client_approval_board.<owner>.<name>`.

## Operator step

Set the worker secret before the approval path is live. Until then the route
answers `not-configured`, nothing is cleared, and one ALERTS line per project
names this step.

1. Get the board's internal API base and token for the repo.
2. Run `wrangler secret put CLIENT_APPROVAL_BOARDS` in `worker/jobs`, value:
   `{"example-org/project-3": {"base": "https://<project-3 prod host>/api/feature-board", "token": "<token>"}}`.
   The key is the lowercased `owner/name`. The base must be `https://`, with
   no port, no query and no user info.

A box cannot set this secret, so a box cannot point the worker at a server
that says "approved".

## Not in this slice

The `approval.decided` notify event from the board. It rides on the open
`POST /webhooks/board` route of BH-10421 (PR #10526) in the next slice. The
poll above makes the approval work without it.
