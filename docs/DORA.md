# DORA + unit economics — the daily digest

`bin/dora-digest.sh` reads the records this fleet already writes and says, once a
day, how fast it ships and what that cost. It computes nothing new: every figure
below already existed in a log, a csv or the ledger, and the only thing missing
was a lane that reads them on a schedule.

**Why it exists.** On 2026-09-15 the operator asked three questions in one day — "how's
the project-5 drain", "cost per PR", "when do the max accounts hit caps" — and
each one was answered by hand, by grepping four logs and a csv. Any number that
has to be assembled by hand is a number nobody checks on the days nobody asks.

```
bin/dora-digest.sh                     # trailing 24h, writes the files, posts the beat
bin/dora-digest.sh --window 7d         # trailing 7 days
bin/dora-digest.sh --window 24h --print   # read-only: prints, posts nothing, writes no file
```

Cron on the hub: daily 07:00Z (`cron/lanes/791-dora-digest.cron`). Off:
`flags/lane-off-dora-digest` or `flags/dora-digest-off`; both stop `--print` too.

`--print` with neither `--send` nor `--out-dir` writes nothing under the harness
root and sends only GET requests (BH-11921). Its libs and children work in a
temporary root that is removed at the end, and its run log goes to stderr. With
`--out-dir DIR` or `--send` the files are written as in a normal run.

## Output

| where | what |
| --- | --- |
| `state/dora/<date>.json` | the full payload. Every metric carries the file (or route) it came from and the line/row counts read, so any figure can be re-derived by hand. A non-default window writes `state/dora/<date>-<window>.json`, so the 7d run never clobbers the daily one. |
| `state/dora/latest.txt` | the plain-text message, complete and untruncated. |
| one fleet-topic beat | the same text, `{kind:fleet_alert, project:fleet, triaged:true}` — the pass-through `bin/alert-digest.sh` and `bin/cost-rollup.sh` already use to put a daily digest in the topic without going through alert quarantine. Truncated at `DORA_TEXT_MAX_CHARS`; `latest.txt` is always whole. |

## Where every number comes from

**Merges and lead time — `GET /api/metrics/dora?days=N` on the harness-jobs
worker** (`computeDora` in `worker/jobs/src/lib/core.js`, served by
`worker/jobs/src/routes/dora.js`; the DORA panel from #274).
This is the most reliable of the three candidates and the digest says so in the
payload: it is keyed per PR off the `ledgers` kind=merge rows, and it derives
lead time from `jobs.created_at` — the instant the ticket was claimed — rather
than from a build directory's mtime, which a rebuild rewrites, or from a log
line, which rotates. `logs/merge-conductor.log` is the fallback for the merge
count and is read either way for the conflict rate. When the ledger answers, its
count is the headline and the log's own count rides along as
`merged_conductor_log`; when it does not, `merged_source` names the fallback and
lead time reports `n/a (source /api/metrics/dora absent)` rather than a zero.

**Launch lead time — `jobs.issue_created_at` → `jobs.first_spawn_at`.** How long
a ticket waits between being written on the board and this fleet putting an
agent on it. Both stamps live on the `jobs` row, and they are recorded for
GitHub-Issues projects only: an in-app board hands us no issue `createdAt`, so
those rows keep a null and are counted as dropped rather than as a zero wait.
The shape the worker and the digest agree on is, per project,
`launch_lead_time: {p50_s, p90_s, n, basis, dropped_n}` — `n` is the number of
jobs both stamps were readable on, `dropped_n` the number that had only one or
neither, `basis` the string naming which rows were measured — and
`totals.launch_lead_time` with the same keys across every project. A payload
with no `launch_lead_time` key came from an older worker, and the digest prints
`n/a` for it rather than a zero.

**Ticket to merge — `jobs.issue_created_at` → `ledgers(kind='merge').created_at`
(BH-11921).** How long a ticket takes from the moment it is filed to its merged
PR: p50, p90 and the sample size, per project, over the digest's window. Each
merged PR is one sample, so a ticket with two merged PRs gives two. The earliest
build job on the PR names the ticket (a review job never does), and the start is
the earliest stamp of any job of that ticket. A merge with no job, no stamp, a
bad stamp or a negative span is counted in `unmeasured_n` and never in the
median. The route adds `ticket_to_merge: {p50_s, p90_s, n, unmeasured_n, basis,
evidence}` to each project and to `totals` only for `ticket_to_merge=1`; without
it the answer and its 7 reads do not change. A failed read leaves the key out and
adds a `gaps` line. The parameter also works with `from` and `to` (merges in
`[from, to)`, the newest `mc.period.csv_row_cap` of them); a `format=csv` answer
has no such column. The text has one line per project with a sample, `(n=<n> of
<merges> merges)`, then one `no data:` line that names every fleet.conf project
with n = 0. In-app board projects have no `issue_created_at`, so they are always
in that line. `n/a (source ... absent)` means the number was not read at all.

**Conflict rate — `logs/merge-conductor.log`.** DISTINCT PRs entering
`NEEDS_REBASE` (the state the conductor moves to on `mergeState DIRTY`) over that
same log's merge count. A PR that bounces in and out of `NEEDS_REBASE` three
times is one conflict, not three; the raw `merge=DIRTY` line count is reported
beside it as `dirty_log_lines` for anyone who wants the churn.

**Rebuild rate, lane deaths, abandonment — `logs/blocked-resolver.log`.**
`REBUILD FRESH n of m` and `FIX ROUND` are counted as EVENTS (three rebuilds of
one ticket is three rebuilds). Lane deaths, `red-twice` parks and `ABANDONED` are
counted as DISTINCT `<project>/<ticket>`. A lane death is a park whose reason
names a dead pool lane (`pool-died`, `pool-died-twice`) — that is the only place
this fleet writes a lane's death down in a form keyed to a ticket.

**Change-failure proxy — the ledger's `outcome_metrics` reverts/reopens PLUS the
resolver's `red-twice` parks**, over the merge count. It is a PROXY and named as
one: `main_red` (the ledger's "we merged green and main went red") rides beside
the rate without entering it, the same split `bin/outcome-metrics.sh` and the
OUTCOMES screen already make.

**Money — `state/cost/fleet-cost.csv`,** read BY COLUMN NAME (`ts`, `project`,
`cost_usd`, `billing_mode`, `auth_account`). Not by index: that file's column
order has moved before, and a digest that reads column 13 reports a token count
as dollars the day somebody inserts a column. `billing_mode=subscription` is
absorbed, `metered` is cash, anything else is `unknown_billing_usd` — a blank
mode is never quietly counted as free. An unpriced row costs $0 and still counts
in `rows`, with the count of them in
`sources.fleet_cost_csv.unpriced_rows_in_window`.

**`$/PR`, two ways, both named.** `per_pr_usd` divides a repo's whole window
spend (triage and preplan included — spend that opened no PR is still spend) by
its merge count. `fleet.cost.per_pr_usd_all_in` additionally carries the lanes
that own no repo — alert triage, the medic, fleet chores — itemised under
`fleet.cost.non_repo_usd`, because that is what the bill actually is.
`cost.attributed` is the independent cross-check: `state/cost/cost-per-pr.csv`,
which the rollup priced per PR, joined on the PR urls this window merged. That
csv has no timestamp column, so the window comes from the merge log; the payload
says so.

**Box test minutes — `builds/<dir>/pipeline.log` `STAGE-TIMING` lines.** How many
minutes this box spent running the repos' own suites, per project and per merged
PR (`box_test.minutes`, `box_test.per_pr_min`, read from `DORA_BUILDS_DIR`, with `denominator` and
`denominator_source` naming the merge count it divided by). The source line is
the one `STAGE_END` writes around every call of `HARNESS_SUITE_RUN` in
`bin/run-build.sh` — stages `suite` (before the lenses read the diff),
`suite-fix` and `suite-head`. Nothing else is counted: a `gates` line or a stamp
outside the window does not move the number. The project comes from the build
directory's name, after one optional `fly-`/`pool-` copy marker (the hub ingests
a relayed build as `fly-<project>-<KEY>-<stamp>`, and `bin/project-of.sh`
strips `pool-` for the same reason); the longest registered project name wins, so
`sib-nav` never rows under `sib`. A build directory that matches no registered
project is counted in `sources.builds_pipeline_logs.unattributed_builds` and its
minutes land in the fleet total only — a row would have to invent an owner.
**A full run and a selected run both count, on purpose:** the metric is minutes
spent, not suites run, so the win from per-diff test selection (#483) shows up as
this number falling rather than as a second metric to reconcile against it.

**Weekly caps — `state/quota/<account>.json`** (`bin/quota-poll.sh` writes them;
`bin/quota-status.sh` renders the same files interactively). Each account's
weekly `pct` and the instant it resets. An account whose poll errored reports
`null`, never 0, and the message names it under "caps unreadable" — an account
that cannot self-report is a blind spot, not an idle account.

**Cash overage — `logs/extra-usage-<account>.csv`.** The newest row for the
absolute figures, and `window_delta_usd` as a difference of two meter reads: the
last sample BEFORE the window opened against the newest one. With no earlier
sample the basis says `PARTIAL`. `last_sample_at` is how you spot a stale meter:
if it is hours behind the window, the absolute figures are as old as it says —
`bin/extra-usage-track.sh` is the lane that alerts on that, not this one.

## Two rules the whole thing is built on

**A missing source is `n/a (source X absent)`, never 0.** "Zero merges" and "we
cannot see the merges" are different facts about the fleet, and a digest that
renders them identically teaches its reader to distrust both. Every degradation
also appends a line to `notes[]`, naming the file.

**A rate divides by the denominator it names.** Conflict and rebuild rates are
counted off `logs/merge-conductor.log`, so they divide by THAT log's merge count
— which is usually a little below the ledger's headline, because the two cover
slightly different sets of PRs. Mixing them inside one ratio would be two
measurements wearing one name. Each rate carries `denominator` and
`denominator_source`.

## The one thing that pages

If the ledger route AND `logs/merge-conductor.log` are both unreadable, the
digest cannot measure the fleet's output at all. It still writes its files (all
`n/a`), and it appends ONE line to `logs/ALERTS.log`, once a day, naming what is
needed. Without that line, an unmeasurable fleet and a quiet day look the same
(`docs/LESSONS.md`, "stopping is an alert, not a whisper").

**GitHub REST budget — `bin/gh-budget-report.sh`** (BH-6974), which reads the
fleet's `gh_ledger` table through `GET /api/metrics/gh-ledger?group=` (this
box's `state/gh-rest-ledger/` files when the worker does not answer). The
digest runs it once with its own merge count (`--merged`), so the dora route is
still read once. One line before `sources:`: `github REST: <calls> calls,
<charged> charged, <n>/merged PR; top pollers: <lane> <class> <charged> | …`
(5 pollers). The payload key `gh_budget` carries the same numbers, and its
`status` is `ok`, `off` (knob) or `error` (the report failed: one
`dora-digest.log` line, the text says `github REST: n/a (error)`, no page).
The full report is `state/gh-budget/<date>.json`.

## Conflicts block (BH-6965)

`repos[].conflicts` and `fleet.conflicts` in `state/dora/<date>.json`, parsed by
`bin/dora_conflicts.py` from four files. Each figure is `null` with
`unavailable.<figure> = "n/a (source X absent)"` when its file is absent.
`fleet.conflicts.source` names the source of each figure.

| figure | source | how to re-derive it by hand |
| --- | --- | --- |
| `dirty_events` | `logs/merge-conductor.log` | count the in-window lines `<slug>#<n> <prev> -> NEEDS_REBASE`. These are EVENTS: a PR that goes DIRTY twice counts 2. `conflict.dirty_prs` stays the DISTINCT count. |
| `rebuilds`, `merges`, `rebuilds_per_100` | `logs/blocked-resolver.log`, `logs/merge-conductor.log` | `REBUILD FRESH` park lines x 100 / DISTINCT `MERGED <slug>#<n> by` PRs, 1 place. The same numerator and denominator as `rebuild.rate`. No merges in the window: `null`, text `n/a`. |
| `fix_round_conflict` `{ok, failed}` | `state/blocked-resolver/<project>/<key>.json` | `attempts[]` whose `at` is in the window and whose `detail` carries ` · fix-round-conflict ok` or ` · fix-round-conflict failed` (the BH-6964 writer). A record file older than the window start is skipped unread (`sources.resolver_records.files_skipped_stale`). |
| `dirty_to_clean_min` `{p50, p90, n, open}` | `logs/merge-conductor.log`, `logs/repair-on-push.log` | One episode per PR. It opens at a `-> NEEDS_REBASE` transition or a `REPAIR pr=<n> ... action=rebase reason=conflict` line. It closes at the first later transition whose new state is not `NEEDS_REBASE` and whose `merge=` is `CLEAN`, `UNSTABLE`, `BLOCKED`, `HAS_HOOKS` or `BEHIND`, at `MERGED <slug>#<n> by`, or at `REPAIR pr=<n> ... action=rebase reason=pushed`. Only episodes that open and close in the window are in `n`; one still open at the end counts in `open`. Nearest rank: `sorted[ceil(p*n)-1]`, minutes. |
| `repair_wakes` | `logs/repair-on-push.log` | DISTINCT `wake=<id>` on `REPAIR` and `wake=<id> repo=<slug> range=` lines, minus wakes whose last in-window line is `wake=<id> left for next tick`. A project gets a wake through its repo slug (lowercased) in fleet.conf; an unowned repo counts in the fleet total only. |

Text: one `conflicts (fleet): dirty <n>, rebuilds <r>/100 merges (<rebuilds> of
<merges>), fix-round-conflict ok <n> failed <n>, dirty->clean p50 <m>m p90 <m>m
(n=<n>, <n> open), repair wakes <n>` line, then one `conflicts <project>: ...`
line for each shown repo row with conflict activity.

**The alert.** When a project's rebuilds per 100 merges over the TRAILING 24 h
(always 24 h, whatever `--window` is) is strictly over the threshold, the digest
appends ONE `[dora-conflicts]` line to `logs/ALERTS.log` through
`bin/alert-line.sh --id dora-conflicts` (one console row, also on a
`--no-send` run). The line names every
project over the threshold. It is written at most once a UTC day
(`flags/alerted-dora-conflicts-<YYYYMMDD>`). Equal is not over, and a project
with no merges is never over. The threshold is the settings row
`conflicts.rebuild_alert_per_100`, then `DORA_CONFLICTS_REBUILD_ALERT_PER_100`,
then 40. The row is read only when a settings client is loaded (the ledger read
loads `bin/jobs-client.sh`). `fleet.conflicts.alert_threshold`,
`alert_threshold_source` (`row`, `env` or `default`) and `alert` (the trailing
24 h figures, the projects over and the exact line) record the decision.

## Review block (BH-6969)

`fleet.review` in `state/dora/<date>.json`: PRs by review tier and mode, verdict
flips, reverts and main-red culprits by tier, and review $ per PR by tier. The
fleet only, not per repo. `bin/dora-digest.sh` reads
`GET /api/metrics/review-tiers?days=<max(window days, 7)>` on the harness-jobs
worker (`worker/jobs/src/routes/review-tiers.js`), and `bin/dora_review.py`
counts the rows. The route answers four lists, each with a LIMIT and a
`capped.<list>` flag:

| list | rows | read |
| --- | --- | --- |
| `merges` | `{pr_url, merged_at}` | `ledgers` kind `merge`, status `merged`, `updated_at` since the window start (`merged_at` is `updated_at`: the ledger PUT keeps `created_at` from the first write, which is the park time for a PR parked before it merged) |
| `verdicts` | `{id, repo, pr, head_sha, verdict, source, review_tier, review_mode, created_at}` | `verdicts` with source `lead` or `risk-tier`, `created_at` since the window start minus 14 days (the verdict that decided a merged PR can be older than the window) |
| `reverts` | `{repo, pr, outcome, created_at}` | `outcome_metrics` outcome `reverted`, `created_at` since the window start |
| `culprits` | `{key, status, pr, updated_at}` | `ledgers` kind `main_red_attrib` (`detail.pr`), `updated_at` since the window start |

The rules, to re-derive a figure by hand:

* **Cohort of a verdict row.** `review_mode` or `source` = `risk-tier`: `low`.
  Else `review_mode` = `intent`: `intent`. Else `review_mode` = `full`: `full`.
  Else `source` = `lead` with no mode: `full` (before BH-6967 every lead review
  was full). Anything else is `untiered` and is never in the alert.
* **Group** (`groups` keys): `<review_tier or untiered>/<risk-tier|intent|full>`,
  `untiered` for a row with no cohort, and `no-verdict` for a merged PR with no
  verdict at or before its merge.
* **reviewed**: PRs with a verdict row in the window, under the newest such row.
  **merged**: PRs merged in the window, under the newest row (by `id`) with
  `created_at` at or before the merge.
* **flips**: two consecutive rows (by `id`) on the same repo, PR and head (head
  lower-cased) where one is `BLOCK` and the other `MERGE` or `MERGE-WITH-NOTES`.
  Counted in the window of the later row, under its group.
* **reverts**: a PR merged in the window with an `outcome_metrics` row of
  exactly `reverted` (not `reopened`, not `merged_then_red`). A bare PR number
  is read as `https://github.com/<repo>/pull/<n>`.
* **main_red_culprits**: a `main_red_attrib` row updated in the window whose key
  is `<owner>/<repo>@<40 hex>` and whose `pr` is a positive integer, any status,
  under the group of that PR.
* **cost** `{priced, unpriced, review_usd_per_pr, total_usd_per_pr}`: merged PRs
  joined to `state/cost/cost-per-pr.csv` on `pr_url`. `review_usd` is the sum
  of the `stage_breakdown` entries whose stage matches
  `DORA_REVIEW_COST_STAGE_RE` (case-insensitive search, default `review`);
  `total_usd` is `cost_usd`. A PR with no csv row is unpriced, never $0. Lead
  review spend that `bin/cost-rollup.sh` does not bind to a PR is not in the csv,
  so it is not in this figure.
* **revert_7d** `{low, intent, full}`: `reverted / merged` over the PRs merged in
  the trailing 7 days (always 7 days, whatever `--window` is), by the verdict
  that decided each PR. No merges: `rate` is `null`.

`status` is `ok`, `off` (`DORA_LEDGER=0`, or no worker client), or `error` (the
read failed or answered no `verdicts` array, `bin/dora_review.py` is not
installed, or the module raised). On `off` and `error` every figure is `null`,
`unavailable` says why, and the text is one `review: off (...)` or
`review: n/a (...)` line. A capped list is named in `incomplete`.

Text: one `review <group>: reviewed <n>, merged <n>, flips <n>, reverts <n>,
culprits <n>, review $<x>/PR of $<y>/PR (<n> priced)` line per group, then
`review 7d reverts: low <r>/<m> (<p>%), intent ..., full ...; margin <m> (<src>)`.

**The alert.** When the low or intent cohort's 7-day revert rate minus the full
cohort's is strictly more than the margin (exact fractions; a cohort with no
merges is never over; a cohort, or a full cohort, with fewer 7-day merges than
the minimum sample is not compared), the digest appends ONE `[dora-review-tiers]` line to
`logs/ALERTS.log` through `bin/alert-line.sh --id dora-review-tiers`. The line
names every cohort over and the counts behind each rate. It is written at most
once a UTC day (`flags/alerted-dora-review-tiers-<YYYYMMDD>`, set before the
line). It is withheld when the merges, verdicts or reverts list is capped, and
the text says so. The margin is the settings row `review.tier_revert_margin`
(seeded `0.02`), then `DORA_REVIEW_TIER_REVERT_MARGIN`, then `0.02`; a value that
is not a decimal 0..1 is ignored with one `dora-digest.log` line. The minimum
sample is the settings row `review.tier_revert_min_n` (seeded `5`), then
`DORA_REVIEW_TIER_REVERT_MIN_N`, then `5`; `fleet.review.min_n` and
`min_n_source` record it.
`fleet.review.margin`, `margin_source` (`row`, `env` or `default`) and `alert`
(`over`, `withheld`, the exact `line`) record the decision.

## Landing block (BH-6748)

`fleet.landing` in `state/dora/<date>.json`, and one `landing <project>:` line
per project with landing activity in the window (a `landing_decisions` row of
any mode, or a direct merge). `bin/lib/landing-sources.sh` `ls_fetch` reads the
rows; `bin/dora_landing.py` counts them. The same reader and the same rules are
behind `bin/landing-replay.sh`, the evidence for the optimistic-landing flip
(docs/OPERATING.md, "Optimistic landing: measure, then flip").

| source | read | kept |
| --- | --- | --- |
| `decisions` | `GET /api/landing-decisions?repo=<r>&limit=200[&before_id=<id>]` per fleet repo, newest first, `before_id` = the smallest id of the last page; stops at the first row before the window start, at `truncated:false`, or after `landing.report.decision_pages` pages (capped). A worker that ignores `before_id` stops the read (capped, `cursor ignored`). | rows with `at` in the window |
| `merges` | `GET /api/ledger?kind=merge&limit=1000`, paged by `before` + `before_key`, `landing.report.ledger_pages` pages | `status = merged`, `updated_at` from the window start |
| `ci_batches` | `GET /api/ci-batches?repo=<r>&since=<start>&limit=5000`, active repos only | every row |
| `pulls` | GitHub REST `repos/<r>/pulls?state=closed&sort=updated&direction=desc&per_page=100`, active repos only, `GH_REST_OPTIONAL=1`, `landing.report.gh_pages` pages | `updated_at` from the window start |
| `ejected` | `state/merge-conductor/attempts.txt` (the hub only) | `ejected <owner/repo>#<n> <head>` lines |

No repo has activity: `ci_batches` and `pulls` are `off` and GitHub is not
called. Every decisions read failed: nothing else is read.

The rules, to re-derive a figure by hand:

* **Path of a merge.** `direct` when the merge ledger `detail`, split on
  whitespace, has the token `path=direct` (`mc_settle_merged` writes
  `merge-conductor path=direct` for a direct landing). Every other merge is
  `queued`.
* **merges** `{direct, queued}`: merge ledger rows in the window, by path.
  This count is a measured 0 when there was no direct merge.
* **direct_reverted** `{reverted, of}`: direct merges in the window whose PR a
  revert PR names. A revert PR has the main-red label (`MC_MAIN_RED_LABEL`,
  default `fix-main-red`), is merged, and names the culprit by the title
  `revert: #N`, the branch `main-red-revert/pr-N-<sha12>`, or a `Revert "..."`
  title with a body line `Reverts <repo>#N`. A PR without the label is not
  counted. `null` (`n/a`) when there was no direct merge. `reverted` is
  `null` (`n/a of N`) when the `pulls` source is not `ok`: a refused or failed
  GitHub read is "unknown", never "0 reverted".
* **ci_min_per_merge.queued**: the sum of `billed_min` of the repo's batches
  completed in the window, divided by the queued merges. `null` with no batch
  row or no queued merge. `ci_min_per_merge.direct` is always `null`: a direct
  merge runs no merge-queue batch, and its push run on main is in no ledger.
* **open_to_merge** `{direct, queued}` `{p50_s, p90_s, n, no_open_time}`: the
  PR's GitHub `created_at` to `merged_at`, nearest rank (`ceil(p x n)`-th
  smallest). A merge with no pulls row is counted in `no_open_time`. `null`
  percentiles when `n` is 0.
* **shadow_agreement** `{agree, of, rate, pending}`: over DISTINCT PRs with a
  `mode=shadow, would=direct` row in the window, judged at the newest such
  row's head. `of`: those with a merge row. `agree`: merged on the queued path,
  no `ejected` line for that head, and not reverted. `pending`: not merged
  yet. `rate` is `null` when `of` is 0. `agree` and `rate` are `null`
  (`shadow agree n/a of N`) when the `pulls` or the `ejected` source is not
  `ok` (off the hub `ejected` is `absent`): an unread revert or ejection is
  "unknown", never a 100% agreement. The `landing sources:` line names the
  source.

`status` is `ok`, `off` (`DORA_LEDGER=0`, or no worker client), or `error`
(every decisions read failed or answered no `rows` array,
`bin/dora_landing.py` is not installed, or the module raised). `error` and
`off` are one `landing: n/a (...)` or `landing: off (...)` line. `sources`
records each source's `status`, `why`, `pages` and `capped`, and `knobs` the
page caps in force. When a project line is printed, or a source is capped, a
`landing sources:` line names each source; a capped one says `(capped)`.

**The replay.** `bin/landing-replay.sh [--days N] [--last N] [--repo r] [--json]`
reads the same sources over the last N days (the settings row
`landing.replay.days`, then `LANDING_REPLAY_DAYS`, then 7; 1..90). Per repo
and in total, over DISTINCT PRs with a `would=direct` row of any mode (newest
head): `would_direct`, `merged`, `reverted` (`n/a` when the pulls read failed),
`ejected` (`n/a` off the hub), `pending`, and `ci_min_saved` = the would-direct
PRs merged on the queued path x the repo's batch minutes per queued merge in
the window (an estimate; `n/a` with no batch rows). It also prints the 5
commonest `would=queue` reasons and one `source` line per source. Exit 0
printed, 2 usage, 3 every decisions read failed.

The page caps are settings rows, seeded by
`worker/jobs/schema.d/202610261457-bh-6748-landing-report-knobs.sql`:
`landing.report.decision_pages` (10), `landing.report.ledger_pages` (5),
`landing.report.gh_pages` (3); env `LANDING_REPORT_DECISION_PAGES`,
`LANDING_REPORT_LEDGER_PAGES`, `LANDING_REPORT_GH_PAGES` when there is no row.

## Subagent share block (BH-10209)

`fleet.subagent_share` in `state/dora/<date>.json`, and one message line:

```
subagent share of execute $, 7d: fleet 12.3% ($41.20 of $335.00 measured, 52 of 60 rows); boardh 20.1%, mk 8.0%
```

What it is: the part of execute spend that subagents (Agent/Task calls inside
the session) bought, per project and fleet, over the last
`DORA_SUBAGENT_SHARE_DAYS` days (default 7). This window does not follow
`--window`: the ticket asks for 7 days. The counting is `bin/dora_subagent.py`.

Source: `state/cost/fleet-cost.csv`, read by header name (`ts`, `project`,
`stage`, `cost_usd`, `note`). Rows count when `stage` is in
`DORA_SUBAGENT_STAGES` (default `execute`) and `ts` is in the window. A claude
row priced from its transcript carries the note token `sub_usd:<x>`: the
subagent part of its `cost_usd` (`docs/COST.md`, "Subagent spend"). A row
without the token was not measured. It is never read as 0.

Per project and fleet: `execute_rows`/`execute_usd` (all counted rows),
`measured_rows`/`measured_usd` (rows with a token), `sub_usd` (sum of the
tokens), `share = sub_usd / measured_usd`, `coverage = measured_usd /
execute_usd`. `source` names the path, the columns, `rows_read`,
`rows_in_window` (any stage), `rows_counted` (the stages), the stages and the
window.

`n/a` forms: `n/a (source state/cost/fleet-cost.csv absent)` (status
`absent`); `n/a (state/cost/fleet-cost.csv header lacks note)` or a read
failure (status `error`); `n/a (no execute row carries sub_usd yet; ...)` when
no counted row is measured. A project with no measured row shows `n/a`.

Re-derive the fleet figure by hand (7 days, stage execute):

```bash
SINCE=$(date -u -d '7 days ago' +%FT%TZ)
python3 - "$SINCE" <<'PY2'
import csv, re, sys
m = s = 0.0
for r in csv.DictReader(open("/root/harness/state/cost/fleet-cost.csv")):
    if r["stage"] != "execute" or r["ts"][:19] + "Z" < sys.argv[1]:
        continue
    t = re.search(r"(?:^|[;.])sub_usd:([0-9]+(?:\.[0-9]+)?)(?=$|[;.])", r["note"] or "")
    if t:
        m += float(r["cost_usd"] or 0); s += float(t.group(1))
print("sub %.2f of measured %.2f = %s" % (s, m, "%.1f%%" % (100 * s / m) if m else "n/a"))
PY2
```

Nothing in this block pages. The route decision on the share (10% or more adds
a subagent model route) is a later slice of BH-10209.

## Terms block (BH-11369)

`fleet.terms` in `state/dora/<date>.json`, one fleet line and at most
`DORA_TERMS_MAX_ROWS` project lines in the message:

```
terms alpha 7d (prior 7d): merged 12 (9), jobs/PR 3.10 (4.20), calls/job 14.0 (12.1), tok/call in 2.1k out 8.0k cr 310k cw 41k (in 1.9k out 7.5k cr 290k cw 40k), $/PR $41.20 ($52.00), $/PR @2026-11-16 $38.10 ($50.30) [src fleet-cost.csv+merge-conductor.log+price_audit]
```

What it is: the cost of a merged PR split into its terms, this week against
the week before (the figure in brackets). Two windows of `DORA_TERMS_DAYS`
days (default 7): `cur` = [now - 7d, now], `prior` = [now - 14d, now - 7d).
They do not follow `--window`. The counting is `bin/dora_terms.py`.

```
USD per PR = jobs per PR * calls per job * tokens per call * USD per token
```

Sources:

* `state/cost/fleet-cost.csv`, read by header name (`ts`, `project`, `model`,
  `input_toks`, `output_toks`, `cache_read`, `cache_write`, `cost_usd`,
  `job_id`). `calls` = every row of the project in the window. `jobs` =
  DISTINCT `job_id`; `""` and `-` are not a job id. Tokens are the four sums.
  `usd` = sum of `cost_usd`; an empty `cost_usd` adds $0 and counts in
  `unpriced_rows`.
* `logs/merge-conductor.log`: DISTINCT `<repo>#<pr>` of the `MERGED` lines,
  repo to project by `fleet.conf`. A window that starts before the first
  stamped line of the log has `merged` `null` and
  `merged_unavailable` `n/a (log starts <ts>)`.
* `GET /api/price-audit?kind=model&limit=200` and `state/model-prices.json`
  (or `MODEL_PRICES`): the model rates at `DORA_TERMS_PRICE_DATE`.

Per project and fleet, per window: `merged`, `calls`, `jobs`, `tokens`,
`usd`, `jobs_per_pr`, `calls_per_job` (counts calls with no job id, so the
terms multiply back to `usd_per_pr`), `tokens_per_call`, `usd_per_mtok`,
`usd_per_pr`, `usd_per_pr_at_date`, `at_date_unavailable` and
`kept_recorded_rows`. A 0 or `null` denominator gives `null` (`n/a`), never 0.

The constant-price figure prices each row's tokens at its own model's list
rates in force at the end of the price date: the `price_audit` row with the
highest version effective by then (its new rates), else the lowest later
version's old rates, else, for a model with no audit row, the current
`model-prices.json` row when its `effective_at` is absent or by then. A null
rate is 0, as in `cost_price_tokens`. No cliff doubling, no 1h cache-write
rate. A row with 0 tokens and a cost keeps its recorded cost. The figure is
`n/a` when the date is not `YYYY-MM-DD`, the audit read failed or is off, the
audit page is full (`capped`), `model-prices.json` is unreadable, or a row
with tokens has a model with no price at the date (the reason names it).
`source.prices` says which.

`n/a` forms of the whole block: `terms: n/a (source state/cost/fleet-cost.csv
absent)` (status `absent`); `terms: n/a (state/cost/fleet-cost.csv header
lacks job_id)` or a read failure (status `error`); `terms: n/a (the terms
block failed: <class>)`. Nothing in this block pages.

## Config

Every threshold is a config value. Environment first, then
`flags/dora-digest.conf` as `KEY=VALUE` lines — env and the command line always
win, so `--window 7d` is never overridden by a file. The conf file is PARSED,
never sourced: only `DORA_*`/`QUOTA_DIR` keys with a plain value are honoured, so
config cannot become a second entry point into the lane.

| knob | default | what it does |
| --- | --- | --- |
| `DORA_WINDOW` | `24h` | trailing window, `<n>h` or `<n>d`. Anything else is refused, not guessed. |
| `DORA_SEND` | `1` | `0` writes the files and posts no beat (`--no-send`). |
| `DORA_LEDGER` | `1` | `0` skips the worker read and uses the conductor log. |
| `DORA_QUOTA_WARN_PCT` | `80` | weekly % at which an account is marked `HOT`. |
| `DORA_MAX_ROWS` | `12` | repo lines in the message. The json is never trimmed. |
| `DORA_TEXT_MAX_CHARS` | `3500` | beat truncation. `latest.txt` is always complete. |
| `DORA_OUT_DIR` | `$HARNESS/state/dora` | where both outputs land. |
| `DORA_BUILDS_DIR` | `$HARNESS/builds` | where `builds/<dir>/pipeline.log` is read for box test minutes. An absent directory is `n/a`, never 0. |
| `QUOTA_DIR` | `$HARNESS/state/quota` | the same variable `bin/quota-status.sh` reads. |
| `DORA_GH_BUDGET` | `1` | any other value skips `bin/gh-budget-report.sh` and the `github REST:` line. |
| `DORA_CONFLICTS_REBUILD_ALERT_PER_100` | `40` | the conflicts alert threshold, read after the settings row `conflicts.rebuild_alert_per_100` (BH-6965). |
| `DORA_REVIEW_TIER_REVERT_MARGIN` | `0.02` | the review-tiers alert margin, a decimal 0..1, read after the settings row `review.tier_revert_margin` (BH-6969). |
| `DORA_REVIEW_TIER_REVERT_MIN_N` | `5` | the fewest 7-day merges a cohort (and the full cohort) needs before the review-tiers alert compares it, read after the settings row `review.tier_revert_min_n` (BH-6969). |
| `DORA_REVIEW_COST_STAGE_RE` | `review` | the `stage_breakdown` stages counted as review cost in the review block. |
| `DORA_SUBAGENT_SHARE_DAYS` | `7` | the trailing days of the subagent share block (settings row `conf.dora-digest.dora_subagent_share_days`). Not a positive integer: a logged fallback to 7. |
| `DORA_SUBAGENT_STAGES` | `execute` | the `fleet-cost.csv` stages the subagent share block counts, joined with `+` (`execute+fix`); settings row `conf.dora-digest.dora_subagent_stages`. |
| `DORA_TERMS_DAYS` | `7` | the days of each terms block window (settings row `conf.dora-digest.dora_terms_days`). Not a positive integer: a logged fallback to 7. |
| `DORA_TERMS_PRICE_DATE` | `2026-11-16` | the date whose model prices give the constant-price USD per PR (settings row `conf.dora-digest.dora_terms_price_date`). Not `YYYY-MM-DD`: that figure is `n/a`. |
| `DORA_TERMS_MAX_ROWS` | `5` | project lines of the terms block in the message (settings row `conf.dora-digest.dora_terms_max_rows`). The json holds every project. |

Kill switch: `flags/dora-digest-off`.

## Tests

`tests/dora-digest-test.sh` — 191 assertions, no network and no secrets. Fixture
slices of all seven sources with hand-checkable expected values, plus the cases
whose failure would be silent: the window filter in both directions (a 5-day-old
row and a 10-day-old row, against 24h and 7d), distinct counting where it is
claimed, a rate keeping its own denominator while the ledger reports a higher
merge count, a cost csv whose columns are in a different order from production's,
suite minutes read from `builds/` with the window, the `fly-`/`pool-` copy marker
and the missing directory, a box with no sources at all, and the ledger down with
the logs up.

## Known gaps

* **Lead time needs the ledger.** Nothing else this fleet writes carries the
  instant a ticket was claimed in a form joinable to the PR that closed it, so
  with the worker unreachable lead time is `n/a` rather than approximated from a
  build directory's mtime. Approximating it would move the one number a reader
  would act on, so it is left absent.
* **Rows are keyed on the project, not the repo.** `fleet.conf` maps one repo to
  each project, and every source but the conductor log is project-keyed. A repo
  that merged something and is in no registry rows under its own slug rather
  than vanishing; a project that ever owns two repos would need the ledger to
  report per-repo lead time before this could split them.
* **Deployment frequency is not here.** `computeDora` already reports verified
  production departures (`bin/deploy-train.sh`'s `deploy` ledger rows) and the
  digest carries the lead-time basis that names them, but a deploy-frequency line
  belongs beside the deploy train's own reporting rather than in this message.
