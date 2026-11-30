stages: plan execute fix

## Never edit a rendered file (BH-11027)

RENDERED FILES (BH-11027, 2026-11-30). A rendered file is made from a fragment dir. A build never edits it by hand. On 2026-11-29/30 one PR hand-edited `bin/pipeline-health.sh` while another PR split it into `config/pipeline-health.d/`. Each PR was green alone, and every merge batch that held both was red.
- Edit the fragment in the fragment dir, then run the render and commit both.
- The registry is the source of truth: every row of `catalog/splits.d/*.tsv` (`<render> TAB <fragment dir>/`, render with `bin/render-split.sh --write`), plus `rules/CLAUDE.md` (`rules/topics/`, `bin/render-rules.sh --write`), `.github/workflows/harness-ci.yml` (`config/harness-ci/`, `bin/render-ci-workflow.sh --write`) and `docs/PR-OWNERSHIP.md` (`docs/PR-OWNERSHIP.d/`, `bin/render-doc-sections.sh --write`).
- A plan names the fragment as the file to touch, and the render beside it.
- The rules-pack component `render-hand-edit` (`bin/render-hand-edit-lint.sh`) makes a PR red when it changes a render but no file in its fragment dir.
