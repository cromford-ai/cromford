# BH-9020: warn once per box when the box gh login dies and the App token works

Doc: OPERATING

## What happened

On bh-hub-2, 2026-11-03, the box `gh` login (keyring) answered HTTP 401 for
about 16 hours. Every triage tick still minted a GitHub App installation token,
so the shards kept working. Nothing said that the box login was dead.

Fix items 1 and 2 of the ticket were already on main: `bin/run-triage.sh`
exports the App token to its shards (`# >>> triage github auth` block), and
BH-9354 puts `bin/gh-session/gh` first on PATH so a shard re-mints and falls
back on a 401. This change adds item 3 only: detect and alert.

## The probe

`triage_gh_box_login_probe <project> <log>` in `bin/lib/triage-gh-token.sh`.
`bin/run-triage.sh` calls it once per tick, directly after
`# <<< triage github auth` and before `triage_gh_session_arm`.

1. It runs only when the tick holds an App token (`GH_TOKEN=ghs_*`), and at
   most once per `TRIAGE_GH_HEALTH_INTERVAL_S` per box (stamp
   `state/gh-box-login.checked`, touched before the gh call).
2. It reads `gh auth status --hostname github.com --active --json hosts` with
   `GH_TOKEN` and `GITHUB_TOKEN` unset. With `GH_TOKEN` set, gh reports on
   `GH_TOKEN` and not on the stored login.
3. gh runs through `env` and `timeout`, so a `gh()` shell function is skipped.
   `$HARNESS/bin/gh-session` is taken off PATH, so the BH-9354 wrapper is
   skipped.

| `gh auth status` answer | class |
|---|---|
| no github.com entry | absent (an App-default box; `bin/ensure-box-gh-app-default.sh` logs out on purpose) |
| active account `state=success` | ok |
| active account `state=error`, error has `HTTP 401`, and `gh api rate_limit` on the App token exits 0 | dead |
| anything else: network fault, a GH_TOKEN-shaped 401, rc not 0, not JSON, App token also fails | inconclusive |

## What it writes

- dead: one `WARN triage github auth: box gh login rejected (HTTP 401) while
  the App token works; shards run on GH_TOKEN` line in `logs/<project>.log`.
  The first dead probe creates `state/gh-box-login.down` with noclobber. Only
  that writer sends `bin/alert-line.sh --severity warn --id gh-box-login-<host>`.
  All projects on one box share the marker, so the box sends one alert.
- While the marker exists, each tick writes the WARN line, also inside the
  interval.
- ok or absent with the marker: the probe claims the marker with `mv`, writes
  `INFO triage github auth: box gh login recovered (ok|no login)` and sends one
  `--severity resolved` line with the same id.
- inconclusive: one `INFO triage github auth: box login probe inconclusive`
  line. The marker does not change.

The probe never logs gh output or a token. It never runs `gh auth login`,
`logout` or `refresh`. It always returns 0.

## Knobs

| env | settings row | default | meaning |
|---|---|---|---|
| `TRIAGE_GH_HEALTH_TIMEOUT_S` | `lane.run-triage.triage_gh_health_timeout_s` | 10 | seconds per gh call; 0 turns the probe off; held to 60 |
| `TRIAGE_GH_HEALTH_INTERVAL_S` | `lane.run-triage.triage_gh_health_interval_s` | 600 | least seconds between two probes on one box; held to 60..86400 |

## How to clear the alert

1. Run `gh auth login` on the box, or run `bin/ensure-box-gh-app-default.sh`
   to log the box login out (App-default box).
2. The next probe after the interval sees ok or no login and sends the resolved
   line.

Test: `tests/triage-gh-box-login.bh-9020-test.sh`.
