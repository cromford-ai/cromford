# BH-9448: critical pages wait out a grace window, repeat at most once a day, and batch while the monitor is off
Doc: docs/MERGE-CONDUCTOR.md, docs/ALERTS-STATE-MACHINE.md

## Problem

The monitor is off, so every `bin/lane-alert.sh --critical` line was its own
Telegram DM. On 2026-11-10 that was 9 critical DMs in 6 hours. Three kinds
asked for nothing: a `hotfix-migration-hold` page at minute 0 that cleared by
itself, a `review-block` page for a PR the blocked-resolver owns, and three
cards in one minute as three DMs.

## What changed

Conductor (`bin/lib/mc/log.sh`, `mc_budget_check`):

- The grace table. Settings row `mc.page_grace` (JSON
  `{"<reason prefix>":{"grace_s":N,"owner":"<lane>"}}`), then env
  `MC_PAGE_GRACE_JSON`, then the same table in code: `provenance` 3600 s,
  `hotfix-migration-hold` 3600 s, `review-block` 86400 s,
  `head-not-reapproved` 3600 s. The longest key that is a prefix of the
  BLOCKED_HUMAN reason wins. Inside the window the row logs
  `<key> <n>m in BLOCKED_HUMAN (<prefix>) — auto-resolving, not paged (owner <lane>): …`
  once per hold and sends nothing. `grace_s` 0 pages at once. A non-numeric
  `grace_s` ignores that key. An unparseable row is one conductor log line,
  then the env value or the code table. `provenance` keeps its other
  conditions (`mc_prov_autoresolving`: actions armed, the re-review not failed
  or stale); `MC_PROV_AUTO_SECS` is now only the code table's value for it.
- A `review-block` page carries `resolver: <n> fix rounds, <m> rebuilds, last:
  <action> <outcome|open> <at>`, or `resolver: no rung recorded for this PR`.
  The resolver saves a ticket-bound PR's record under its cap key
  (`<project>/<project>-<TKEY>.json`, `br_cap_key`), so `mc_resolver_summary`
  tries four local sources in order: `*/<rkey>.json`; the `.tkey` cache
  `*/<rkey>.tkey`; the ticket key in the build record that opened the PR
  (`ticket-meta.json`); any record whose `rung_pr` is the PR's url.
- Since BH-9260 (merged 2026-11-23, after this branch was cut)
  `mc_resolver_owns` answers `review-block*`, and that check runs before the
  grace table. So a `review-block` row is handed to `bin/blocked-resolver.sh`
  and the conductor does not page it, inside or past 24 h; the same was
  already true of `head-not-reapproved`. Both grace rows stay seeded and are
  not reached while the resolver owns the reason. Every other reason in the
  table pages when the window runs out and the row still holds.
- The repeat cap. A critical page for the same PR, state and reason word (the
  reason up to the first space, `:` or `(`) is sent at most once per
  `mc.page_repeat_h` hours (row, env `MC_PAGE_REPEAT_H`, fallback 24). The
  suppressed page logs `repeat page suppressed (last page <h>h ago, cap <n>h)`
  and spends its mark. Ledger: `state/mc-page-repeat/<id>` (box-local,
  `catalog/state-paths.d/9448-mc-page-repeat.json`), one
  line `<state>\t<word>\t<epoch>`, written after the send; files older than 7
  caps are removed. BH-3630 claimed parks keep their own ledger and are not
  capped.

Lane alerts (`bin/lane-alert.sh`, `bin/lib/critical-batch.sh`,
`bin/alert-critical-flush.sh`):

- With `--critical` and the monitor off, the DM goes to
  `state/critical-spool/pending/<id>.json`. It leaves when the oldest line is
  `alert.critical_batch_s` old (row, env `ALERT_CRITICAL_BATCH_S`, fallback
  300; 0 = inline, the old behaviour). The flush runs inline after each spooled
  line and every minute from the new `alert-critical-flush` lane on every box.
- One line: today's text. Two or more: one message, first line
  `N items need you`, then per item `[lane] <first 160 chars>` and a line with
  its first https link and its answer line (`RECOMMEND`/`Reply`/`Answer`).
  When the full texts fit in `alert.telegram_max_chars` (row, fallback 3800)
  they follow in the same message. When they do not, the item lines go alone
  as the one message. Only a digest that is itself over the limit is followed
  by each full text as its own message.
- `alert.critical_immediate` (JSON array of bash globs on `<lane>/<alert-id>`;
  env `ALERT_CRITICAL_IMMEDIATE`; fallback
  `["hub-lease/*","pipeline-health/hubsyncstall*","main-red/*","*spend*","*secret*","*leak*"]`)
  sends at once, as before.
- A killed tick: an `inflight/` line with no `sent/<id>@<at>` marker is sent on
  the next run; a line with a marker is never sent again. A failed curl is one
  ALERTS.log line `--critical DM FAILED (curl)` and the marker is written (no
  retry every minute).
- `alert.telegram_timeout_s` (fallback 20) is the curl `--max-time` of a batch
  send.

Seeds: `worker/jobs/schema.d/202612101720-bh-9448-critical-page-settings.sql`.
`bin/lib/page-critical.sh` (the spend breakers) is not changed and stays
immediate.

Tests: `tests/mc-page-grace.bh-9448-test.sh`,
`tests/lane-alert-critical-batch.bh-9448-test.sh`.
