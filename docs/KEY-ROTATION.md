# Key rotation: per-project Sentry and PostHog keys

This doc lists the app-signal keys a fleet project owns, where each key lives,
and how to rotate it. The readers are `bin/sentry-lookup.sh`,
`bin/posthog-lookup.sh` and the `sentry-triage` lane (BH-9799). The row that
names each key is `catalog/signal-sources.d/<project>.json`. The row holds env
names only, never a value.

The home of these keys is the D1 signal-key store (BH-9800). Each reader reads
the store first (`bin/lib/signal-keys.sh`, BH-9840) and uses the env lines as
the fallback: when the store has no row for the project and kind, refuses the
read, or cannot be reached. The store is read only for a project that has a
registry row of that kind.

## Harness vendor keys (one per project)

| Name | Secret | What it is |
|---|---|---|
| `DEEPGRAM_API_KEY` | yes | Deepgram key for ticket video transcripts (`bin/lib/video-context.sh`, BH-8844). Home: `env/<project>.env` on the hub. A harness key, never an app's key. No key = the local transcriber |

## project-6-os

Rotate by **2027-02-15**.

| Name | Secret | What it is |
|---|---|---|
| `SENTRY_MK_API_TOKEN` | yes | Sentry token for org `project-6-llc` (read scopes plus `event:write`, no admin) |
| `POSTHOG_MK_PERSONAL_API_KEY` | yes | PostHog personal key, scoped to project `598179` (read scopes plus annotation write) |
| `SENTRY_MK_ORG` | no | `project-6-llc` (the registry row holds the same value) |
| `SENTRY_MK_PROJECT` | no | `project-6-os` (the registry row holds the same value) |
| `POSTHOG_MK_HOST` | no | `https://us.posthog.com` (the registry row holds the same value) |
| `POSTHOG_MK_PROJECT_ID` | no | `598179` (the registry row holds the same value) |

Homes, in the order the readers use them:

1. The D1 signal-key store (the home; read first). Set or replace a key on the
   console: SETTINGS → project-6-os → Signals (`/settings/p/project-6-os/signals`).
   The hub reads it with `ENVELOPE_HUB_TOKEN`. The first copy from the env files
   is `/root/harness/bin/signal-keys-migrate.sh` on the hub (one time, see below).
2. The hub: `env/project-6-os.env` (the fallback). The `sentry-triage` lane runs
   on the hub and reads `SENTRY_MK_API_TOKEN` from the environment or from this
   file when the store gives no key.
3. `box-project-6-os-1`: `env/project-6-os.env` (the fallback; the keys were
   first tested there with HTTP 200).

The PostHog project `598179` also holds project-5 events. The registry row adds
the filter `properties.app = 'project-6'` to the canned reports.

## One-time copy into the store

Do this one time on the hub, after the BH-9840 merge:

1. Run `/root/harness/bin/signal-keys-migrate.sh` (the project default is `project-6-os`).
   It reads `SENTRY_MK_API_TOKEN` and `POSTHOG_MK_PERSONAL_API_KEY` from the
   environment or `env/project-6-os.env`, and the org, project, host and project
   id from the registry row. The value goes on a pipe, never on the command line.
2. Expect two lines: `stored project-6-os sentry key_id=<n> (value not shown)` and
   the same for `posthog`. Exit 0.
3. A kind that is already in the store is skipped (`skip <kind>: already in the
   store ...`), so a second run never writes an old env key over a key rotated on
   the console. `--force` replaces it.
4. On the Signals page, press Test on both cards.

Exit codes: 0 every kind is stored or already in the store; 1 a kind was
skipped, refused, or the store list could not be read; 2 usage; 3
`not-configured: <NAME>` (`JOBS_URL`, `HARNESS_SECRET` or
`WEB_VAULT_ADMIN_TOKEN`), no request sent.

## How to rotate a key

1. On the console Signals page (`/settings/p/project-6-os/signals`), press
   Replace on the card, paste the new key and save. The page tests the key after
   the save. Press Test again if the result is not `ok`.
2. Update the env fallback lines on each env home, or delete them (the steps
   below). A stale fallback is used only when the store gives no key.
3. Probe the readers (steps 3 and 4 below).
4. Revoke the old key in the vendor console.

## How to install or rotate an env fallback line

Do these steps on each env home:

1. Put the new value on stdin of `bin/signal-env-install.sh`. Do not put it on the command line:

   ```
   read -rs V && printf '%s' "$V" | /root/harness/bin/signal-env-install.sh project-6-os SENTRY_MK_API_TOKEN; unset V
   ```

   The script takes `locks/harden-state.lock`, runs `bin/harden-state.sh --release` on the env file, writes the line, and runs `--rearm`. It prints `installed <NAME> for <project> (value not shown)`.
2. Do step 1 again for `POSTHOG_MK_PERSONAL_API_KEY`.
3. Probe Sentry: `/root/harness/bin/sentry-lookup.sh x project-6-os`. A line that starts with `(sentry lookup unavailable` means no key is read from the store or the env file.
4. Probe PostHog: `/root/harness/bin/posthog-lookup.sh project-6-os --report web-vitals`. A line that starts with `(posthog lookup failed` or `(posthog lookup unavailable` means the key is not read or not valid.
5. Revoke the old key in the vendor console.

## One Sentry project, one reader

The `discovery-daily` lane (BH-9795) can also read a project's Sentry issues,
through its settings row `DISCOVERY_SENTRY_PROJ`. For project-6-os that row is
empty, so only `sentry-triage` reads `project-6-llc/project-6-os`. Set that row
OR keep the `sentry` block of the registry row, never both: the two lanes write
different body markers, so one issue would get two tickets.
