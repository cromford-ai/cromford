<!-- source: assumed, the backtick-create entry-line format bin/lib/plan-diff-bind.sh parses -->
# Plan: BH-9901 fixture

## Files to touch

- `bin/y.sh` (create)
- `tests/y.sh` (create)
- `bin/x.sh` (edit)

## Verify

- `bash tests/fx.sh`
