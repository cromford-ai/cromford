# BH-9796: the discovery-daily lane, Intercom source (part 2 of 2)

Doc: DISCOVERY-DAILY

## What changed
- New source `bin/lib/discovery/intercom.sh`. It reads customer conversations
  and tickets that changed in the lookback window (2 searches) and one item
  per model call. It is read only: `_dd_ic_curl` refuses any other method or
  path with no request.
- A customer bug report becomes an `ai-build` ticket. A customer feature idea
  becomes an issue with the label `customer-idea` only. Billing, account,
  how-to and unclear items become `noise`.
- The rules table (`bin/lib/discovery/rules.sh`) takes an optional source.
  `intercom` has its own questions and rows. The Sentry table is unchanged.
- Names, email addresses, phone numbers and company names are removed in code
  before the text goes to the model and before a body or title is posted.
- 6 new knobs: `INTERCOM_LOOKBACK_H`, `INTERCOM_MAX_ITEMS`,
  `INTERCOM_TIMEOUT_S`, `INTERCOM_ATTEMPTS`, `INTERCOM_RETRY_WAIT_S`,
  `INTERCOM_CANDIDATES`. The secret `DISCOVERY_INTERCOM_TOKEN` goes in the
  project env file.
- `bin/discovery-daily.sh` parses `DISCOVERY_INTERCOM_TOKEN` from
  `env/<project>.env` with `dd_project_token`, the same way as
  `DISCOVERY_SENTRY_TOKEN` (BH-9820). The file is not sourced.
- The product split: 2 new questions (`in_project-6_os`, `in_project-5`) and
  the knob `DISCOVERY_IC_PRODUCT` (`project-6-os` | `project-5`). An item
  in the other product only is `noise other-product`. An empty or unknown
  product makes the source not-configured.
- The candidate body cut is the knob `DISCOVERY_CAND_BODY_CHARS` (600).
- project-6-os: the new fragment `202611252334-bh-9796-discovery-intercom-on.sql`
  seeds only the product key `project-6-os`. The sources row keeps the BH-9795
  default `sentry`. The BH-9795 fragment is unchanged.

## Unblock round (2026-12-11)
- The fragment's guarded `UPDATE` of the sources row was removed: the schema
  folder is additive-only (`tests/schema-additive.bh-1000-test.sh` failed on
  it). the operator decided on 2026-12-11 that Intercom is an operator step, not a
  committed default. Test S2 now asserts the default stays `sentry`; S3 asserts
  that `bin/discovery-setup.sh --sources sentry,intercom` turns it on.
- The scrub ran on the finished title and body, and its phone rule (7 to 15
  digits) erased a real 15-digit Intercom id from the title, the evidence
  line and the dedup marker (lead review). It now runs on the customer-derived
  parts only (the model's title, cause, proposed fix and acceptance tests),
  before the code adds the id, the evidence line and the marker. A failed
  scrub still posts nothing. Both titles now go through `_dd_unmark`. Test I21.

## Fix round (review of PR #9843)
- The token name is `DISCOVERY_INTERCOM_TOKEN`, the name the ticket gives. The first build used another name; there is no fallback to it.
- The project-5 split, its knob and its test were added.
- `[0:600]` became the knob `DISCOVERY_CAND_BODY_CHARS`.
- The branch's own env-file source and `_dd_no_marker` were removed. Main's
  `dd_project_token` and `_dd_unmark` (BH-9820) are used.

## Drain round (2026-11-27)
- The product knob is `DISCOVERY_IC_PRODUCT`, not the ticket wording
  `DISCOVERY_INTERCOM_PRODUCT`. With the slugs now in fleet.conf, the key
  `lane.discovery-daily.<project>.discovery_intercom_product` is 67
  characters, and PUT /api/settings refuses a key over 64. The knob must stay
  per project, so the name is shorter. The longest key is now 61.
- `DISCOVERY_CAND_BODY_CHARS` is lane-wide (`project_scoped: false`), the same
  as the other long BH-9795 knobs: its project key is 66 characters.

## Why
Customer reports in Intercom reached the board only through the Mac Intercom
monitor. The lane now files bugs and ideas from the same daily run as Sentry.

## Operator step
- The lead adds `DISCOVERY_INTERCOM_TOKEN` to `env/project-6-os.env` on the
  hub, and in the same step runs
  `bin/discovery-setup.sh --project project-6-os --sources sentry,intercom`.
  The committed default is `sentry`, so Intercom stays off until then.
