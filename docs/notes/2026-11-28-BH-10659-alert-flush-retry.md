# BH-10659: alert-flush keeps an alert in the queue until the console accepts it

## The defect

The file pass of `bin/alert-flush.sh` rewrote `state/alert-quarantine.jsonl` to the
not-overdue lines first. Then it posted each overdue entry to `POST /api/beat`
with a curl whose status and exit code nobody read. A console that answered 500,
or was down, lost the alert. Nothing recorded the loss.

## What changed

- An overdue entry leaves the queue only when its post returns curl rc 0 AND an
  HTTP 2xx (`curl -o /dev/null -w '%{http_code}'`). There is no `--retry`.
- A failed post keeps the entry. The pass stores three fields in its JSON payload:
  - `flush_attempts`: the count of failed posts.
  - `flush_last`: the epoch of the last attempt.
  - `flush_key`: sha256 of the original `TS<TAB>PAYLOAD` line, stored on the first failure.
- The queue line keeps its shape `TS<TAB>JSON` and its TS, so the entry stays
  overdue. `bin/beat.sh` and the hub `alert-triage.sh` GRAB read it as before.
- The next attempt waits `delay(attempts)`: 60 s after the 1st failure, 300 s
  after the 2nd, 900 s after the 3rd and later. With the */15 cron, 60 s and
  300 s mean "next tick".
- The 5th failure moves the entry to `state/alert-flush-dead/entries.jsonl`
  (path class `alert-flush-dead`, `catalog/state-paths.d/10659-alert-flush-dead.json`).
- A payload that is not JSON cannot hold a counter. Its first failed post moves it
  to the dead-letter at once.
- The pass reads the queue under `$Q.lock`, posts outside the lock, and then does
  ONE rewrite of the current queue under the lock: temp file in the same
  directory, then `mv`. A failed rewrite leaves the queue byte for byte as it was.
- A line that changed or left the queue during the post (a `dbrow` stamp, a hub
  drain) gets no write. A changed line is posted again next run with the same
  `flush_key`: a duplicate, never a loss.
- A run lock (`locks/alert-flush.lock`, `flock -n`) makes a second run at the
  same time skip the file pass.
- The BH-2366 rules stay: with `DB_OK=1` a `dbrow:true` or `resolved:true`
  overdue entry is dropped without a post. The re-mark block is unchanged.

## Knobs

All four are rows in `catalog/lanes.d/alert-flush.json` (settings rows
`lane.alert-flush.<env lowercased>`, applied by `lane_env_apply`):

| env | default |
|---|---|
| `ALERT_FLUSH_MAX_ATTEMPTS` | 5 |
| `ALERT_FLUSH_BACKOFF_1_S` | 60 |
| `ALERT_FLUSH_BACKOFF_2_S` | 300 |
| `ALERT_FLUSH_BACKOFF_3_S` | 900 |

## The dead-letter and its ALERTS line

- `entries.jsonl`: one `TS<TAB>JSON` line per lost alert, deduped on `flush_key`.
- `alerted`: the count written with the one ALERTS line.
- When `entries.jsonl` turns non-empty, the pass writes one line through
  `bin/alert-line.sh --id alert-flush-dead-letter`:
  `alert-flush: <N> alert(s) failed 5 posts to the console and are in state/alert-flush-dead/entries.jsonl. Read them, then empty the file.`
- No new line while the file stays non-empty, even if N grows.
- Operator steps:
  1. Read `state/alert-flush-dead/entries.jsonl` on the box.
  2. Act on each alert.
  3. Empty the file. The next run removes `alerted`, so the next lost alert alerts again.
- No retention job: these rows are lost alerts, and history is never deleted silently.

## What `POST /api/beat` does with a repeat today

Source: `docs/ALERTS-STATE-MACHINE.md` (the V1 table and "One console row per
condition (BH-4053)"). Not verified here: the cromford-console source is not
readable from this build.

- The console upserts the row on `akey` and refreshes its line. A repeat of the
  same entry lands on the same row, it does not open a second one.
- It pings Telegram again only when the beat carries `alertstate` `fire` or `remind`.
- It re-opens a resolved row when its akey fires again.
- `flush_key` is a new body field. The console does not read it today. It lets a
  later console change drop a repeat that follows a lost response.
