applies: always
## 8. Documentation: a dated note, not the monolith (BH-476, 2026-09-18)

"Document it" used to mean "append a paragraph to the doc this touches", and five docs absorbed it: `docs/MERGE-CONDUCTOR.md` was edited in 18 of the 100 PRs merged 2026-09-13..15, `docs/BUILD-CONCURRENCY.md` in 14, `docs/RUN-BUILD-GRAPH.md`, `docs/OPERATOR-SETUP.md` and `docs/EVENTS.md` in 9 each. They hold 5,625 lines between them, most of it dated prose about changes, and on 2026-09-16 nine of seventeen cromford builds were deferred on file overlap in exactly those files. Two builds documenting two unrelated things collided on the same paragraph boundary.

- **One change, one new file:** `docs/notes/<YYYY-MM-DD>-<KEY>-<slug>.md` — the date the change was made, the ticket key, and 2-5 lowercase hyphenated words. It says what changed, why, and which rule, state or command it touches, and it carries a `Doc: <NAME>[, <NAME>]` line naming the contract docs it belongs to (no tag line is legal; the note lands under `untagged` rather than being dropped).
- **The note is in the plan's file list**, like any other file the build writes. A plan that says "document it" without naming the note file has not planned the documentation.
- **Never edited after merge.** A correction is a later note, not a rewrite of an old one. That is what makes notes conflict-free: no two builds ever hold the same file open.
- **`docs/notes/INDEX.md` is rendered, never hand-written** — it is a git-ignored render of `bin/render-doc-index.sh` (BH-8254), and every reader renders its own copy. A PR never commits it, and a plan must not add that step: the whole point is that one generated file stops being a merge surface on every build.
- **The five contract docs keep their stable text** — state tables, invariants, commands — plus the short Changes region pointing at the index. `guardrails/doc-monolith-edit` checks for exactly that — a PR that edits them outside the region without a `docs:` title — and fails it once armed in CI (the adoption PR is still to come); until then it is a review-blocker, so a plan that routes documentation into a monolith is planning a rejected build either way.

