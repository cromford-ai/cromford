# BH-10980 (BH-9211 slice C3): the identity-release lane

C0 (PR #10748) fixed the git identity the pool builds with. Four tickets were
abandoned by the blocked-resolver before that fix: project-14 TK-16, project-13
TK-13, project-12 TK-8 and cromford TK-47. `bin/lib/rb/gates.sh` refuses every
build of such a ticket (`BUILD_REFUSED SKIP_ABANDONED`) until the ledger row
`abandoned "<project> <KEY>"` reads `released`. The lane
`bin/identity-release.sh` does that operator step once per ticket.

## What it does

The lane runs hourly at :17 on box `small` (`cron/lanes/788-identity-release.cron`).
It reads every `catalog/identity-release.d/bh-<N>.tsv` file.

1. Release phase, per row. The ledger kind is `identity-release`, key `"<project> <KEY>"`.
   - A row that reads `queued`, `skipped-closed` or `skipped-open-pr` is done. The lane makes 0 calls for it.
   - A closed ticket gets `skipped-closed`. An open PR whose head branch names the key (`TK-16` in `ticket/TK-16-r2`, not in `ticket/TK-160`) gets `skipped-open-pr`.
   - Else the lane claims the row (`job_ledger_claim`, the compare-and-set) before the spend.
     It writes `released` on the `abandoned` row when that row does not already read `released`, an empty row too.
     Then it calls `bin/queue-line-put.sh`. The row reads `queued` with `released_at=<iso>` only after the put returned 0.
   - A failed put leaves the row `claimed` and writes one alert. The claim is taken again after `IDENTITY_RELEASE_CLAIM_STALE_S` (default 3600 s).
   - `queued` is terminal. A ticket abandoned again later is not released again.
2. Probe phase, for rows with probe=1 (TK-16 only). The key is `"<project> <KEY> probe"`.
   - The lane finds the newest PR whose head branch names the key and that was created after the release.
   - It reads that head's check-runs and commit statuses and builds one line:
     `<KEY> PR #<n> head <sha12>: Vercel=<state> E2E=<name>:<conclusion>`.
   - Vercel `success` and a completed E2E check: the line goes on the PR, then on cromford #`<N>`. The probe row reads `posted`.
   - Vercel `failure` or `error`: the same line with `FAIL: ` in front, and one alert.
   - Otherwise the lane waits. After `IDENTITY_RELEASE_PROBE_DEADLINE_H` hours (default 72) it writes one alert and the probe row reads `overdue`.
   - Each post first looks for the marker `<!-- bh-10980-probe <KEY> -->` on its destination, so a lost ledger write does not make a second post.

After every row is terminal, a tick reads 5 ledger rows and does nothing else.
Every path exits 0. `bin/identity-release.sh --dry-run` does the reads, prints
one plan line per row and writes nothing.

## Off switch

`bin/harness-ctl.sh off identity-release` (the flag `flags/lane-off-identity-release`).

## Add a list

Add a new file `catalog/identity-release.d/bh-<N>.tsv`. `<N>` is the
cromford issue that gets the probe line. Write one tab-separated row per
ticket: `project KEY ticket-id size kind probe`. The project must be a
fleet.conf row on box `small`, because the lane runs only there. Lines that
start with `#` are comments.

## Live check

On box `small`: `tail logs/identity-release.log` shows one `queued` line per
ticket after the first tick. `jobs-client.sh ledger-get abandoned "project-14 TK-16"`
prints `released`.

## Log

The lane writes its log lines through the fleet-standard `log` in
`bin/lib/std/log.sh` (`<ISO time> identity-release <msg>`). It defines no
`STAMP`, `log`, `say` or `die` of its own (the estate-limits `helper-def`
rule refused that in the r2 build). If the lib does not load, the lane exits 0
and writes nothing.
