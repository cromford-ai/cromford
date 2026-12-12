# Discovery daily (BH-9795)

The `discovery-daily` lane runs once a day per product project on the hub. It
reads the project's discovery sources, drops the items the code already knows,
asks a model narrow questions about each item that is left, and lets a rules
table in code decide what to do. Part 1 has one source: Sentry.

## What the lane does

`bin/discovery-daily.sh <project>` runs these steps (`dd_run` in
`bin/lib/discovery-daily.sh`):

1. It claims the run row `discovery-daily-run/<project>/<date>` in the jobs
   ledger. A `done` row stops the run with one log line. A `running` row is
   stale after `DISCOVERY_RUN_TIMEOUT_S` + `DISCOVERY_STALE_PAD_S` seconds. If
   `discovery-daily-since/<project>` is absent (no setup), the run writes it.
2. It lists each source in `DISCOVERY_SOURCES`. A source with no credential or
   no project slug is `not-configured`: one log line, no fetch. A Sentry list
   answer of HTTP 401, 403 or 404 writes one log line with the org and the
   project slug (never the token) and raises one warn `discovery-daily-list`. A value that
   is not `^[a-z0-9,-]*$` (spaces removed) reads no source. A name with no
   `bin/lib/discovery/<name>.sh` is logged and skipped.
3. It saves each raw answer under `state/discovery-daily/<project>/<date>/` and
   deletes date dirs older than `DISCOVERY_RAW_KEEP_D` days (default 14).
4. It drops an item with no model call when: the item has fewer than
   `DISCOVERY_MIN_EVENTS` events; its ledger row is `ticketed`, `noise` or
   `failed`; or an open issue of the target repo holds the marker
   `<!-- discovery: <source>/<id> -->` (the row is healed to `ticketed`).
5. It counts the call in the day row and writes the attempt BEFORE the call.
   Then it makes ONE no-tools call through `bin/agent-call.sh` with a per-call
   budget (`DISCOVERY_MAX_USD`). Every fetched text is wrapped by `ui_wrap`.
6. The model answers four questions and writes a draft. It gives no verdict.
   `bin/lib/discovery/rules.sh` holds the questions and the decision table.
7. The table files an `ai-build` ticket (plus `hotfix` at or above
   `DISCOVERY_HOTFIX_24H` events in 24 h), comments on one open
   candidate ticket, or marks noise. The body has `## Scope`,
   `## Acceptance tests`, `## Out of scope` and the marker. The source id, the
   link and the event counts come from the fetch, never from the model. Every
   model text in a ticket body or a comment body loses each `<!--` and `-->`
   first (`_dd_unmark`, BH-9820), so only the lane writes a marker.
8. It stops at `DISCOVERY_TICKETS_DAY` or `DISCOVERY_MAX_CALLS_DAY`. An
   item that fails `DISCOVERY_MAX_ATTEMPTS` times is `failed` and raises one
   warn alert `discovery-daily-failed`.
9. It marks the run row `done` with the counts and sends one Telegram summary
   through `bin/archie-tg-send.sh` (akey `discovery-daily:<project>:<date>`).

The lane shares the ledger, cap, attempt, filing and comment code of the
sentry-triage lane (`bin/lib/sentry-triage.sh`, BH-5620) through its `ST_*`
parameters. It never reads a ticket it filed as an item: items come only from
the source adapters.

`bin/pipeline-health.sh` runs the missed-run check on the hub
(`bin/lib/discovery-missed.sh`). A project with the lane on and no `done` run
row for yesterday raises ONE warn `discovery-missed:<project>:<date>` through
`alert_digest` (the warn digest, no page). The check starts the day after the
since date. The alert stays open (fired every tick, one beat) until a `done`
run row of a later day exists; then the check stops firing it and the
pipeline-health epilogue retracts it (`discovery-missed` is in `RETRACT_NS`).
The dedupe window is `DISCOVERY_MARKER_KEEP_D` days.

Off: `flags/lane-off-discovery-daily`, or `bin/harness-ctl.sh off discovery-daily`.

## Switch it on for a project

1. Run the setup command on the hub. It writes the per-project settings rows
   through `bin/harness-ctl.sh set`. A second run with the same input writes
   nothing.

   ```
   bin/discovery-setup.sh --project <project> --sources sentry --sentry-project <slug> [--sentry-org <org>] [--repo <owner/repo>]
   ```

   It also writes `discovery-daily-since/<project>` with the date of the setup
   when that row is absent, so the missed-run check alerts from the day after
   the setup even if the lane never ran. A second run keeps the row.
   `--sentry-org` writes `DISCOVERY_SENTRY_ORG` (default `operator`); the
   value must match `^[a-z0-9_-]+$`.

   With no `--repo`, tickets go to the project's `fleet.conf` repo. `--repo`
   writes `DISCOVERY_TARGET_REPO`; the value must be a repo `fleet.conf` names,
   else the setup refuses it and the lane reads nothing.
2. Add one line for the project to `cron/lanes/782-discovery-daily.cron`, in a
   PR:

   ```
   23 7 * * * /root/harness/bin/hub-lease.sh check && /root/harness/bin/discovery-daily.sh <project> >> /root/harness/logs/discovery-daily.log 2>&1
   ```
3. A project in another Sentry org needs its own token: put
   `DISCOVERY_SENTRY_TOKEN=<token>` in `env/<project>.env` on the hub. The lane
   takes ONLY that name from the file and does not source it. Unset, the
   sentry source uses `SENTRY_API_TOKEN` from `env/global.env`.

project-6-os is on (BH-9795): sources `sentry` by default, tickets in its `fleet.conf` repo `example-org/project-6`.
Intercom (BH-9796) is OFF by default: it is an operator step (below).
Its Sentry project slug is not set yet, so its runs log `sentry not-configured`
and make no call until the lead runs step 1 with `--sentry-project`.
The fragment `worker/jobs/schema.d/202611252334-bh-9796-discovery-intercom-on.sql`
seeds only the product key `project-6-os` (INSERT OR IGNORE). It does not
change the sources row: the schema folder is additive-only
(`tests/schema-additive.bh-1000-test.sh`), so the default stays `sentry`
(decided by the operator on 2026-12-11). The lead turns Intercom on with the two
operator steps below, together.

Operator steps for Intercom on a project:

1. Put `DISCOVERY_INTERCOM_TOKEN=<token>` in `env/<project>.env` on the hub
   (mode 600), for example with `bin/signal-env-install.sh <project> DISCOVERY_INTERCOM_TOKEN`.
2. In the same step, turn the source on: run
   `bin/discovery-setup.sh --project <project> --sources sentry,intercom`.
   The committed default is `sentry`; nothing else turns Intercom on.
3. Set the product key `DISCOVERY_IC_PRODUCT` (`project-6-os` or `project-5`).

## The Intercom source (BH-9796)

`bin/lib/discovery/intercom.sh` is the only file that calls
`https://api.intercom.io`. A customer bug report becomes an `ai-build` ticket.
A customer feature idea becomes an issue with the label `customer-idea` only.

What it reads, per run (header `Intercom-Version: 2.11`):

1. `POST /conversations/search` and `POST /tickets/search`, both with
   `updated_at > now - INTERCOM_LOOKBACK_H` and one page of
   `INTERCOM_MAX_ITEMS`. The raw answers go to
   `state/discovery-daily/<project>/<date>/intercom-list.json` (mode 600).
   A `total_count` past the page is one log line, `N conversations not read`.
2. For each item the lane calls the model for: one `GET /conversations/<id>?display_as=plaintext`
   or `GET /tickets/<n>`. The raw answer goes to `intercom-<id>.json` (mode 600).

It is READ ONLY: no reply, no note and no tag. `_dd_ic_curl` refuses every
method and path outside the 4 read shapes above, with no request. Each request
has a timeout of `INTERCOM_TIMEOUT_S` and at most `INTERCOM_ATTEMPTS`
attempts. Only `000`, `429` and `5xx` are retried, with a wait of
`INTERCOM_RETRY_WAIT_S` times the attempt number (2 s, then 4 s).

Items. A conversation whose first message author is a `user`, `lead` or
`contact` is kept; a ticket is kept when its `category` is `Customer` or
absent. The id is the conversation id, or `t<id>` for a ticket, so the two id
spaces never share a dedup key. The marker is `<!-- discovery: intercom/<id> -->`.
An Intercom item has `count_gate: false`: the `DISCOVERY_MIN_EVENTS` floor
does not apply.

The scrub. `dd_src_intercom_detail` keeps only the customer message parts as
plain text (HTML out, admin and bot parts out). `dd_src_intercom_scrub` then
replaces every email address with `[email]`, every phone number with
`[phone]`, and every name and company name of the payload (the whole string
and each word, whole word, any case) with `[name]` or `[company]`. The list
title and every issue title, body and comment of an Intercom item go through
the same scrub before they leave the box. A company name that only the free
text names, and the payload does not carry, is not detectable: the lane makes
no contact or company read.

The questions (`dd_rules_questions intercom`): `reports_error`,
`asks_feature`, `in_project-6_os` ("Is the problem in the project-6 OS web
app?"), `in_project-5` ("Is the problem in the project-5 scan or the project-5
desktop app?"), `topic` (`billing|account|how_to|product|unclear`) and
`same_ticket`. The rows of `dd_rules_decide <reply> <cands> intercom <product>`,
first match wins:

| Answer | Decision |
|---|---|
| a missing or off-type answer, or a product outside the table | `invalid` (failed, never called again) |
| the other product yes, the own product not yes | `noise other-product` (no issue, no comment) |
| `topic` billing, account, how_to, unclear | `noise billing`, `noise account`, `noise how-to`, `noise unclear` |
| `same_ticket` is a candidate | `comment <n>` |
| `reports_error` yes | `ticket`: labels exactly `["ai-build"]`, never `hotfix` |
| `asks_feature` yes | `idea`: labels exactly `["customer-idea"]`, never `ai-build` |
| anything else | `noise unclear` |

The candidates are up to `INTERCOM_CANDIDATES` open `ai-build` issues: the
ones that name Intercom first, then the newest. So a bug that the Mac
Intercom monitor already filed gets a comment, not a second ticket. An idea
counts against `DISCOVERY_TICKETS_DAY`. The run row and the summary count
`ideas`.

Knobs (settings rows; the code literal is only the fallback):
`INTERCOM_LOOKBACK_H` (24), `INTERCOM_MAX_ITEMS` (50), `INTERCOM_TIMEOUT_S`
(10), `INTERCOM_ATTEMPTS` (3), `INTERCOM_RETRY_WAIT_S` (2),
`INTERCOM_CANDIDATES` (5), `DISCOVERY_CAND_BODY_CHARS` (600, the cut of each
candidate body).

The product split. `DISCOVERY_IC_PRODUCT` is the product key of the
project (a shorter name than `DISCOVERY_INTERCOM_PRODUCT`: that settings key
is longer than the 64 characters the API takes for the longest fleet slug): `project-6-os` (own answer `in_project-6_os`) or `project-5` (own
answer `in_project-5`). An item the model puts in the other product, and not
in the own product, is `noise other-product`: a project-5 bug is never filed
on `example-org/project-6`. An item in both products, or in neither, stays with
the project. Fail closed: with the knob empty or another value, the intercom
source logs `intercom not-configured` and makes no request.

The token. `DISCOVERY_INTERCOM_TOKEN` is a secret. The lead puts it in the env
file of the project (`env/<project>.env`), never in `global.env` and never in
a settings row. `bin/discovery-daily.sh` parses it from that file the same way
as `DISCOVERY_SENTRY_TOKEN` (last line wins, no source, no eval).
The token rides in a 0600 header file, never in the curl argv or a
log. With no token the source is `not-configured` and the other sources run.

## Add a source

1. Write `bin/lib/discovery/<source>.sh` with two functions:
   - `dd_src_<source>_list <raw-dir>`: one JSON line per candidate item on
     stdout, `{source, id, title, url, count, first_seen, last_seen,
     count_24h}`. Write the raw answer to `<raw-dir>/<source>-list.json`.
     Return 3 when the source has no credential or no project id
     (`not-configured`), 1 when the fetch failed (set `DD_SRC_ERR`), else 0.
   - `dd_src_<source>_detail <id> <out>`: the latest detail of one item in
     `<out>`. Return 1 when it is not available.
2. Register its knobs in `catalog/lanes.d/discovery-daily.json` and its names in
   `env-templates/lanes/386-discovery-daily.env.example`.
3. Add test cases to `tests/discovery-daily.bh-9795-test.sh` with a fake of its
   vendor (0 real calls in the PR suite).
4. Switch it on per project with `bin/discovery-setup.sh --sources <csv>`.

## Ledger rows

| Kind | Key | Status and detail |
|---|---|---|
| `discovery-daily` | `<project>/<source>/<id>` | `retry`, `diagnosed`, `ticketed`, `noise`, `failed`; the fetched fields, attempts, answers, the draft, the decision (`idea` for an Intercom idea), the action (`filed-idea` for an idea) |
| `discovery-daily-day` | `<project>/<date>` | `{filed: [<source>/<id>], calls: n}` |
| `discovery-daily-run` | `<project>/<date>` | `running`, `done`, `failed`; the run counts and `usd` |
| `discovery-daily-since` | `<project>` | `{since: <date of the setup, or of the first run>}` |
