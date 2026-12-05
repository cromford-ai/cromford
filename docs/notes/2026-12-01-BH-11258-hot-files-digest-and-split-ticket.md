# BH-11258 (BH-9925 slice C1): hot files in the digest, the split ticket, the ticket column

Doc: CONFLICT_HOTSPOTS

Slice C1 of BH-9925. C0 (BH-9925, PR #11195) measured and stored the hot-files list and showed it on the console. No reader used the list after that. The daily digest named no hot file, no lane filed a ticket for a file that stayed hot, and the console list had no ticket column.

## What changed

- `GET /api/hot-files/digest?top=N` is new (`worker/jobs/src/routes/hot-files-digest.js`, bearer only, read only). It returns every project's run and its top N rows in one answer, with the open split ticket of each row. Three reads run in parallel. `top` is capped by the existing row `lane.hot-files-fleet.hot_files_list_max`.
- `GET /api/hot-files` adds `ticket: {id, key, url, status}` or `null` to each row. A fourth parallel read takes the project's `hot_file_ticket` ledger rows by a key range on the primary key. A url that does not start with `https://` is dropped.
- The console HOT FILES table on `/p/<project>` has a sixth, sortable column TICKET. The ticket key links to the ticket. A closed ticket shows `(closed)`.
- `bin/lib/daily-digest-hot-files.sh` renders a "Hot files" section. `bin/daily-digest.sh` appends it after the table report section, before the cut. Knob `DAILY_DIGEST_HOT_FILES_TOP` (default 3, 0 = off). A 404 adds no section. Any other read failure is the one line `Hot files: n/a (read failed, http=<code>)`, never a 0.
- `bin/hot-files-split-ticket.sh`, lane `hot-files-split-ticket`, runs daily at 05:11Z on every project box, 30 minutes after the measure. It reads the stored list, never the measurer's output. A `file` row on the list for `HOT_FILES_SPLIT_STREAK_DAYS` days (default 3) gets one ticket `Split or generate <path> [hot-<12 hex>]` on the project's own tracker, through `bin/lib/tracker.sh`. The body comes from `catalog/ticket-templates/hot-file-split-ticket.md`: the measured numbers, the HOT FILES rule lines and the checks (the schema checks for a `.prisma` or `schema.sql` path). At most `HOT_FILES_SPLIT_MAX_PER_RUN` (default 1) tickets per project per run; the rest are `deferred`.
- No new table. The once-memory is the shared once-ledger `ledgers`, kind `hot_file_ticket`, key `<project> <path>`.

## Dedup order

Before any create, the lane checks, in this order:

1. The ledger row. A read failure is `failed`: the lane never files on an unknown.
2. For an `open` row, the tracker's own state of that ticket. Open is `linked` and writes nothing. Closed sets the row `closed`.
3. A closed row files again only for a new streak (`first_seen_day` after the old `filed_at` day). Else `closed-same-streak`.
4. A title search for the marker `hot-<12 hex>`. An open hit is `reused`.
5. A title search for the path. An open `Split <path>` or `Split or generate <path>` ticket (for example the conflict lane's ticket) is `reused`. A partial path match does not count.

A `reused` ticket writes the ledger row `open`. If the ledger write after a create fails, the ticket's marker stops a second create on the next run.

## Not in this slice

The weekly table report (C2, BH-11259), the CLAUDE.md sections and schema-split tickets in other repos (C3, BH-11260), the pool stand-down list (C4, BH-11261). `bin/hotspot-split-ticket.sh` does not change.

Tests: `tests/hot-files-split-ticket.bh-11258-test.sh`, `tests/daily-digest-hot-files.bh-11258-test.sh`, `worker/jobs/test/hot-files-digest.bh-11258.test.js`, `console-ui/tests/hot-files-ticket.bh-11258.test.js`.
