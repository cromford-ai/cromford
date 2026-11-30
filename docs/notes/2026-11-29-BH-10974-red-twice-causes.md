# BH-10974: file the top RED_TWICE causes as issues, and record the Done-when metric

Doc: RED-TWICE

## What changed

1. New hub lane `red-twice-causes` (`bin/red-twice-causes.sh`, daily 07:07,
   20 minutes after `red-twice-report`).
2. Per repo in `RED_TWICE_FILE_REPOS` (default `example-org/project-6`) it writes
   one `metric` line a UTC day to `logs/red-twice-causes.log`: merged PRs,
   merged PRs that went RED_TWICE, their share, and the RED_TWICE transitions
   in the window. It reads only the conductor log (0 GitHub requests).
3. It files the top `RED_TWICE_FILE_TOP` (2) report groups with
   `RED_TWICE_FILE_MIN_COUNT` (3) PRs or more as issues on that repo, labels
   `ai-build,red-twice-cause`, deduped by the body marker
   `<!-- red-twice-cause: <key> -->` (open: reused; closed less than 14 days
   ago: cooling).

## Why

BH-9425 Scope 2 asked for the top 2 project-6 causes as child tickets on the
project-6 board, and its "Done when" asked for the share and the weekly count
before and after. The report has not run on the hub yet, so the causes are not
known at build time. This lane files them once the report names them, and the
metric line is the before and after record.

## Commands

```bash
bin/red-twice-causes.sh --dry-run
grep ' metric repo=example-org/project-6 ' logs/red-twice-causes.log
bin/harness-ctl.sh off red-twice-causes
```
