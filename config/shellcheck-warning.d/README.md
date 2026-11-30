# config/shellcheck-warning.d/ — files held to the ShellCheck warning tier

`bin/ci-shellcheck-warning.sh` reads every `*.list` file in this directory and
runs ShellCheck at `--severity=info --exclude=SC1091` on the files they name,
in one run. The lint job step `shellcheck (warning tier, listed files)` runs
it after `shellcheck (errors only)`. A file no list names stays at the error
tier only (`bin/ci-shellcheck.sh`).

## Format

- One repo-relative path per line.
- A blank line, or a line that starts with `#`, is skipped.
- Whitespace around a path is trimmed.
- An absolute path, a path with a `..` segment, or a path that is not a file is
  a list defect. The step exits 2 and names `<list>:<line>`.
- A path in two lists is checked once.
- Only `*.list` files are read. This README is not.

## One list per wave

Each ticket or wave adds its OWN list, named after its key: `bh-<key>.list`
(for example `bh-10700.list`, `bh-10664-wave2.list`). Never append to another
ticket's list, so two builds never edit one file.

## Findings

Fix the finding. If the code means it, disable the code on the line above,
with a reason on the same line:

```bash
# shellcheck disable=SC2086  # one word per item, on purpose
echo $words
```

A disable line with no reason is a review note.

## Run it

```bash
bin/ci-shellcheck-warning.sh            # exit 0 clean, 1 findings, 2 cannot run
SHELLCHECK_BIN=/path/to/shellcheck bin/ci-shellcheck-warning.sh
```
