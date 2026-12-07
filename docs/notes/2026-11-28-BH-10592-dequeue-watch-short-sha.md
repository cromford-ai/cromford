# BH-10592: dequeue-watch reads the live Mergify comment form

Doc: EVENTS

The dequeue-watch lane never acted. On the hub (2026-11-26) it logged 207,994 ticks with `acted=0 would=0`, and 91,400 `stale-event: left the queue at -` lines.

## Cause

Mergify changed its dequeue comment. The live form (comment 7234365074 on PR #10370):

```
### ❌ Left the queue · `Tests, traced (shard 14/16)` fails with this pull request
- ❌ **Checks failed** · draft [#10600](/example-org/cromford/pull/10600)
- 🚫 **Left the queue** 08:39 · `9f73d20`
```

The old form was ``- 🚫 **Left the queue** — `2026-10-23 14:06 UTC` · at `<40 hex>` `` and `· on draft #N`. Three readers took only the old form, and the gather compared the left sha with the 40-hex head by `!=`:

- `dqw_parse_payload_md` (`bin/lib/dequeue-watch/attribute.sh`): `left` and `draft` were `-`.
- `leftSha` and the draft regex in `worker/jobs/src/lib/pr-record-fields.js`: the PR record stored `left_sha: null`, `draft_pr: null`.
- `dqw_payload_record` (`bin/lib/prr-shadow.d/dequeue-watch.sh`): served `left_sha` only as 40 hex.
- `dqw_gather_pr` (`bin/lib/dequeue-watch/gather.sh`): `left != head`, so every dequeue was stale.

## The rules

- Left sha: on the FIRST line that names `Left the queue` and has one, the LAST backtick token of 7..40 lower-case hex. Both forms match. A check name in backticks, a 6-hex or 41-hex token and a hex word on another line do not.
- Draft: the first `on draft #N` or `draft [#N`.
- Gather: the dequeue is current when the left sha is 7..40 hex and the head starts with it. Otherwise it is `stale-event`, with the same log text as before. The event row stays keyed on the 40-hex head.

The bash parser and the JS writer use the same rules, so the PR record and the GitHub read agree (no new `PRR_SHADOW` lines). Old record rows with `left_sha: null` for a short-form comment differ until Mergify edits the comment or the next dequeue writes a new one. There is no backfill.

## PRR_MISS field:run_id and none

The hub logs are not readable from the build box. The cause comes from the code:

- `field:run_id` is a dequeued payload row written before BH-9938 (no `run_id` key). `none` is a record row with no `mergify_queue`.
- Before PR #10239 (BH-10213, merged 2026-11-27T01:32Z), a record miss read GitHub and stored nothing, so the same miss came back each tick.
- #10239 replays the GitHub comment through `POST /api/pr-record-notes`. A stored payload with the same `(at, comment_id)` is replaced and gets `run_id`. A PR with no payload gets the `gh_empty.mergify_queue` marker.
- `worker/jobs/test/pr-record-mergify-short-sha.bh-10592.test.js` H1-H3 pin both heals on the live form.

## Check on the hub (after deploy)

```bash
grep -E 'WOULD_| tick .*acted=[1-9]' logs/dequeue-watch.log | tail -3
grep -c 'stale-event: left the queue at -,' logs/dequeue-watch.log
grep ' PRR_MISS ' logs/prr-shadow.log | grep -E 'lane=(pipeline-health|dequeue-watch)' \
  | sed -E 's/.*lane=([^ ]+) key=[^ ]*(:[a-z]+) why=([^ ]+).*/\1 \2 \3/' | sort | uniq -c
```

The first command must print at least one `WOULD_` or `acted=` line. The `stale-event ... at -` count must stop growing.
