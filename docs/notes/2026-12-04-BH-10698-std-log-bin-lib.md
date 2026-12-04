# BH-10698: std log helpers in bin/lib/** and bin/*.d (#10664 wave 3)

Base: main `84d3b13d2`. Tool: `bin/std-codemod.sh` with the fallback rule of this PR.

## What changed in the codemod

`bin/std-codemod.sh` now reads a fallback definition:
`<guard> <helper> [redirections] || <helper>() { ... }`, at any indent. The guard is
`command -v`, `declare -F` or `type`, and it must name the same helper. A multi-line
fallback ends at the first line that is `<indent>}`.

- The status line of a fallback ends with the word `fallback`:
  `identical <path> fallback` or `differs <path> fallback`. The summary line does not change.
- `--write` converts only an identical fallback. The guard stays byte for byte, and
  the file's own source form follows its `||`:
  `command -v STAMP >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/std/log.sh" || return 1`.
  So std is sourced only when the caller has no such helper.
- A fallback that differs is never written.
- If the file sources std/log.sh above the fallback, `--write` deletes the fallback lines.

Known limit: when the guard fails, the source of std/log.sh also binds STAMP, log,
say and die. The shadow check sees the bindings in the file, not those of the
scripts that source it. No identical fallback exists on main today, so this limit
changes no file in this wave.

## The run

The dirs: `bin/lib`, every dir under it except `bin/lib/std` (52), and every
`bin/*.d` dir with its subdirs. 56 dirs in total.

```bash
DIRS=$( { find bin/lib -type d ! -path 'bin/lib/std' ! -path 'bin/lib/std/*'; for d in bin/*.d; do find "$d" -type d; done; } | sort -u)
for h in STAMP log say die; do while IFS= read -r d; do bin/std-codemod.sh "$h" "$d" --write; echo "rc=$?"; done <<<"$DIRS"; done
for h in STAMP log say die; do while IFS= read -r d; do bin/std-codemod.sh "$h" "$d"; echo "rc=$?"; done <<<"$DIRS"; done
```

Result: 224 `--write` runs and 224 dry runs. Every run exited 0.

- Files changed: 0.
- Definitions removed: 0.
- Every summary line has `identical=0` and `written=0`.
- The only non-zero summary lines:
  - `std-codemod: log bin/lib identical=0 differs=1 nested=0 multiple=0 shadow=0 unresolved=0 no-form=0 written=0`
  - `std-codemod: say bin/lib identical=0 differs=2 nested=1 multiple=0 shadow=0 unresolved=0 no-form=0 written=0`
- Second pass (dry run): the same 2 lines, and `written=0` for every helper and dir.

## Files not changed, and why

| Status | File | Reason |
|---|---|---|
| `differs ... fallback` | `bin/lib/review-disprove.sh:443` (log) | The body calls `mc_log`, else prints to stderr. std `log` appends to `$LOG`. |
| `differs ... fallback` | `bin/lib/stale-build-pr.sh:63` (say) | The body is `:` (a silent no-op). std `say` appends to `$LOG`. |
| `differs` | `bin/lib/cadence-backstop.sh:90` (say) | It writes to `$H/logs/cadence-backstop.log` and returns 0. |
| `nested` | `bin/lib/pool-tick-batch.sh:92` (say) | An indented definition inside a function, no guard. |

STAMP and die: no definition in these dirs.

## Tests

- `tests/std-codemod-fallback.bh-10698-test.sh`: the fallback rules on fixtures.
- `tests/std-log-bin-lib.bh-10698-test.sh`: the repo state of these dirs.
