# RED_TWICE: the cause report and the excuse gate (BH-9425)

A PR goes `RED_TWICE` when its head is red again after the red ladder re-ran
its failed jobs once (`bin/lib/mc/classify.sh`, the `red)` arm). The resolver
(`bin/blocked-resolver.sh`) then runs a fix round or rebuilds the ticket. This
doc covers two parts:

1. `bin/red-twice-report.sh` says WHY each RED_TWICE happened.
2. The excuse gate (`bin/merge-conductor.d/bh-9425-red-excuse.sh`) stops a red
   that main or a flake caused from going RED_TWICE.

Both use one decision rule, `rtc_mark` in `bin/lib/red-twice-cause.sh`.

## The marks

| Mark | Rule |
|---|---|
| `main-red` | Main failed the same job (same workflow) at that time. |
| `flaky` | The same tree passed in another run, or every failing test is a known flake (the `ci_flakes` ledger, docs/FLAKY-TESTS.md). |
| `real` | Anything else. |

Precedence: `main-red`, then `flaky`, then `real`. A read that failed is never
evidence: the report prints it as `unread (<what>)`, and the gate holds the row
for the next tick.

## The report

Run on the hub:

```bash
bin/red-twice-report.sh --last 7d --repo example-org/project-6 --dry-run
```

- `--last <N>d`: the window, 1 to 90 days (default knob `RED_TWICE_DAYS`, 7).
- `--repo <owner/repo>`: one repo only.
- `--dry-run`: read GitHub and print. Write no record, no log line, no prune.

The report reads every `<PREV> -> RED_TWICE head=<h8>` line of
`logs/merge-conductor.log` and of its uncompressed rotations. One event is one
(PR, head). For each event it reads, through `gh_ci_api` (the cached read
path): the commit (full sha, tree), the failed runs, their jobs (the failed
job and step), the failed job's log (the first failing test), main's runs of
that workflow inside +-`RED_TWICE_MAIN_WINDOW_MIN` minutes and their failed
jobs, and, only when the cause is still open, the runs of the same workflow
inside +-`RED_TWICE_TREE_WINDOW_H` hours on any branch (a same-tree pass that is not the PR's own run).

The output has three row kinds (TAB separated):

```
event   <stamp> <slug>#<pr> <head8> <required checks> <workflow> <job> <step> <test> <mark> <evidence>
group   <count> <mark> <slug> | <workflow> | <job> | <step> | <test>   <#pr,#pr>
totals  <slug>  events=<n> main-red=<n> flaky=<n> real=<n> unread=<n>
```

Groups are sorted by count. A group's mark is the majority mark; a tie prints
`mixed`. Unread events are not in a group.

Records: `state/red-twice/events/<slug_>-<pr>-<head8>.tsv`. An event with a
record costs 0 requests on later runs. A failed read writes no record, so a
later run reads the event again. Records older than `RED_TWICE_KEEP_DAYS` (30)
are deleted each run.

The cron lane (`catalog/lanes.d/red-twice-report.json`, daily at 06:47 on the
hub) runs the report with no flags. That run writes:

- one line a UTC day to `logs/red-twice.log`:
  `<date> days=7 events=<n> main-red=<n> flaky=<n> real=<n> unread=<n> top=<g>;<g> pruned=<n>`.
  A second run on the same day writes no second line.
- one line a run to `logs/red-twice-report.log`: `read=`, `cached=`,
  `requests=`, `max_req=`, `pruned=`, or `skipped=budget`.

Kill switch: `bin/harness-ctl.sh off red-twice-report`.

### Report knobs (lane `red-twice-report`)

| Knob | Default | Meaning |
|---|---|---|
| `RED_TWICE_DAYS` | 7 | the window |
| `RED_TWICE_MAX_REQ` | 300 | requests per run; an event starts only under the cap, the rest are `unread (request cap)` |
| `RED_TWICE_RUNS_MAX` | 3 | failed runs of one head, and failed main runs in the window, whose jobs are read |
| `RED_TWICE_LOG_MAX_BYTES` | 2000000 | log bytes parsed for test names |
| `RED_TWICE_MAIN_WINDOW_MIN` | 120 | minutes before and after the event for "main was red" |
| `RED_TWICE_TREE_WINDOW_H` | 24 | hours before and after the event for a same-tree pass |
| `RED_TWICE_KEEP_DAYS` | 30 | record retention |

## The excuse gate

It runs in the merge conductor's `pr_worker` red block, in actions mode only,
when the head is at rung 2 (red again after the ladder's rerun) and the red is
not a red on two consecutive heads (`MC_RED_CONSEC`, BH-7241 keeps its
RED_TWICE).

On every red tick, `mc_red_seen_main` records the main-red flag's workflow for
this head: `mainredseen <key> <head> <workflow>` in the attempts ledger.

At rung 2, `mc_red_excuse` decides:

| State | Answer |
|---|---|
| An excused rerun went out less than `MC_RED_RERUN_SETTLE_SECS` (300) ago | `WAIT_CI checks red twice, cause <c>: excused rerun <n> of <cap> in flight`, 0 reads |
| `MC_RED_EXCUSE_MAX` excused reruns spent | `RED_TWICE`; log `<key> RED_TWICE cause=<c> on <h8>: excused reruns spent (<n> of <cap>)` |
| The failed runs cannot be read | `WAIT_CI checks red twice: failed runs unread, asked again next tick`, nothing spent |
| Cause `real` | `RED_TWICE`; log `<key> RED_TWICE cause=real on <h8>` |
| Cause `main-red` or `flaky`, main red now | `WAIT_CI ... main is red (flags/<f>); one more rerun after main is green (<n+1> of <cap>)`, no rerun |
| Main green, the live head moved or is unreadable | `WAIT_CI ...`, nothing written |
| Main green, BH-10008 refuses every failed run | `RED_TWICE`; log `<key> RED_TWICE cause=<c> on <h8>: no failed run may be re-run (BH-10008): <why>` |
| Main green, a run is allowed but not yet due (`crg_check` rc 2) | `WAIT_CI ... not yet due (BH-10008)`, nothing spent |
| Main green, one run or more allowed | `redexcuse <key> <head> <epoch> <cause>` written, then `gh run rerun <id> --failed` per allowed run on the repo's App token (`mc_use_token`); `WAIT_CI ... excused rerun <n+1> of <cap>` |

In the gate, `main-red` means: a failed run of this head has the workflow
name of the main-red flag (the live flag, or a `mainredseen` line of this
head). `flaky` means: every failing test of every failed run is in the flake
gate set. The gate does not search other branches for a same-tree pass; the
report does.

### BH-10008: one rerun per (run, head)

Every excused rerun asks `crg_check` (`bin/lib/mc/rerun-gate.sh`) first, with
caller `red-excuse` and a hint:

- cause `main-red`: `main-red:<workflow>`. A `deterministic` red (a lint, test
  or build step) becomes class `main-red` and may be re-run ONCE.
- cause `flaky`: `known-flake:<names>`. A `deterministic` red becomes class
  `known-flake` and may be re-run ONCE.

The hint changes nothing else. A run at attempt 2 or more (`once`), an
`artifact` red and a run on another head are still refused. The once-claim is
taken before the POST, so one rerun per (run, head) holds across every lane.
The record line in `logs/ci-rerun-gate.log` names the class
(`class=main-red`). So in practice the second excused rerun of a head is only
for a different failed run: a run already re-run once is refused `once`.

The `redexcuse` line is written before the rerun is sent. A rerun that gh
refuses still spends the excuse, so the cap holds, and the crg claim is given
back (`crg_release`). A decision to answer
RED_TWICE writes `rednoexcuse <key> <head> <n>`, so a parked head costs 0
reads on later ticks. A new head starts at 0.

### Gate knob (lane `merge-conductor`)

| Knob | Default | Meaning |
|---|---|---|
| `MC_RED_EXCUSE_MAX` | 2 | excused reruns per (PR, head). `0` turns the gate off: every rung-2 red is RED_TWICE, as before BH-9425. Row `lane.merge-conductor.mc_red_excuse_max`. |

## Cause tickets and the Done-when metric (BH-10974)

`bin/red-twice-causes.sh` is the hub lane `red-twice-causes`, daily at 07:07
UTC, 20 minutes after the report. It does two things per repo in
`RED_TWICE_FILE_REPOS` (default `example-org/project-6`).

1. The metric, 0 GitHub requests. It reads the conductor log and its
   uncompressed rotations inside the report's window (`RED_TWICE_DAYS`, 7) and
   writes ONE line a UTC day a repo in `logs/red-twice-causes.log`:

   ```
   <date> metric repo=<slug> days=<N> merged=<n> merged_red_twice=<n> share_pct=<n|-> transitions=<n>
   ```

   `merged` is the distinct PRs with a `-> MERGED head=` line. `merged_red_twice`
   is those that also have a `-> RED_TWICE head=` line. `transitions` is the
   `-> RED_TWICE` lines. These are the two numbers of the BH-9425 "Done when":
   share 10% or less, transitions 10 or fewer a week.
2. The cause tickets. It runs `bin/red-twice-report.sh --repo <slug> --dry-run`
   and takes the `group` rows of that repo with count `RED_TWICE_FILE_MIN_COUNT`
   (3) or more, by count, then cause key, the first `RED_TWICE_FILE_TOP` (2).
   Each is filed as ONE issue on that repo, labels `RED_TWICE_FILE_LABELS`
   (`ai-build,red-twice-cause`), with the marker
   `<!-- red-twice-cause: <key> -->` in the body. The key is the first 12 hex of
   `sha1("<slug>|<workflow>|<job>|<step>|<test>")`.

Dedup: one list of the repo's `red-twice-cause` issues, open and closed. An
open issue with the marker is `reused`. A closed one closed less than
`RED_TWICE_FILE_COOLDOWN_DAYS` (14) ago is `cooling`. A list that fails or is
at `RED_TWICE_FILE_LIST_MAX` (200) stops the run with nothing filed.

Each run writes one line a repo, and one `filed` line per new issue:

```
<ts> run repo=<slug> groups=<n> eligible=<n> filed=<n> reused=<n> cooling=<n> failed=<n> dry_run=<0|1>[ stopped=<why>]
<ts> filed repo=<slug> issue=<n> key=<key> count=<n> mark=<mark>
```

`stopped=` is `no-log` (no conductor log: no metric, the filing still runs),
`budget` (`gh_budget_low`: no report call, no GitHub call), `report` (the
report failed or printed no row it can read) or `issue-list`. `failed>0`, or a
stop other than `budget`, sends ONE warn `bin/lane-alert.sh` line. `--dry-run`
prints the metric and the would-file plan and writes nothing. `--groups <file>`
reads a saved report output instead of running the report.
`RED_TWICE_FILE_TOP=0` is metric only. Kill switch:
`bin/harness-ctl.sh off red-twice-causes`.

To read the before and after numbers on the hub:

```bash
grep ' metric repo=example-org/project-6 ' logs/red-twice-causes.log | tail -14
```

## Check it on the hub

```bash
bin/red-twice-report.sh --last 7d --repo example-org/project-6 --dry-run
bin/red-twice-causes.sh --dry-run
tail logs/red-twice-causes.log
grep 'excused rerun\|RED_TWICE cause=' logs/merge-conductor.log
grep 'class=main-red' logs/ci-rerun-gate.log
```

Tests: `tests/red-twice-cause.bh-9425-test.sh`,
`tests/red-twice-report.bh-9425-test.sh`, `tests/red-excuse.bh-9425-test.sh`,
`tests/red-twice-causes.bh-10974-test.sh`.
