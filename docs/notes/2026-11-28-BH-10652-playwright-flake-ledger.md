# BH-10652: Playwright test-level flake ledger and quarantine

Doc: FLAKY-TESTS

## What changed

- New lib `bin/lib/flaky-e2e.sh`. `bin/flaky-detect.sh` calls `fe_detect` before its early exits; `bin/flaky-tier.sh` calls `fe_tier_all` as step 8, after the `CI_QUARANTINE` projection.
- `ci_flakes` gets Playwright rows: workflow `playwright:<spec file>`, test `pw:<test id>`, kind `flake`. The spec file is in the workflow column because the table has no file column and the protected check needs it.
- `flaky_quarantine` gets rows with test `pw:<test id>`, actor `flaky-e2e`, reason `auto (flaky-e2e): <n> flaky shas since <day>; file <spec>; ticket board:<id> <KEY>`.
- The repo variable named by `flaky_e2e.<project>.variable` holds the active ids as a JSON array.
- Ledger kind `e2e_prodqa`, key `<owner/repo> <sha256(page)[:16]>`, detail `{"g":n,"id":"<board id>","key":"<KEY>","page":"<spec>"}`.
- `bin/lib/tracker/board.sh`: two optional context variables. `TRK_BOARD_ORIGIN` sends `X-Origin` on a POST; `TRK_CREATE_IDEM` replaces the content idempotency key on a create. Both are empty for every other caller, so their requests do not change.
- `bin/pipeline-health.sh` (7d flake rate) and `flaky_known_set` (`bin/lib/flaky.sh`) skip the new rows.
- Settings rows (`worker/jobs/schema.d/202611291512-bh-10652-flaky-e2e-settings.sql`): `flaky_e2e.projects=project-3` and the project-3 paths. Knobs: `E2E_FLAKE_SHAS` 3, `E2E_QUARANTINE_MAX` 5 (0 = kill switch), `E2E_FLAKE_WINDOW_DAYS` 7, `E2E_PRODQA_MAX_NEW` 5 on flaky-tier; `E2E_FLAKE_MAX_RUNS` 400, `E2E_FLAKE_MAX_COMPARES` 50 on flaky-detect.
- State: `state/flaky-e2e/<project>.seen` and `.partial`, class `cache` (`catalog/state-paths.d/10652-flaky-e2e.json`).

## Why

On project-3, 399 of 2,463 E2E runs failed in the week to 2026-11-28 and 158 of 354 queued PRs needed a recheck. The ledger kept only a workflow-level row, so no single test could be quarantined.

## Dedup

The board contract says no board honours `Idempotency-Key` yet. So the ticket title carries `[<key>]`, and the filer searches the board for that key before a create. A row write that fails after a create reuses the same ticket on the next tick.

## Assumptions

The `record.json` shape is not readable from the hub. The parser takes `.tests`, `.results` or an array root, an id from `.id`, `.testId` or `<file> > <title>`, and a status or per-attempt statuses. A Production QA page is a failed spec file of the newest completed QA run on main.

## Tests

`tests/flaky-e2e-ledger.bh-10652-test.sh` runs the real `bin/flaky-detect.sh` and `bin/flaky-tier.sh` against fake gh, board and worker seams.
