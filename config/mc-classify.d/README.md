# config/mc-classify.d/ — the fragments of bin/lib/mc/classify.sh

`bin/lib/mc/classify.sh` (the merge-conductor classifier lib) is a committed render of
this directory (BH-10648, C1 #10663). Its registry row is
`catalog/splits.d/bh-10648-mc-classify.tsv`. The render has mode 644: the lib
is sourced by the merge conductor and its callers, not executed.

- The render is the `NNNN-<slug>.txt` files concatenated verbatim in LC_ALL=C
  name order. This README is not part of it.
- Many fragments are slices of a function body. One fragment alone is not
  valid bash and need not be; the render must pass `bash -n`. The `.txt`
  extension keeps them out of `*.sh` scans.
- Edit a fragment, then run `bin/render-split.sh --write bin/lib/mc/classify.sh`,
  and commit both. Never edit `bin/lib/mc/classify.sh` by hand:
  `bin/render-split.sh --check` and CI refuse the drift, and `--write` refuses
  to write over a hand-edited render (rc 4).
- A new block is a new fragment numbered between its neighbours:
  `2950-<slug>.txt` goes between `2900-...` and `3000-...`. Two PRs that each
  add a fragment then add two files and do not conflict.
- A fragment must be non-empty and end in a newline.

## How the fragments were cut

Each fragment starts at the first line of a comment block (a line that matches
`^ *# ` after a line that does not), once the fragment before it has 60 lines
or more. The slug is that comment line. The cut is deterministic.

## Re-cut (only when main moved before this split merged)

```bash
rm config/mc-classify.d/[0-9]*.txt
bin/render-split.sh --cut bin/lib/mc/classify.sh --min-lines 60 --at '^ *# '
bin/render-split.sh --check
```
