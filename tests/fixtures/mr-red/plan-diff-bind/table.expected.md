<!-- source: assumed, the table entry-line format bin/lib/plan-diff-bind.sh parses -->
# Plan: BH-9901 fixture

## Files to touch

| File | Change | Why |
|---|---|---|
| `bin/y.sh` | create | the helper |
| `tests/y.sh` | create | its suite |
| `bin/x.sh` | | |

## Verify

- `bash tests/fx.sh`
