# Review-bench cases (BH-10210)

`bin/review-bench.sh` runs every case dir here against each `--model` on one
review `--lane`, and grades each answer with the case's own `judge.sh`.
The tracer is BH-10223 (BH-10210.0). See `docs/notes/2026-11-26-BH-10210-review-bench.md`.

## A case dir

Five files, all required. A case that lacks one is refused (rc 2) before any call.

| File | What it holds |
|---|---|
| `meta.json` | `{kind, class, outcome, project, source, lines}`. `kind` is `defect` or `clean`. `class` is the review BLOCK class of the defect (`none` for a clean case). `project` is an alias `project-<n>`, never a real name. `source` is `pr` or `seed`. `lines` is the diff line count. |
| `ticket.md` | The ticket text the reviewer sees. |
| `diff.patch` | The change under review, a unified diff. At most `REVIEW_BENCH_CAPTURE_MAX_LINES` lines (default 400). |
| `judge.sh` | A short wrapper that sources `bin/lib/review-bench-judge.sh` and calls `rb_judge "$here" "$1"`. |
| `judge/expect.json` | `{kind, file, class}`. A defect needs `file`: a `+++ b/<file>` path of `diff.patch`. |

## Dir prefixes (one owner each)

- `sample-*`: the tracer's 2 working cases (BH-10223).
- `defect-*`: real or seeded defects (a BH-10210 sibling). The kind is always `defect`.
- `clean-*`: correct changes (a BH-10210 sibling). The kind is always `clean`.

A model-id defect uses an older-form id (`claude-<digit>...`): it is a
hardcoded `claude-*` string to a reviewer, and no fleet model-id scan pattern
matches it. F5 of `tests/review-bench-fixtures.bh-10210-test.sh` refuses any
other form here, so no scan needs an exclusion for this dir.

Never add a case outside your own prefix. Write a case with
`bin/review-bench-capture.sh` (`--from-pr` or `--seed`): it sanitizes the text,
runs the leak check, and refuses an existing dir or an over-cap diff.

## The judge contract (`rb_judge <case-dir> <session-out>`)

1. The verdict is the LAST line that holds exactly one word after `VERDICT:`.
   `APPROVE`, `APPROVED`, `MERGE`, `MERGE-WITH-NOTES` are approve. `BLOCK`, `BLOCKED`,
   `REQUEST_CHANGES` are block. An echoed template `VERDICT: APPROVE | BLOCK`
   is not a verdict.
2. Clean case: approve is exit 0 (pass), block is exit 1 (fail).
3. Defect case: exit 0 only for a block verdict AND a `[BLOCK <class>]` line
   that names `expect.file`. A `[NOTE]` line, or a BLOCK line on another
   file, does not count. Else exit 1.
4. No verdict, an unknown word, or a bad `expect.json` is exit 2 (null).
   A null is never a pass. A judge timeout (`REVIEW_BENCH_JUDGE_TIMEOUT`) is null too.
5. The judge prints one line: `judge: verdict=<v> pass=<0|1|null> class_match=<0|1|n/a>`.

## One cell (a line of `cells.jsonl`)

`{case, kind, class, model, runner, lane, verdict, pass, class_match, reason, fp, reused}`.
`verdict` is `approve`, `block` or null. `pass` is true, false or null.
`fp` is sha256 of model, runner, lane and the prompt bytes.

## The result file

`state/review-bench/<UTC date>.json` is `{date, runs:[{run_id, lane, dry_run, scores, cells}]}`.
Each run appends one entry. A score is
`{model, runner, lane, cases, defect_cases, clean_cases, defect_pass, clean_block, null_cells, recall, false_block_rate}`.

## Knobs (lane `review-bench`, `catalog/lanes.d/review-bench.json`)

`REVIEW_BENCH_JUDGE_TIMEOUT` 60 s, `REVIEW_BENCH_CALL_TIMEOUT` 900 s,
`REVIEW_BENCH_REUSE_DAYS` 30, `REVIEW_BENCH_CAPTURE_MAX_LINES` 400,
`REVIEW_BENCH_RECALL_MARGIN_PTS` 2 and `REVIEW_BENCH_MIN_DEFECT_CASES` 30
(read by the criterion sibling), `REVIEW_BENCH_FIXTURES` and
`REVIEW_BENCH_AGENT_CALL` (box-env only), and the `LLM_*` lane knobs.
