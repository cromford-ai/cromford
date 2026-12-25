# BH-11815: the lead-unpinned texts name bin/lead-enqueue.sh

Doc: MERGE-CONDUCTOR

## Cause

#11601 item 2. The merge conductor does not label-enqueue a cleared lead PR on a
Mergify repo (BH-1606): a Mergify label cannot pin the head. Its texts said only
"left for the lead". C0 (PR #11782) shipped `bin/lead-enqueue.sh`, but no text
told the lead to use it.

## Change

- `bin/lib/mc-hold-comment.sh`: new `mc_lead_enqueue_hint <key> <head>`. It
  prints one line:
  `next step: the lead runs bin/lead-enqueue.sh <owner/repo> <n> <head40> on the hub (add --dry-run to check first)`.
  It fills slug, number and head when the key is `owner/repo#n` and the head is
  40 hex (folded to lower case). Otherwise it prints the placeholders. It reads
  and writes nothing, and returns 0.
- The `lead-mergify` row of `mc_hold_comment_clears` is now:
  ``the lead lands it, or runs `bin/lead-enqueue.sh <owner/repo> <n> <head40>` on the hub to send the queue scopes and add the merge-queue label``.
  The backticks keep GitHub from reading `<n>` as an HTML tag.
- `config/merge-conductor.d/3700-block-gate.txt` (render `bin/merge-conductor.sh`),
  branch `MC_LEAD_CLEARED=1` and provider `mergify`: the hint is computed once
  and appended as `; <hint>` after "left for the lead" in the log line (before
  `: <url>`), the `lead-mergify` hold-comment reason and the `lead-unpinned`
  ready-why text. Example ready-why text:
  `lead PR cleared on aaaaaaaaaaaa but NOT enqueued: a Mergify label cannot be pinned to that head — left for the lead; next step: the lead runs bin/lead-enqueue.sh example-org/mgfy-os 31 <head40> on the hub (add --dry-run to check first)`.

The kind words (`lead-mergify`, `lead-unpinned`), the dedupe ids and the call
order do not change. If the lib is not loaded, the hint is empty and each text
is the old text. The conductor still does not enqueue a lead PR.

Test: `tests/lead-unpinned-hint.bh-11815-test.sh`.
