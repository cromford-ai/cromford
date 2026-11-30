# Pre-call guard (K3): never pay twice for the same work

Every paid LLM call in the fleet goes through `bin/agent-call.sh`. Before the
first rung runs, `bin/lib/call-guard.sh` asks the harness-jobs worker how many
paid calls this piece of work has already had in the last 24 hours. At the
stage's ceiling the call is refused and nothing is bought.

This is **not a budget**. There is no dollar figure anywhere in it (the operator: no
per-ticket dollar budgets). It counts paid CALLS of one piece of WORK, so a
loop that keeps re-buying an unchanged input stops at K instead of at 52.

## Why

The 2026-09-19 audit (`docs/HARNESS_SPEND_AND_STATE_AUDIT_2026-09-19.html`)
found the same shape in every runaway family: one PR reviewed 52 times on one
head, 460 verdicts on 122 distinct heads, triage shards re-run 60-153 times on
an unchanged ticket, 152 stale re-plans a day. Each loop had a dedup check that
ran before the call. What failed was the store: a plain file on one box, which a
wipe, a truncation or an rsync mid-write turns into "never paid". This guard
keeps its count in D1, at the one place every call already passes through, so a
lane's own file can be lost and the fleet still remembers.

## How it works

1. **Key.** `(project, guard stage, fingerprint)`.
   - The **guard stage** is `AGENT_CALL_GUARD_STAGE` when the caller names its
     family, else the agent-call stage. `bin/triage-shard.sh` says
     `triage-shard`, because stage `triage` is shared with alert-triage, the
     medic and the responder.
   - The **fingerprint** is `AGENT_CALL_FP` when the caller knows the work's
     identity. Otherwise it is `<ticket>:<cwd git HEAD>:p<prompt sha>`, which
     only matches the IDENTICAL prompt on the IDENTICAL checkout. The fallback
     can never fold two pieces of work together: a build's review lenses have
     different prompts, and a fix round's re-review runs on a moved HEAD.
2. **Claim, before the call.** `POST /api/call-guard/claim` counts the key's
   paid calls in the window and, in the same SQL statement, records this one or
   refuses it. Two boxes asking at the same instant cannot both slip under K. No
   lock, no queue.
3. **Refusal.** `agent-call.sh` exits **74**, the "the lane's own gate refused
   it: nothing was called and nothing was billed" code every caller already
   defers on. `$OUT` holds `AGENT_CALL_REFUSED call-guard repeat <stage>
   paid=<n>/<K> fp=<fp>`. A zero-cost `refused:call-guard:repeat` row goes into
   `logs/cost.csv`.
4. **Settle, after the call.** `POST /api/call-guard/settle` records what
   happened. `ok`, `failed` and **`empty`** (the vendor answered with nothing
   and billed for it) count as paid. `unbilled` (no rung ran) frees the slot. A
   claim that never settles (the box died) stays `claimed` and counts: that is
   the conservative way round.
   **A subscription failure that cost nothing is `unbilled` too.** When every
   runner that ran is a subscription lane and every failure the ladder
   classified was the account (quota, credits, no headroom), its credential,
   or a named 429 rate limit, the call settles `unbilled`. Two 429s on a head
   must not use up its slots and freeze it for a day (the project-5 #1621
   shape). Timeouts, vendor errors, real failures and any METERED failure
   still count.

## When the counter cannot be read

| Runner (`bin/billing-mode.sh`) | Counter unreadable (transport failure, timeout, 5xx) |
|---|---|
| `metered`: claude billed per token (an Anthropic API credential and no OAuth one), grok on its API wallet (the grok billing switch set to the API mode), openrouter, fireworks | **Fail closed.** The call is refused rc 74 (`call-guard counter-unreadable`). If the primary is a subscription lane and fails, a metered rung below it is refused too, so a flat-rate failure cannot descend into unguarded cash. |
| `subscription` / `unknown` | **Fail open.** Liveness over money. The call runs unguarded and `logs/call-guard.log` says so. |

**A 404 is not an outage.** A worker that answers `404 unknown endpoint` has no
call-guard route yet: a box synced ahead of the worker deploy. That is
`unconfigured` for EVERY runner: the call runs unguarded, and one warn line a
day says `[call-guard] ROUTE MISSING`. A box with no coordination DB at all (no
`bin/jobs-client.sh`, or `JOBS_URL` empty on purpose) is `unconfigured` too.

## Deploy order: the worker FIRST

1. Deploy `worker/jobs` (`bin/harness-sync.sh` applies the `call_guard` table
   from `schema.sql` before `wrangler deploy`; the route also self-creates it).
2. Probe it: `bin/jobs-client.sh call-guard` must answer `{"rows":[...]}`.
3. Then let the shell side ride fleet propagation.

A box that syncs first reads 404 and runs unguarded (ROUTE MISSING, warn),
never refused. It is timeouts and 5xx on a DEPLOYED route that fail metered
lanes closed.

## The guard's env never reaches the vendor

`AGENT_CALL_FP`, `AGENT_CALL_GUARD_STAGE`, `AGENT_CALL_TICKET` and
`AGENT_CALL_GUARD_FORCE` describe one call to `agent-call.sh`. They are unset
right after the claim, before any runner starts. Otherwise a triage session
that setsid-launches `bin/run-build.sh` would hand the shard's key to plan and
execute, and they would share the shard's slots and be refused.

## Overrides, per piece of work

- `AGENT_CALL_GUARD_FORCE=1` on a hand-run call: recorded as paid even at the
  ceiling (the override is never a free call), `FORCED` in `logs/call-guard.log`.
  **Ignored when `IS_SANDBOX=1`**: an LLM session cannot force its own calls
  through (`FORCE ignored` in the log).
- `bin/jobs-client.sh call-guard-reset <project> <stage> <fp> [reason]`:
  `DELETE /api/call-guard`. The key's paid rows become `reset:<status>` and stop
  counting, and one audit row (`status=reset`, the box, the reason) records it.

## Knobs

Settings rows `lib.call-guard.<env lowercased>` (registry:
`catalog/lanes.d/_lib.call-guard.json`; the BH-10452 knobs are files in
`catalog/lanes.d/_lib.call-guard.knobs.d/`), applied by `agent-call.sh` through
`lib_env_apply call-guard`.

| Knob | Default | Meaning |
|---|---|---|
| `CALL_GUARD` | `1` | Kill switch. `0`, or the file `flags/call-guard-off`, turns it off. |
| `CALL_GUARD_STAGES` | `review triage-shard mc-rereview plan preplan execute fix triage prodqa lead-review` | Enforced guard stages: a list, `all` or `none`. Ten stages are on by default (BH-2305), each with its own K. |
| `CALL_GUARD_MAX_MAP` | `review=2 triage-shard=2 mc-rereview=5 triage=2 plan=3 preplan=2 execute=3 fix=3 prodqa=2 lead-review=2 default=2` | K per stage. `0` turns that stage off. `default=` only applies to a stage `CALL_GUARD_STAGES` names without its own K (`all` does that). |
| `CALL_GUARD_WINDOW_S` | `86400` | Counting window. The worker clamps it to 60 s .. 7 days. |
| `CALL_GUARD_FAIL_CLOSED_METERED` | `1` | Refuse metered calls when the counter is unreadable. |
| `CALL_GUARD_TIMEOUT_S` | `5` | The claim's worker timeout. |
| `CALL_GUARD_PENDING_FAIL` | `1` | BH-10452 kill row: a refusal with work pending is a failure. `0` = it logs `rc=skip` as before. Read in `bin/lib/cg-pending.sh`. |
| `CALL_GUARD_PENDING_ALERT_S` | `3600` | At most one `call-guard-pending:<project>` alert per this many seconds. |
| `TRIAGE_CG_AGE_BUCKET_S` | `3600` | The age bucket of the pending-queue fingerprint. |
| `CG_HEALTH_TTL_S` | `60` | Seconds the box health vector is cached in `state/box-health.json`. `0` = read every call. |

Narrowing the set is a row, not a deploy:
`lib.call-guard.call_guard_stages = "review triage-shard mc-rereview"` turns
the guard off for every stage the row does not name, and a box with the row
keeps it whatever the code default says. Plan, execute and fix carry the
build fingerprint (BH-2413, next table), so an unchanged ticket on an unchanged
main is capped across builds. Plan and size repairs, and a build with no build
fingerprint, use the fallback, whose prompt embeds the build dir, so they are
capped inside one build only. Pre-plan's prompt
is stable per key, so an unchanged stale re-plan is capped at K=2 a day; one
whose prompt changed needs a caller fingerprint (the plan hash) to be caught.

## Callers that name their work

| Caller | Guard stage | Fingerprint |
|---|---|---|
| `bin/review-prs.sh` | `review` | `review-prs:<repo>#<pr>@<head sha>` |
| `bin/review-autopilot.sh` (BH-3939) | `review-head` (K=1) | `review:<repo>#<pr>@<head sha>`, the shared per-head `review_fp` of `bin/lib/review-bought.sh` |
| `mc_rereview` (`bin/lib/mc/rebase.sh`) | `mc-rereview` (K=5) | `mc-rereview:<repo>#<pr>@<head sha>` |
| `bin/triage-shard.sh` | `triage-shard` | `<ticket>:<BH-1015 board-state digest>:q<8 hex>:h<8 hex>` (the dispatcher's stamp, then `cg_fp_tag`, BH-10452) |
| `bin/run-triage.sh` single session (`bin/lib/rt/launch.sh`, BH-10452) | `triage` | `triage:<project>:q<8 hex>:h<8 hex>:p<16 hex of the prompt>` on gate `RUN queue-pending` only; every other gate uses the fallback |
| `bin/run-build.sh` `CC()` (`bin/lib/rb/plan.sh`, BH-2413) | `plan`, `execute`, `fix` | `<ticket>:th<title+body+thread hash>:m<origin/<base> sha>` for the plan and execute runs; a fix round appends `:<outfile>:t<HEAD tree>`. On a GitHub-issue project the thread is the whole comment thread, paged to 1000 comments (BH-2485); past 1000, or on any unread page, there is no fingerprint and the per-prompt fallback applies. No fingerprint when an input is missing |
| every other caller | its stage | the fallback above |

What a refusal means to each:
- `bin/review-prs.sh` treats rc 74..79 as "nothing was bought": no no-verdict
  strike, no page. The in-flight charge and a spent re-review request
  (`rereq_sha`) are handed back.
- `bin/review-autopilot.sh` already had that arm.
- `mc_rereview` returns its own rc 3 ("deferred by the call-guard"), asked
  BEFORE the lane-failure check: no `MC_RR_LANEFAIL_MAX` spent, no lane-down
  marker, no park. The job file is removed and a later tick asks again.
  `bin/blocked-resolver.sh` logs it and spends no counter. The conductor has its
  own guard stage, `mc-rereview`, with K=5 a day per head (its old per-head
  read cap), so review-prs' K=2 never starves it.
- `bin/triage-shard.sh` treats both `AGENT_CALL_REFUSED call-guard` markers as
  "nothing called": one project-log line, no ALERTS line per shard per tick
  (agent-call's once-a-day warn covers it). A `repeat` refusal KEEPS the stamp
  (this world was bought today; clearing it would re-offer the ticket every
  tick for 24h). A `counter-unreadable` refusal clears it with the re-arm.
  BH-9286: a READY-QUEUE line that only ever earns `repeat` refusals is
  dropped. The dispatcher hands each shard its queue lines in `TSH_QUEUE`, and
  `qc_refusal_note` (`bin/lib/queue-closed.sh`) counts `repeat` refusals in a
  row per key on unchanged queue text in `state/queue-refused/<p>/<KEY>.n`.
  At `QUEUE_REFUSED_DROP_AFTER` (default 3, 0 = off) it drops the line through
  `bin/queue-line-drop.sh`, writes one warn lane-alert
  (`--id queue-refused-<p>-<KEY>`, "drop failed" when the drop did not
  succeed) and deletes the counter. Any other outcome resets the count;
  counters older than `QUEUE_REFUSED_KEEP_S` (7 days) are pruned. Before any
  shard is offered, on a GitHub-issue board, `qc_drop_closed` reads each queue
  key's issue state once per tick and drops the line of a closed issue
  (`QUEUE_CLOSED_DROP`, default 1); an unknown state keeps the line. The
  call-guard limits do not change. Knobs: `catalog/lanes.d/_lib.queue-closed.json`.
  Verified by `tests/triage-queue-closed.bh-9286-test.sh`.
- `bin/run-build.sh` execute (`bin/lib/rb/execute.sh`): a refused execute call
  is `BUILD_DEFERRED execute refused by the call-guard: <marker>`, never
  `EXECUTE_EMPTY` (nothing ran, so "no changes produced" would be false).
- `bin/run-build.sh` plan (`bin/lib/rb/plan.sh`): an empty plan was already
  `BUILD_DEFERRED`; a refusal is now named as the call-guard's in the RESULT.
- `bin/postmerge-qa.sh` (`prodqa`): the agent note says the call failed and
  its flows were not covered; the verdict is still the deterministic drive's.
- `bin/lead-review.sh` (`lead-review`, K=2 = the request plus its one retry,
  whose prompt is identical): rc 74..79 leaves the request for the next tick.

### A refusal with work pending (BH-9555.2, BH-10452)

`q<8 hex>` is `cg_pending_hash` (`bin/lib/cg-pending.sh`): the sorted keys of
this project's pending ready-queue lines plus
`floor(oldest_age_s / TRIAGE_CG_AGE_BUCKET_S)`. A line whose text says its PR
is merged is not pending. The line bytes are not hashed, because sessions
restamp them. The first-seen epoch of each key is in
`state/cg-pending/<project>.seen`. `h<8 hex>` hashes the box health vector
(`gh-app=ok,gh-pat=failing`, from `GET /api/box-read-failures`). So a changed
queue, the next age bucket or a changed credential state is a new fingerprint.

A `call-guard repeat` refusal on a triage tick with gate `RUN queue-pending`
or `RUN ts-deferred` and a pending key is a failure, not a skip:

- the project log line is `rc=74 :: call-guard refused with work pending`,
  the run beat has rc 74, the lane tick is `failed` and the job is `failed`;
- `cg_pending_refused` posts one `cg_pending_refusals` row
  (`POST /api/cg-pending-refusals`). A failed POST logs
  `cg-pending: counter row not written (rc N)`;
- then it writes one warn alert, id `call-guard-pending:<project>`, at most once
  per `CALL_GUARD_PENDING_ALERT_S`. The alert is written also when the POST
  failed. The driver writes no raw `triage run exited rc=74` ALERTS line.

With no pending key the refusal stays `rc=skip`, rc 0 (BH-4120). The kill row
`lib.call-guard.call_guard_pending_fail = 0` restores today's behaviour
everywhere, spend included: `rc=skip`, no queue fingerprint on the triage
tick (no `AGENT_CALL_FP`, the fallback key), the board fp alone on a shard (no
`:q..:h..` tag), and no could-not-read stamp clear.

A shard refused with `repeat` whose ticket has a pending ready line does the
same: the line is `shard <KEY> rc=74 :: call-guard refused with work pending`,
and the row carries the key. A shard refusal right after a could-not-read skip
(the newest `logs/decisions.log` line for the key is `skip` and
`cnr_classify_text` says `could-not-read`) clears the spend stamp
(`REARM_UNOWNED`) instead of keeping it: that verdict learned nothing.

`bin/lib/ph-cg-pending.sh` (pipeline-health, namespace `cgpending`, project
scoped, retractable) pages when at least `PH_CGPENDING_MIN` (1) of a project's
last `PH_CGPENDING_WINDOW` (6) `rc=` lines are a refusal with work pending,
TTL `PH_CGPENDING_TTL_S` (10800); the three are pipeline-health knobs. Verified by `tests/call-guard-pending.bh-10452-test.sh`
and `tests/call-guard-shard-infra.bh-10452-test.sh`.

### BH-9818: the first repeat refusal parks the key

The cause (project-6-os, 2026-11-18, read from the jobs worker's D1 rows).
The 2 paid shard calls per fingerprint did give a result, and the result was
`skip` (`triage_state` 3814: "PLAN_BLOCKED ... a relaunch would fail at the
same point"; 3797: "PR #3811 is open and covers the scope"). The harness did
not act on it. The queue unit of these keys was a `build_queue` row in status
`queued` (phases `plan_blocked`, `ejected`, `in_queue`), listed as QDIRS by
`bin/lib/rt/scope.sh`. The pool does not spawn those phases, and the
session's only release tool, `bin/queue-line-drop.sh`, removes READY lines
and `ready` rows only. So the unit came back on every tick. The BH-3949 park
did fire (`triage_state` 3788: `hold`, `call-guard-exhausted`), but
`ts_unit_skip` stops board-only keys only. The BH-9286 counter never reached
3 in a row, because the QDIRS text carries `attempt N, queued <stamp>` and
changes on every watchdog re-queue. The 24 h guard window then let 2 paid
calls through again each day (`3814:15b7a3da8883acd3 paid=10 refused=13`).

Three fixes, none of which changes the guard limit:

- Park (`bin/lib/triage-repeat-park.sh`). In `bin/triage-shard.sh`, after the
  BH-9286 note, `trp_on_repeat` handles a `call-guard repeat` refusal (rc 74):
  1. It writes `state/triage-repeat/<p>/<KEY>.park` first. The line is
     `<board id>\t<cg fp>\t<epoch>\t<rebase>\ttriage-repeat-refused: <mark>\t<qsig>`.
     The board id is the sha256 (16 hex) of the ticket's own entry in
     `state/<p>.gate.pending` (`_tsh_fp_pending`). The qsig (BH-9863) is
     `triage_shard_qsig`: the key's build records and the state of what it
     waits on (`bin/lib/wait-sig.sh`). A park from before BH-9863 has 5
     columns.
  2. It drops the READY line(s) and `ready` row(s) through
     `bin/queue-line-drop.sh`.
  3. It records one `lifecycle_note` (`triage-repeat-refused: ...`).
  4. It posts 1 plain board comment per (KEY, board id) through
     `bin/lib/tracker.sh`. `.commented` is written only after rc 0. On a
     failure it writes one warn `bin/alert-line.sh` line
     (`--id triage-repeat-comment-<p>-<KEY>`).
  The dispatcher (`bin/lib/rt/shards.sh`, block `repeat park`) calls
  `trp_parked` before `ts_unit_skip`. A parked key gets no shard, for board,
  queue and result units alike, and the summary line says
  `— repeat-parked: <keys>`. A new comment or an edited body moves the board
  id: the park and `.commented` are deleted (`unparked: board entry changed`)
  and the next tick starts the shard 1 time. On an in-app board our own
  comment moves the entry, so the first move after it is absorbed once
  (`rebase=1`). GitHub boards already hide our App's comment. The park also
  lifts when the board id is unchanged and the qsig moved (BH-9863): the
  blocker's build ended, its PR merged or closed, or the key got a new
  record. Then only the `.park` is deleted (`unparked: queue state changed
  (blocker or build record moved)`) and `.commented` stays, so the same
  board state gets no second comment. A queue-line reword, a queue-row
  rewrite or another key's record does not move the qsig. No gate file,
  or a corrupt park file, dispatches. Knobs
  (`catalog/lanes.d/_lib.triage-repeat-park.json`): `TRIAGE_REPEAT_PARK`
  (1, 0 = off) and `TRIAGE_REPEAT_PARK_KEEP_S` (30 days: older park files
  are pruned once per tick).
- Dead-ticket sweep (`bin/lib/queue-dead-sweep.sh`, block
  `dead-ticket queue sweep`, after the BH-9286 closed-issue drop). `qds_sweep`
  makes one list read `GET /api/queue?project=<p>&status=queued&limit=200` per
  tick. For a label that is not in that list it makes one PK read, up to
  `QUEUE_DEAD_SWEEP_MAX_READS` (10) per tick. It removes the queue units of a
  label whose phase is `plan_blocked`, `abandoned` or `closed`, or whose
  newest `builds/<p>-<label>-*` dir carries `SUPERSEDED`. The READY line and
  `ready` row go through `bin/queue-line-drop.sh`. A `closed` row is also
  set `failed`. Each removal writes 1 log line
  (`queue-dead-sweep: removed <label> (<why>)`), and the summary says
  `— dead: <labels>`. Board and result units stay. A failed read keeps every
  line. Knobs (`catalog/lanes.d/_lib.queue-dead-sweep.json`):
  `QUEUE_DEAD_SWEEP` (1, 0 = off) and `QUEUE_DEAD_SWEEP_MAX_READS`.
- Stuck-queue escalation (`bin/lib/stuckqueue-escalate.sh`, in the
  `stuck queue` block of `bin/pipeline-health.sh`). A firing is a call 7200 s
  or more after the last one. When one queue file fires
  `STUCKQUEUE_ESCALATE_AFTER` (5, 0 = off) times with no change of its
  mtime or size, one critical `bin/lane-alert.sh` message goes to the
  operator (`--id ph-stuckqueue-escalate-<p>-<KEY>`). The message carries the
  park reason of the key, and (BH-9863) ends `Gate: <gate>: <detail>.` from
  `sqg_gate` (`bin/lib/stuckqueue-gate.sh`). The alert itself says
  `held by <gate>: <detail>`; `bin/stuckqueue-why.sh <project> <KEY>...`
  prints the same gate for an operator. Later firings send nothing until the file changes,
  and the key stays in FIRED, so the alert row is not retracted.

Verified by `tests/triage-repeat-refused.bh-9818-test.sh`,
`tests/queue-sweep-dead-tickets.bh-9818-test.sh` and
`tests/stuckqueue-escalate.bh-9818-test.sh`; the BH-9863 parts by
`tests/triage-repeat-requeue.bh-9863-test.sh` and
`tests/stuckqueue-gate.bh-9863-test.sh`.

### Head-bound review stages (BH-3930)

Two more guard stages are on by default, both at K=1: `review-head` and
`lead-head`. Their fingerprint is the shared per-head one that
`bin/lib/review-bought.sh` builds, so every lane that reviews the same head
counts against the same key:

| Stage | K | Fingerprint (`review_fp` / `lead_fp`) |
|---|---|---|
| `review-head` | 1 | `review:<repo>#<n>@<sha>` |
| `lead-head` | 1 | `lead:<repo>#<n>@<sha>` |

One paid review per head. The paid exceptions are named: a retry that has a
real reason to buy again appends `~<reason>` (`^[a-z0-9]{1,24}$`), which makes
it its own fingerprint and so exactly one more paid call. The reasons are
`~rereq` (a re-review request on the same head), `~stepup` (a step-up to a
stronger review), `~noverdict` (the paid call returned no verdict),
`~unread` / `~unbody<D>` (BH-8081: a later claim of a lead head whose paid
round and its `~noverdict` retry had no readable verdict; one call, no retry,
and a second unreadable answer alerts, see `bin/lib/lead-unread.sh`) and
`~rebuy<epoch>` (the operator set `REVIEW_DEDUPE_REBUY_AFTER` after a prompt or
model change). The builder does not check a reason against that list; it
drops only a suffix outside `^[a-z0-9]{1,24}$`, with one line in
`logs/review-bought.log`, and returns the plain per-head fingerprint.

No lane uses these stages yet. Each one moves onto them in its own ticket by
setting `AGENT_CALL_GUARD_STAGE=review-head|lead-head`. Until it does, `review`,
`mc-rereview` and `lead-review` keep the K in the table above. A box with a
`lib.call-guard.call_guard_stages` or `lib.call-guard.call_guard_max_map` row
does not get the two stages from the code default; the row has to name them.

## Not here: operator-token hardening

`DELETE /api/call-guard`, `force:true` and the `lib.call-guard.*` settings
writes are authorised by `HARNESS_SECRET`, like every other worker route. An
operator-only token for them belongs to the security wave (C3, the
`HARNESS_SECRET` split), not to this change.

## Where to look

- `logs/call-guard.log`: one line per refusal or unguarded run.
- `ALERTS.log`: ONE line per (project, stage) per UTC day,
  `[call-guard] REPEAT CALLS REFUSED` naming the top fingerprints,
  `[call-guard] COUNTER UNREADABLE`, or `[call-guard] ROUTE MISSING`. Both route to the **warn digest**
  (`bin/lib/alert-state.sh` builtin rule), never an immediate page.
- `bin/jobs-client.sh call-guard [project] [stage] [hours]`: paid and refused
  counts per fingerprint from D1. `call-guard-reset` is the per-work reset.

## Verified by

- `worker/jobs/test/call-guard.k3.test.js`: the worker's real SQL on
  node:sqlite. K then refuse, a new head is new work, idempotent claims,
  unbilled frees the slot, empty keeps it, the window, validation, top
  fingerprints, and the table self-creating on an empty D1.
- `tests/agent-call-call-guard.k3-test.sh`: drives the real `agent-call.sh`
  against fake vendors and a fake worker. Covers parity, second call refused,
  a new head allowed, the review default K=2, one warn digest line, empty as
  paid, unbilled, metered fail-closed and subscription fail-open (worker down
  and HTTP 500), no metered descent, the kill switches, guard stages, and the
  real `bin/triage-shard.sh` wiring.
- `tests/review-prs-gh-dedup-test.sh` G18 and
  `tests/review-autopilot-post-retry-test.sh` (the PR+head keys and the
  before-billing arm).
