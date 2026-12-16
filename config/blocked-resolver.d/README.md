# config/blocked-resolver.d/ — the fragments of bin/blocked-resolver.sh (BH-10227)

`bin/blocked-resolver.sh` is target #4 of BH-9704: a large hub file that becomes
a committed render of a fragment folder. The file is 535 KB, more than one
review can read, so the split landed in two PRs: C0 (BH-10227) cut the head and
C1 (BH-10255) cut the tail and registered the folder.

## Adoption state

REGISTERED (BH-10255 C1). `bin/blocked-resolver.sh` is the committed render of
this folder. The row is `catalog/splits.d/bh-10255-blocked-resolver.tsv`
(mode 755, `.txt` fragments).

- Edit a fragment, never the script. Then run `bin/render-split.sh --write`
  and commit the fragment and the render together.
- A hand edit of the script is red on `bin/render-split.sh --check` and on the
  render-hand-edit lint (BH-11027).
- A merge of a side that hand-edited the script is refused by `--write` (rc 4).
  The hand edit is kept, so a fix round can move it into a fragment.
- A new block is a new fragment numbered between its neighbours:
  `1350-<slug>.txt` goes between `1300-...` and `1400-...`.
- A BH-1176 module move (a block moved out of the resolver into its module
  folder) deletes lines from a fragment, not from the script.
- `catalog/list-files.tsv` has two rows for the script. A render that grows
  needs a fragment edit (the `rendered` row) and a new module in
  `bin/blocked-resolver.d/` (the BH-7450 row).

## Re-sync

Use this only when a rebase brings in a main commit that edited the script by
hand (a commit from before the registration). Do not merge the render by hand.

1. Take the script from the new base.
2. For each fragment in name order, find its anchor: the first line at or
   after the previous anchor where the fragment's first 3 lines match.
3. Write fragment k as the lines from its anchor up to the line before the
   next anchor. The last fragment ends at the end of the file.
4. If an anchor is not found, stop. A main edit touched a boundary line. Do
   not guess a boundary.
5. Run `bin/render-split.sh --check bin/blocked-resolver.sh` (rc 0).

## Format

- Each fragment is verbatim shell bytes from the script. There is no banner
  and nothing is trimmed.
- The fragments end in `.txt`, the same as `config/rb-plan.d/`. A `.txt` file
  is not a script to the state-paths guard, and the share mirror reads it as
  text.
- A fragment name must match `^[0-9]{4}-[a-z0-9][a-z0-9-]*\.txt$`. `README.md`
  is the only other file allowed here. No dotfile, subdirectory or symlink.
- Each fragment is non-empty, ends in a newline, holds no CR byte and no
  merge marker line, and passes `bash -n` alone.
- The concatenation of the fragments in `LC_ALL=C` name order is the whole
  script (C1). The renderer's `--check` checks this
  (`tests/blocked-resolver-split.bh-10255-test.sh` B1, and S6 of
  `tests/blocked-resolver-split.bh-10227-test.sh`). Before C1 it was a byte
  prefix, checked by S3.
- S3 and the digest below are not run on a registered checkout. The
  `Cut digest:` line is informational after C1: it records the full
  concatenation at the cut. The C0 suite's mutants still run S3 on a
  head-only scratch copy.
- S3 checks the prefix at the cut commit when the git history holds that
  commit with its parent. S3 always checks the concatenation against the
  `Cut digest:` line below (sha256 and byte count). A history-less snapshot
  (the test host, BH-11216) has only the digest. The line splits the sha256
  into four 16-hex groups, because the share-mirror leakcheck refuses a 32-hex
  and a 64-hex token.

Cut digest: sha256 cae6465af56101b9 84f7281f74c1284e 23cd1cd4f2dbf152 8c62a20fd8489428 535188 bytes

## The cut rule

The head was cut once from `bin/blocked-resolver.sh` at main `49c4d60c`.

1. A boundary is a column-0 `# >>> ` marker line, or the first line of the
   column-0 `#` comment block directly above a column-0 `name() {` line (the
   `name() {` line itself when no comment block is above it). A `# <<< `
   closing line never starts a boundary.
2. A new fragment starts at a boundary only when the current fragment already
   holds at least 250 lines.
3. The head ends at the last boundary at or before byte 285,000. At
   `49c4d60c` that is line 4,767, the comment block above `br_findings`
   (280,027 bytes). Everything from there to the end of the file is C1's tail.
4. Fragment k is `<k*100, 4 digits>-<slug>.txt`: `0100-head.txt` first, then
   the slug of the marker text or of the first function name.
5. C1 numbers the tail fragments from 5000, so no head fragment is renamed.

C1 (BH-10255) re-synced the head and cut the tail at main `a44b96b5`
(8,555 lines, 535,188 bytes).

6. Re-sync: each head fragment kept its name and its first 3 lines. Its
   bytes were re-read from the script with the anchor rule in "Re-sync".
7. The head ends at line 4,767. The tail starts at line 4,768, the comment
   block above `br_findings`, and runs to the end of the file.
8. The tail uses rules 1 and 2. Fragment j is `<5000 + 100*j, 4 digits>-<slug>.txt`.
   The slug is from the `# >>> ` marker text up to its first `(` or `.`, or
   from the first function name.
9. Two tail fragments are long (`5200`, 1,005 lines; `5500`, 717 lines),
   because `br_fix_round` and `br_one` are each one top-level function. The
   cut rule does not split inside a function.

## Fragments

| fragment | holds |
|---|---|
| `0100-head.txt` | lines 1-481: the shebang, the file header and the top-level setup |
| `0200-br-queue-enq.txt` | `br_queue_enq`, `br_rebuild_inflight`, `br_job_for_enq`, `br_rebuild_wait`, `br_enqueue_dup_race` |
| `0300-stamp.txt` | `STAMP`, `br_model`, `br_count`, `br_knob_num`, `flag_on`, the resolver cron single-flight, the resolver modules |
| `0400-br-note-conflict-lines.txt` | conflict notes, recurring paths, fix-round files (`br_round_begin`, `br_round_end`), `br_yield_request` |
| `0500-br-prov-promote.txt` | `br_prov_promote`, the conductor handoff (`br_conductor_emit`, `br_handoff_rows`, `br_from_conductor`) |
| `0600-br-rank-rows.txt` | `br_rank_rows`, the br-reviews block (`br_review_verdict`, `br_lead_pick`) |
| `0700-br-lead-review.txt` | `br_lead_review`, `br_open_prs`, `br_from_reviews`, `br_round_robin` |
| `0800-br-finished.txt` | THE VISIT LEDGER: `BR_VISITED_FILE` |
| `0900-br-epoch-or-zero.txt` | the visited ledger, `br_starved_alert`, the br-token block, the start of the br-rest block |
| `1000-br-pr-ref.txt` | `br_pr_ref`, `br_close_pr`, `br_hold_issue`, `br_hold_gate` |
| `1100-br-board-status.txt` | `br_board_status`, the board-done and rung hold gates, `br_needs_human_park` |
| `1200-br-resolve-merged.txt` | `br_resolve_merged`, `br_park_time`, the merged-PR checks, `br_ticket_id` |
| `1300-br-enqueue-fresh.txt` | `br_enqueue_fresh`, CI reruns, the queue batch reads, `br_mechanical` |
| `1400-br-is-sha.txt` | the supersede guard (BH-1642): `br_is_sha`, `br_judged_head`, `br_supersede_guard` |
| `1500-br-rebuild-fresh.txt` | `br_rebuild_fresh`, `br_rebuild_settle` |
| `1600-br-rebuild-retry.txt` | `br_rebuild_retry`, `br_setup_blocked` |
| `5000-br-findings.txt` | `br_findings`, `br_findings_join`, `br_fix_terminal`, `br_review_cleared`, the cross-PR park reads, `br_fix_remote` |
| `5100-br-fix-adopt.txt` | `br_fix_adopt`, the fix-round preflight block (`br_preflight_marker_alert`, `br_review_after`, `br_preflight`) |
| `5200-br-preflight-after-push.txt` | `br_preflight_after_push`, the prequeue brief, `br_directive`, `br_archie_first`, `br_fix_round` |
| `5300-br-ironlaw-context.txt` | `br_ironlaw_context`, `br_opt_family_store`, `br_adjudicate` |
| `5400-br-rereview.txt` | `br_rereview`, `br_lane_down_alert`, the stall checks (`br_stall_fp`, `br_stall`), `br_abandon` |
| `5500-br-abandon-rebuild.txt` | `br_abandon_rebuild`, the ticket comment helpers, `br_one` |
| `5600-br-fix-here-entry.txt` | the fix-here entry block |
| `5700-one-pr-run.txt` | the one-PR run (BH-6000), `br_note_untouched`, the main loop to the end of the file |

The deterministic pre-pass (`br_finished`, `br_cost_rank`, `br_record_index`,
`br_prepass`) moved out of `0700` and `0800` to `bin/lib/br/prepass.sh` (BH-11726).
