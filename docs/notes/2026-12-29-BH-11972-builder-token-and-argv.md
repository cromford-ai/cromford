# BH-11972: a builder gets a one-project token, listed names and no PAT

Doc: docs/BUILD-CONCURRENCY.md, docs/OPERATOR-SETUP.md, docs/RUN-BUILD-GRAPH.md, docs/DB-COORDINATION-SPEC.md (updated here)

## Cause

A builder runs repository code. `bin/fly-envbundle.sh` gave each one the fleet
bearer (`HARNESS_SECRET`), the box's PAT and the whole `<project>.env`,
`MIGRATION_TOKEN` included (F17, F112, F231). Several scripts also put a
migration, board, Telegram or Claude token on a command line, where `ps` shows
it to each user of the machine.

## Change

- **Token.** `bin/lib/builder-token.sh` mints an `hmt1.` token for one project
  and key, probes the jobs worker with it, and writes it as `HARNESS_SECRET`.
  Pool push, pool pull, dispatch, rollout and docker all use it. `CONSOLE_URL`
  is the relay of the jobs worker.
- **No fallback.** With no accepted token, or no App token with an expiry, no
  machine starts. The job stays queued, no spawn slot is spent, and one alert
  goes out per project, kind and UTC day. There is no kill switch.
- **Rotation.** The pool tick and the docker host refuse a person's token too.
  A failed mint can give the PAT beside the later expiry of a cached row, so the
  expiry test alone was not enough. The build keeps the token it has.
- **Names.** `bin/lib/envbundle-allow.sh` ships listed project names only. A
  value must be one shell word. One stderr line gives the dropped names.
- **App secrets.** The secrets sync and the pull sweep unset the old
  `HBUNDLE_G_HARNESS_SECRET`.
- **argv.** Migration, board and Telegram calls use `bin/lib/curl-auth.sh`. The
  Tailscale key goes to flyctl on stdin. `orc_claude` exports the Claude token.
- **Ceiling.** `bin/curl-bearer-argv-lint.sh --all .` compares each file with
  its row in `catalog/curl-bearer-argv.d/`. Lower a row when a site goes.
- **Board adapter.** The token goes on stdin only. The host is resolved once,
  private addresses are refused, and curl is pinned to the checked addresses.
- **Orchestrator.** The survival lane has a private directory. PR titles are
  inside the untrusted-input fence.

## Different from the ticket

- `TRK_ERR` is `board-call-failed rc=<n>`, and an HTTP error adds
  ` http=<ddd>`. curl answers rc 22 for each HTTP error, so the bare word would
  make a deleted ticket look like an outage in `bin/lib/pool-ticket-live.sh`.
- The TTL knob has the bounds 0 and 86401, not 1 and 86400. `lane_knob` clamps
  to the bounds, so a row of 0 would give a token of 1 second.

## What an operator will notice

- `flags/gh-app-tokens-off` now stops the pool too: a builder never gets a PAT.
- A tracker key (Jira, Linear) or another unlisted name does not reach a
  builder. Read the dropped-names line of `bin/fly-envbundle.sh`.
- One warn alert a day names a project that uses the shared model key.
- A machine that lives longer than its token (12 h) loses its jobs-worker calls.

## Deploy order

1. Deploy the jobs worker with the two new policy rows (`POST
   /api/jobs/:id/transcript`, `GET /api/metrics/cost-rows`). `mt_ready` probes
   only `/self`, so it does not see that the rows are old.
2. Run `bin/fly-pool-secrets-sync.sh` for each pool app.
3. Machines that already run keep the old bearer until they end. Rotate
   `HARNESS_SECRET` after the last one ends.

## Test fixtures

A suite that spawns a pool machine calls `tests/lib/pool-creds.bh-11972.sh`. A
suite with a fake board host calls `tests/lib/board-net.bh-11972.sh`, because CI
runs the loop with no `HARNESS_TEST_SANDBOX` and an unknown host is refused.
