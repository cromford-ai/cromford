# BH-8748 follow-up: a refused GitHub token is one alert, not a card per batch

Date: 2026-11-28.

## What happened

After the unblock agent went to act mode on project-3, each merge batch gave one
Tackler card and "NEEDS OPERATOR" alerts: "The queue lane got HTTP 404 from GitHub
on batch_failure:<n>". 8 drafts (2384 to 2399) in 3 hours. Each draft was the
closed draft of a batch that PASSED.

The same read (`ubq_batch_failure`, `mcp/tools/batch-failure.mjs`) with a valid
token answers `batch_state: passed, complete: true` for those drafts. So GitHub
did not lose the drafts: it refused the token that the hub gives this read
(`bin/gh-token.sh --read <repo>`, or an operator-set
`HARNESS_MCP_GITHUB_TOKEN`). The decision rows of the same day show the same
class on other repos: cromford 31 reads with `github_http_401`,
project-6-os 3 with 401 and 6 with 404.

## The change

- `bin/lib/unblock/collectors/queue.sh`: a per-draft reason
  `tool-error:github_http_401`, `_403` or `_404` is a refused token. The draft
  gets no card. The other drafts are still read. After the drafts loop the
  collector prints ONE record per cause with the lane-defect shape: reason
  `token-refused:github_http_<code>`, `lane_defect: true`, the drafts list.
- `bin/lib/unblock/seam-defect.sh`: the fold (one ALERT per project and cause
  per `UNBLOCK_SEAM_ALERT_WINDOW_H`, default 24 h) writes a text that names the
  token and the mint command for that reason.
- Any other per-draft error (HTTP 500, bad output) is one card per draft, as
  before.

## What this does not do

It does not repair the token. Until the hub's token for this read is valid, the
agent can not read a red batch on that repo, so the culprit rules (U1, U13) do
not run there. The ALERT is the signal for that repair.

## Proof

`tests/unblock-seam-defect.bh-8748-test.sh`, cases A1 to A6, red first (11
checks failed before the change). TEST-CHANGE: case S3 used HTTP 404 as its
example of a per-draft error; it uses HTTP 500 now, with the same assertions,
because 404 is the refused-token class.
