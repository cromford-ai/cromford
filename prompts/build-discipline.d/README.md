# prompts/build-discipline.d/ — the fragments of prompts/build-discipline.md

`prompts/build-discipline.md` (the builder rules D1 to D70) is a committed render of this
directory (BH-10696). Its registry row is `catalog/splits.d/bh-10696-prompts.tsv` (extension `md`).

- A fragment is `NNNN-<slug>.md`: one `## ` heading block or one `- **D<n>` rule. This README is
  not part of the render.
- Line 1 of each fragment is its header, and the render drops it:
  - `applies: always`: every stage gets the section.
  - `applies: <glob> <glob> ...`: a stage gets the section when one of its files matches one glob.
    Globs are separated by one space and match the whole repo-relative path. `**/` is zero or
    more directories, `**` is anything, `*` is anything inside one path segment, `?` is one
    character. `always` never shares the line with a glob.
- `bin/lib/rules-by-files.sh` reads the headers. EXECUTE gets the sections for the plan's files,
  REVIEW the sections for the diff, PLAN the whole render. The knob is `RULES_BY_FILES`.
- Edit a fragment, then run `bin/render-split.sh --write prompts/build-discipline.md`, and commit
  both. Never edit `prompts/build-discipline.md` by hand: `bin/render-split.sh --check` and CI
  refuse the drift.
- A new rule is a new fragment numbered after the last one (step 10), with `applies: always`.
  Its rule number is the next free `D<n>`; never renumber a rule. A machine writer (rule-miner,
  lesson-propose) never narrows a tag. A person narrows a tag in its own PR, and only when the
  rule really is about those files alone.
- A heading fragment carries the union of its rules' globs, or `always` when one rule under it is
  `always`.
