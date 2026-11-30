# A ShellCheck warning tier for listed files (BH-10700, slice C0)

Doc: OPERATING

## What changed

- New script `bin/ci-shellcheck-warning.sh`. It reads every
  `config/shellcheck-warning.d/*.list` file and runs ShellCheck one time over
  the files the lists name, with `--severity=info --exclude=SC1091
  --format=gcc`. Exit 0 is clean, 1 is findings, 2 is "cannot run" (bad list,
  no binary, ShellCheck rc >= 2).
- New fragment dir `config/shellcheck-warning.d/`. Each wave adds its own
  `bh-<key>.list`. This slice adds `bh-10700.list`, which names the new script.
- New lint step `shellcheck (warning tier, listed files)`
  (`config/harness-ci/120-lint/065-shellcheck-warning-tier.yml`), after
  `shellcheck (errors only)`. All other files stay at the error tier.

## Why

The ticket asks that files a wave cleans stay clean at a higher severity, and
that the rest of the repo stays at error severity.

- `info`, not `warning`: SC2086 is an info-level code. At `warning` the
  ticket's own acceptance fixture (a named file with `echo $x`) is not red.
- SC1091 is off: it fires on every `. "$H/bin/lib/x.sh"` line and reports the
  lint setup, not a defect.
- No per-file cache: above error severity, findings depend on sourced files
  (BH-1246), so one run over all named files is the sound form.
- The script never downloads. It uses the binary step 060 resolved: PATH at
  the pin from `bin/ci-shellcheck.sh`, or the cache under `RUNNER_TEMP`.

## Not in this slice

The `mktemp` to `std_mktemp` conversion and the per-wave lists for waves 1-4
(`bh-10664-wave<N>.list`) wait for #10699 (slice C1 of #10700).

## Test

`tests/ci-shellcheck-warning.bh-10700-test.sh`.
