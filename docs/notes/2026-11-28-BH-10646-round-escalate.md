# BH-10646: from build round 4, the plan stage changes approach

Doc: OPERATING

## What changed

A ticket that starts build round `ROUND_ESCALATE_AT` (default 4) or later gets
an escalated PLAN stage:

1. The plan prompt gets a "previous rounds" block. Each earlier round has its
   `result` line and `verdict` word from the jobs ledger, and the `[BLOCK ...]`
   lines of its `review.md`, `security-review.md` and `refute-review.md` when its
   build dir is on this box. A `GATE_RED` result line names the red suites. The
   block is cut at `ROUND_ESCALATE_NOTES_MAX` characters (never mid-character)
   and rides inside untrusted-input fences.
2. The planner must write one line in plan.md:
   `ROUND-ESCALATE: replan|split|same — <reason>`. `split` uses the existing
   XL or `SLICE:` mechanism. A missing or bad line is logged
   (`choice=missing`); the plan is never refused for it.
3. EXECUTE and FIX use the `build.escalated` model route. The schema fragment
   `worker/jobs/schema.d/202611300254-bh-10646-round-escalate.sql` seeds it
   from `build.review` rank 0 (rank 0) and `build.execute` rank 0 (rank 1). No
   model id is in code. Move it with `PUT /api/model-routes/build.escalated`.
4. One warn alert per ticket per escalated round, id
   `round-escalate:<project>:<KEY>:r<N>`, through `bin/alert-line.sh`.

The rule never stops a build. A failure keeps today's prompt and models and
writes one `pipeline.log` line.

## Where

- `bin/lib/round-escalate.sh`: the lib (`re_decide`, `re_notes`,
  `re_plan_note`, `re_alert_once`, `re_models`, `re_choice_check`).
- `config/rb-plan.d/1350-round-escalate.txt`: fresh-plan arm, before the plan
  prompt renders. Appends the note to `REPLAN_LINE` and sends the alert.
- `config/rb-plan.d/1550-round-escalate-models.txt`: after the PLAN
  checkpoint (both arms). Sets `EXECUTE_MODEL` and `FIX_MODEL`, reads the choice.
- `bin/lib/rb/plan.sh`: the render (`bin/render-split.sh --write`).

## The round number

The round is the max of two counts. The jobs ledger: distinct build dirs
(`meta.build`, else the row id) of the `kind=build` rows of the ticket (one
`GET /api/jobs?project=&ticket_id=&kind=build`, the worker's default page of
100 rows). This box: the dirs `builds/{,pool-,fly-}<project>-<KEY>-*`.
A round is a build row past PLAN. A park is not a round, in either count: a
dir with a `DEFERRED` sentinel, or a result line that starts with a park word
(`RE_PARK_WORDS`): `BUILD_DEFERRED`, `QUEUED_FLY`, `PLAN_BLOCKED`,
`PLAN_STALE`, `PLAN_MALFORMED`, `BUILD_REFUSED` or `PLANNED`. The word must be
whole: `PLANNEDX` and `PLAN_BLOCKED_X` are rounds. `PLANNED` is the pool
plan-stage hand-off (BH-9065): the same round goes on as an execute job with
its own row, and that row is the round. A slots-busy ticket makes one deferred
dir per re-offer tick, and those dirs never built anything.

The ledger's result line comes from the row's `meta` as the worker stores it.
A finished row's `meta` is the plain RESULT string (`GATE_RED 6 red: ...`,
`CAPPED stage=fix after=7356s`). A `done` row's `meta` is a JSON object with
`.result`. Older rows hold that object as a JSON string. Any other `meta`
(`null`, a number, `{}`) has no result line, and the row counts: an unknown
result is not a park. Live sample (2026-11-28, 1,469 cromford build rows):
BH-7975 has 55 rows and 24 rounds (14 `BUILD_DEFERRED` and 17 `PLAN_BLOCKED`
rows are stand-downs).

If neither answers, the round is unknown and nothing changes. The decision is
written once per build dir to `$BUILD/round-escalate.txt` (`round`, `at`,
`notes_max`, `escalated`, `model`, `choice`).

## Knobs

| row | env | fallback | meaning |
|---|---|---|---|
| `lib.round-escalate.round_escalate_at` | `ROUND_ESCALATE_AT` | 4 | first escalated round; 0 = off (kill switch) |
| `lib.round-escalate.round_escalate_notes_max` | `ROUND_ESCALATE_NOTES_MAX` | 4000 | characters of previous-rounds notes |

## Alert dedup

The `ledgers` row (kind `round_escalate`, key `<project> <KEY> r<N>`) is
claimed with `job_ledger_claim` before the send. A lost claim sends nothing.
When the ledger cannot answer, the marker
`state/round-escalate/<project>-<KEY>-r<N>` decides; it is written only after
the send returned 0.

## Gaps

- Full `[BLOCK ...]` text is only on the box that holds the earlier build dir.
  Across boxes the note has the result line and the verdict word only. The
  result line comes from the row's `meta` (0 extra reads), else the `result`
  artifact, else the `fly_result` artifact's ref, else this box's RESULT. The
  verdict word is one `GET /api/jobs/<id>/artifacts` read per round.
- A Fly builder that cannot reach the worker gets rc 75 for `build.escalated`
  (the role is not in `MODEL_ROUTE_BUILD_ROLES`) and keeps the normal models.
- An env-pinned `EXECUTE_MODEL` or `FIX_MODEL` is replaced on an escalated
  round.

## Test

`HARNESS_TEST_SANDBOX=1 bash tests/round-escalate.bh-10646-test.sh`
