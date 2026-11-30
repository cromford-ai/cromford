# prompts/plan-contract.d/ — the fragments of prompts/plan-contract.md

`prompts/plan-contract.md` is a committed render of this directory (BH-10696). Its registry row is
`catalog/splits.d/bh-10696-prompts.tsv` (extension `md`).

- A fragment is `NNNN-<slug>.md`, one `## ` section (cut only outside code fences). This README is
  not part of the render.
- Line 1 of each fragment is its header, and the render drops it. Every fragment here is
  `applies: always`: the PLAN stage reads the whole contract. The grammar is the one in
  `prompts/build-discipline.d/README.md`.
- Edit a fragment, then run `bin/render-split.sh --write prompts/plan-contract.md`, and commit
  both. Never edit `prompts/plan-contract.md` by hand: `bin/render-split.sh --check` and CI refuse
  the drift.
- The §10 operating lessons fragment is the one whose slug starts `10-`
  (`NNNN-10-operating-lessons-...md`). `bin/lesson-propose.sh` and `bin/lesson-measure.sh` find it
  by that slug and write it together with the render.
- A new section is a new fragment numbered between its neighbours (`1250-<slug>.md` goes between
  `1200-...` and `1300-...`).
