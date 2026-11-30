# 2026-11-28 — BH-10460: the gh shim cache trusts the prr-sweep stamp

Doc: GH-REST

Supersedes the gh-cache-sweep lane of BH-9453 (docs/notes/2026-11-12-BH-9453-gh-cache-sweep.md): that lane is removed.

## What changed

- `ghc_sweep_covers` (`bin/lib/gh-cache-sweep.sh`) no longer reads the
  `state/gh-cache-sweep/<repo>.stamp` that the gh-cache-sweep lane wrote. It
  reads the files that `bin/prr-sweep.sh` (BH-9939) and the wake mirror
  (`bin/lib/pr-snapshot-wakes.sh`) already keep on the hub. It makes 0 network
  calls and writes no file.
- The gh-cache-sweep lane is removed: `bin/gh-cache-sweep.sh`,
  `cron/lanes/713-gh-cache-sweep.cron`, `catalog/lanes.d/gh-cache-sweep.json`,
  its 5 knobs (`GH_CACHE_SWEEP`, `GH_CACHE_SWEEP_PERIOD_S`,
  `GH_CACHE_SWEEP_OVERLAP_S`, `GH_CACHE_SWEEP_MAX_PAGES`,
  `GH_CACHE_SWEEP_TRUST_PERIODS`) and its state-path class. The lane shipped
  off. When on, it made a second open-PR list per repo every 15 minutes.
  prr-sweep already makes that list one time an hour.
- `ghc_knobs` (`bin/lib/gh-cache.sh`) also resolves `PR_RECORD_LIST_MAX_AGE_S`
  (row `lib.pr-record.pr_record_list_max_age_s`, default 3900) and writes it as
  the 5th field of `state/gh-cache/.knobs`
  (`ttl grace at event_max list_max_age`). The new `ghc_list_max_age` reads it.
  That value is the trust window of the prr-sweep stamp.

## The cover rule

`ghc_main` asks the seam only for an entry past the TTL, after a healthy wake
sync. The seam answers rc 0 (serve from the cache, 0 calls) only when all hold:

1. The tag is `<repo>~n-<N>` or `<repo>~r`. A `s-<sha12>` entry is never covered.
2. The request is not the bare PR read `repos/<o>/<r>/pulls/<N>`. It keeps its
   `GH_CACHE_EVENT_MAX_S` bound (BH-9453 lead review).
3. The trust window W (`ghc_list_max_age`) is above 0.
4. `state/prr-sweep/sweeps.tsv` has a complete sweep of the repo that started
   after the fetch (S1), and `now - S1 < W`.
5. `state/prr-sweep/fixes.tsv` has no fix row for the PR (any PR, for a list)
   at or after S0, the start of the last complete sweep at or before the fetch.
   A sweep that ran across the fetch writes its rows with its start time, so
   this floor catches a fix that the next clean sweep would otherwise hide.
6. Exactly one wake mirror dir of the repo (any case) is complete, fresh, has
   no gap since the fetch, was read after the fetch inside W, and holds no wake
   for the PR (any PR, for a list) in a minute bucket that ends after the fetch.
7. A list entry was fetched after the last list drop (`.rdrop.<repo>`,
   `.rdrop._all`).

Any other case, a missing or unreadable file included, is a live read.

## To tighten the missed-webhook bound

The bound is the prr-sweep interval (60 minutes by default). To tighten it
from 60 to 15 minutes, set the row lane.prr-sweep.prr_sweep_interval_min and
keep PR_RECORD_LIST_MAX_AGE_S at the interval plus PRR_SWEEP_LIST_SLACK_S;
never add a second list.

## Residuals

- prr-sweep does not compare comments or reviews. A lost comment or review
  webhook is not seen by any backstop. The wake mirror's 3-day row horizon is
  the outer bound of a covered entry's age.
- A fix row lost to the 10 s ledger lock timeout in `ledger_add` lets the next
  clean sweep vouch for a stale entry.
- Settings rows `lane.gh-cache-sweep.*` in D1, if any, stay and are read by
  nothing.
- On every box but the hub there is no `sweeps.tsv`, so nothing is covered.
  That is the same as main, where the gh-cache-sweep lane was off.

## Verify

`HARNESS_TEST_SANDBOX=1 bash tests/gh-cache-prr-stamp.bh-10460-test.sh`. On the
hub after deploy: `bin/gh-ledger-report.sh --last 1h --top 30` shows
`pulls/N/files` and `repos/<o>/<r>/pulls` rows served `cache` past the TTL, and
`crontab -l | grep -c gh-cache-sweep` prints 0.
