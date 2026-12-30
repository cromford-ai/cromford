# BH-11974: the jobs worker knows who is calling

Doc: AUTH

## Before

Every machine sent the same `HARNESS_SECRET`. The worker knew that a caller was
one of ours, and nothing more. A build machine could queue a command on any box
(F2), and one box could answer another box's command (F57).

## Now

- The hub mints a signed token with `POST /api/caller/tokens`. The token names a
  kind, a name and the projects. `GET /api/caller/whoami` reads it back.
- Each route fragment has one `#@ <METHOD> <path> => <callers>` line per route.
  A route with no line does not build. The families in
  `worker/jobs/test/route-callers-pending.d/` run as before until their slice.
- Of the caller tokens, only the hub's queues a box console command. A box token reads, claims and
  answers only its own box's rows.
- `bin/lib/jobs/req.sh` sends the hub's token from `state/caller-token` when
  `ENVELOPE_HUB_TOKEN` is set. Without it, or while the mint fails, the call
  sends `HARNESS_SECRET`.
- The console sends the Access-verified person on every coord write.

The rule format is in `worker/jobs/README.md`, "Who may call a route".

## Not closed yet

The old bearer still passes every rule with no `!`. It can still queue, claim and
answer a box console command. BH-11978 ends that.

The create row was planned as `!hub`. On 2026-12-29 the hub had no
`ENVELOPE_HUB_TOKEN`, so it could not mint a token, and `!` would refuse every
forwarded console command. The `!` goes on after the hub has the token.

## Settings

`caller_auth.ttl_h.<kind>`: hours a token lives, 1 to 8760. A change applies to
the next mint. `CALLER_TOKEN_RETRY_S` (env, 60) is the wait after a failed mint.

## If the hub cannot queue a console command

`queue` answers 403 `caller_not_allowed`: the call sent a caller token that is not a
hub token. The old bearer is not the cause today, because it gets 201.

1. Look for `HARNESS_CALLER_TOKEN` in the environment of the call. If a lane set it, that
   lane acts as a box or a builder, and it must not queue console commands.
2. If it is not set, delete `state/caller-token` and `state/caller-token.wait` and call
   again. The hub then mints a new token, or sends the old bearer when it cannot.

After BH-11978 adds the `!`, the old bearer gets this 403 too. Then:

1. On the hub, run `GET /api/secrets/envelope/pending` with the hub token.
2. If it answers 403 or 503, set the same `ENVELOPE_HUB_TOKEN` on the hub and on
   the worker (`docs/KEY-ROTATION.md`).
3. If it answers 200, delete `state/caller-token.wait` and call again.
