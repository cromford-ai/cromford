# BH-11971: secrets reach curl on a file descriptor, and a one-project machine token

Doc: none — a machine credential of the jobs worker; no current doc covers it

## Cause

`ps` shows every process's argv to every user of a machine. `bin/beat.sh`,
`cmd_status` and 25 call sites in 16 more scripts gave curl
`-H "Authorization: Bearer $HARNESS_SECRET"` as an argument (F261, F108).
That one bearer opens the rows of every project, and each pool machine holds
it (F17).

## Change

- `bin/lib/curl-auth.sh`: `curl_auth <token> <curl args>` gives the header on
  fd 9. `curl_secret_url <url> <curl args>` does the same for a URL that is a
  secret. An empty token, or one with CR or LF, is rc 2 and no call. With no
  lib on the box a script takes its failed-request path. There is no argv form.
- `hmt1.<claims>.<signature>`: a token for one project, one key and one role
  (`build` or `lane`), with a life of 24 h at most. The HMAC key is derived from
  `HARNESS_SECRET`, so a rotation of the bearer voids every token.
- `worker/jobs/src/lib/machine-token-policy.js`: default deny. A route with no
  row is 403 and one log line with the method, the route pattern and the
  project. The fleet bearer and the QA token work as before.
- `GET /api/machine-token/self` and the relay
  `POST /api/machine-token/console/api/beat`.
- `bin/lib/machine-token.sh`: `mt_mint` and `mt_ready`. Nothing calls them yet.
  #11972 adds the callers.

## Tighter than the plan

The handlers accept more than the plan's table assumed. These binds are closer:

1. Lead-review `heartbeat`, `release` and `result` need a valid participant
   token of the participant on the row. The routes check only `job_id`, and the
   GET answers that. `claim` needs the participant header.
2. `POST /api/lead-reviews/start` is refused. It takes a review as a trusted box.
3. An id in a body (`jobs`, `alerts/note`, `call-guard/claim`, the ledger's
   `job_id`) must be new or already the project's.
4. `fix-rounds?box=` is refused. `merge-queue` with a `repo` must name the
   project's repo. `pr-state-events` refuses the lead verdict fields.
5. A `pr_url` artifact must name the project's repo. A verdict read uses it.
6. `hub-probe` takes the 4 probes that the builder uses, and an
   `app-status-write` only on the project's repo.
7. Ledger keys start with `<p>/`, `<p>#` or `<p>` and a space.
8. Rows that the plan did not have: GET `route-shadow/bounce`, GET
   `pr-state/needs-review`, POST `wakes/lane` (`POST wakes` has no route).

## For #11972

- `worker/jobs/test/fixtures/machine-token-refused.bh-11951.txt` lists each
  builder call that is refused, with the reason. Test P16 fails on a new
  builder call that has no row and no line there. `BH-11972` marks the calls to
  decide.
- The tailscale-failure beat names no project, so the relay refuses it.
- A ledger key that is a bare PR URL is refused.
- The suite ledger refuses a machine token, so suite reuse is off with only one.
- Use a life under 86400 s. A machine whose clock is ahead of the worker mints a
  token that is over the limit.
- Cost rows are keyed by `(box, row_hash)`. The upsert does not check the
  project of the row it replaces.

## Test fixtures

32 suites and `tests/lib/ph-sections-fixture.sh` link or copy a converted
script into a scratch tree, so the tree now needs `bin/lib/curl-auth.sh`. A new
fixture gets it with `scratch_install_closure`. A script without the lib sends
nothing, and `beat.sh` then looks like a beat that was not delivered.

## Findings

- F261: fixed for these 27 call sites. Open for the later slices.
- F108: the argv part is fixed. The namespace part is open (#11949).
- F17: open until #11972 takes the fleet bearer off the pool machines.

## After the deploy

`CONSOLE_URL` is a var of the jobs worker (`worker/jobs/wrangler.jsonc`). No
other environment needs it. `global_fetch_strictly_public` is set because two
workers on one workers.dev zone cannot fetch each other without it. That is not
tested live. Probe with a minted token: `/self` answers 200, another project's
queue answers 403, and one beat through the relay answers 2xx.
