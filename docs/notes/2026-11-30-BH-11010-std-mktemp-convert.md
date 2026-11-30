# std_mktemp in the files of waves 1 and 2 (BH-11010, rest of BH-10700)

Doc: OPERATING

## What changed

- `bin/cli-version-check.sh` sources `bin/lib/std/tmp.sh` and makes its DB
  push body with `std_mktemp BODY ...`. The EXIT trap removes the file when
  the push exits the script. The exit code does not change.
- If `mktemp` fails, the script does not push. It writes one line to
  `logs/cli-version-check.log`: `DB push skipped: no temp file; <tsv> is the
  record`. Before, it wrote to `""` and pushed a missing file.
- New suite `tests/std-mktemp-convert.bh-11010-test.sh`: fixture scripts
  (F1-F3), the converted script through its real entry point (C1-C3), and the
  count over the wave files (N1).

## Scope

Waves 1 and 2 of #10664 (PRs #10934 and #10995) are the only merged waves.
Of the 13 shell files they changed, only `bin/cli-version-check.sh` had
`mktemp` with no `trap` word and no `std_mktemp`.

- `bin/box-ssh-probe.sh`, `bin/console-preview-deploy.sh`,
  `bin/gh-ledger-push.sh`, `bin/grok-envelope-probe.sh`,
  `bin/pool-tick-summary.sh`, `tests/lib/scratch.sh`: a trap covers the temp
  file. No change.
- `bin/hub-move.sh`: it sets its own `trap 'tick_rearm' EXIT`, and
  `std_mktemp` refuses to replace a caller's EXIT trap. A conversion needs a
  trap redesign. That is a separate ticket.
- The other wave files have no `mktemp`.

## mktemp count

```bash
git grep -l -w mktemp -- '*.sh' | xargs grep -L -w trap | xargs grep -L std_mktemp | wc -l
```

- Before: 612 at main b91f33b8d1e1.
- After: 611 on this branch. The count falls by 1. The file that left the
  list is `bin/cli-version-check.sh`.
