# BH-10595: human verdicts with no human token (BH-10211 slice C4, scope 6)

Ticket: example-org/cromford#10595. Parent: #10211 (scope 6).
Doc: lead-verdict, daily-digest

## The defect

D1 held 14 `verdicts` rows with `source='human' AND auth='lead-token'`, from
2026-10-27 to 2026-11-22, one with the note `mac:operator-2c`. Such a row says a
person wrote it, but only the lead token proves it. Under
`human_verdict_mode=enforce` each such post gets a 403, so the mode cannot flip
while these posts continue.

## The one code path

Every human verdict post goes through `bin/lead-verdict.sh post ... --source
human`, then `lv_post`, then `lv_post_lead`:

- a person or a Mac session runs the command directly (the text that
  `bin/lib/mc/queue.sh`, `bin/poll-commands.sh`, `bin/hotfix-migrate.sh` and
  `bin/lib/rb/pr.sh` print);
- the MCP tools `post_block` / `clear_block` (`mcp/tools/review-verdict.mjs`,
  `verdictRow`) spawn the same command.

No other file POSTs `source=human` to `/api/verdicts`. Before this change,
`lv_post_lead` printed one warning when `HUMAN_VERDICT_TOKEN_FILE` was missing
or empty and then posted with the lead token only. That is the path all 14 rows
took.

## The fix

`bin/lead-verdict.sh` refuses a `--source human` post when
`HUMAN_VERDICT_TOKEN_FILE` is missing, unreadable, empty or blank:

- exit 1, one stderr line that names `HUMAN_VERDICT_TOKEN_FILE` and says
  `Nothing was posted`;
- the check runs in `lv_post` before the PR head read, so a refusal makes no
  GitHub call, no POST and no status;
- `lv_post_lead` holds the same guard, so no caller reaches curl without the
  token.

The refusal has no switch: a switch to post without the token is the defect.
A `--source lead`, `box` or `risk-tier` post is not changed. The MCP tools map
rc 1 to a `failed` verdict part. `post_block` still posts its PR comment and
review first; only the verdict row is refused.

## The digest line

`GET /api/metrics/human-verdict-auth?day=YYYY-MM-DD` (worker/jobs, read-only,
one statement on `idx_verdicts_created`) counts the `source='human'` rows of
one UTC day by `auth`: `human_token`, `lead_token`, `other` (NULL, `secret`,
`participant` or an unknown word). It lists the `lead_token` rows by reviewer
and repo. `bin/daily-digest.sh` step 7g merges it as `.human_verdict_auth`, and
the digest prints:

    Human verdicts on <day>: <h> with the human token, <l> with only the lead token, <o> other.
      <reviewer> <repo> <n>

A day with no human row prints nothing. A failed read prints
`Human verdicts: n/a (read failed: ...)`, never a 0. A 404 (route not deployed)
leaves the line out with one note.

## Not changed

No write to the settings rows `human_verdict_mode` or `human_verdict_sig_mode`.
The worker is not changed: shadow mode still records an unproven row from an
old client.

## Post-deploy check (not done here)

This build machine cannot read D1 `verdicts.auth` or `reviewer`. After the
worker deploy, run on the hub to name the writer of each of the 14 rows:

    for d in $(seq 0 26); do
      day=$(date -u -d "2026-10-27 + $d day" +%F)
      bin/jobs-client.sh GET "/api/metrics/human-verdict-auth?day=$day" \
        | jq -c --arg d "$day" 'select(.auth.lead_token > 0) | {day: $d, rows: .lead_token_by_reviewer}'
    done

Then check `jq .human_verdict_auth.ok /root/harness/state/daily-digest/<D>.json`
is `true` on the next digest.
