# BH-11150: the ledger probe reads /ledger with a read-only token

Doc: MERGE-CONDUCTOR, OPERATING

## What changed

The merge conductor probe (`mmh_probe`, `bin/lib/migration-hold.sh`) and the
data-lane probe (`dlp_probe`, `bin/lib/data-lane-pending.sh`) pick their host,
token and route with one resolver, `mmh_ledger_resolve` in
`bin/lib/migration-hold.sh`. The order:

1. `<env dir>/<project>.env` has `MIGRATION_LEDGER_READ_TOKEN=<non-empty>`:
   GET `<base>/api/internal/migrations/ledger` with that token.
   `MIGRATION_TOKEN` is not read and not sent.
2. Else the process env has `MIGRATION_LEDGER_READ_TOKEN_<P>` (the Fly
   lane-run secret): GET `/ledger` with it.
3. Else `<env dir>/<project>.env` has `MIGRATION_TOKEN`: GET
   `/api/internal/migrations/status`, as before this change.
4. Else the probe is not configured. It sends no request, and the hold line
   says `... is not set in the env this lane reads (<env file>; process env <VAR>)`.

The base is `DATA_LANE_APP_BASE` in `<project>.env`, else the process env
`DATA_LANE_APP_BASE_<P>`. `<P>` is the project name in upper case, with `.`
and `-` as `_` (`project-6-os` -> `PROJECT_6_OS`). The process env is never
read for `MIGRATION_TOKEN`. A 401 or 403 now says
`the token was refused (HTTP 401, <token variable> from <source>)`.

The Fly secret list is `mmh_ledger_stage_lines <project> <env dir>`. It prints
exactly two lines, `DATA_LANE_APP_BASE_<P>=...` and
`MIGRATION_LEDGER_READ_TOKEN_<P>=...`, from the hub env file. It never prints
`MIGRATION_TOKEN`. It exits 2 with no output when either value is missing.

Projects with no `MIGRATION_LEDGER_READ_TOKEN` keep the `/status` request.
The apply path (`bin/migration-lane.sh`, `bin/apply-migrations.sh`) is not
changed and keeps `MIGRATION_TOKEN`.

## Operator steps (go-live, project-6-os)

1. Set the read token on the app (Vercel) if it is not set. project-6 #4028
   serves `/api/internal/migrations/ledger`.
2. On the hub, add one line to `/etc/harness/env/project-6-os.env`:
   `MIGRATION_LEDGER_READ_TOKEN=<the read token>`. Keep `DATA_LANE_APP_BASE`.
3. Read the lane-run app name of the merge-conductor placement
   (`lane_placement.merge-conductor.*`). Then stage and deploy the secrets
   from the repo root on the hub:

   ```bash
   bash -c '. bin/lib/migration-hold.sh && mmh_ledger_stage_lines project-6-os /etc/harness/env' \
     | flyctl secrets import --stage -a <lane-run app of the merge-conductor placement>
   flyctl secrets deploy -a <lane-run app of the merge-conductor placement>
   ```

   The values go through stdin only, never argv.
4. Check after the deploy: a project-6-os PR whose migration file is in
   `schema_migration` at the head checksum leaves `HELD_MIGRATION` on the next
   conductor tick, with no hand-added label.

## Tests

`tests/migration-ledger-read.bh-11150-test.sh` (R1-R12 the resolver order,
M1-M6 `mmh_probe`, D0-D5 `dlp_probe`, S1-S3 the stage lines, X1 no write
verb, V1 no network).
