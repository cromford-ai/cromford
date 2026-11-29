# Per-stage rule renders (BH-9048)

Every plan, execute and review session loads the full `rules/CLAUDE.md`. Most of
it does not apply to the stage. A stage render holds only the topics that apply
to one stage. This doc covers slice C0: the front matter, the renderer and the
lint. No lane reads a stage render yet.

## Front matter

Each `rules/topics/*.md` starts with two lines:

```
stages: plan execute review fix lead-review

## <the topic heading>
```

- Line 1 is `stages: <list>`. Line 2 is empty. The topic text starts at line 3.
- A word is `[a-z][a-z-]*`. Words separate by spaces, commas or both.
- `stages: all` puts the topic in every stage. `all` must stand alone.
- `bin/render-rules.sh` strips both lines before it composes. So `rules/CLAUDE.md`
  is the same bytes with or without the front matter.
- The renderer refuses (exit 3, file and line on stderr): an empty list, `all`
  with another word, a bad word, a non-empty line 2.
- A topic with no `stages:` line renders as `all`. On the real tree that is still
  red: `tests/rules-stages-lint.bh-9048-test.sh` requires the line on every topic.
- `Stages:` (capital S) is not front matter. A `stages:` line below line 1 is
  rule text and stays in the render.

Iron guardrails, claim discipline and review levels are `stages: all`.

## The stage set

The stage set is the sorted union of the words that the topics declare. `all`
is not a stage. Today the set is: triage, plan, execute, review, fix,
lead-review, orchestrator. A new word in one topic adds a new stage file. No
other edit is necessary. The preamble (`00-intro.md`) is in every stage render.

Membership is by whole word: `review` does not match `lead-review`, and `fix`
does not match `fix-round`.

## The renderer

| command | what it does |
|---|---|
| `bin/render-rules.sh` | prints `rules/CLAUDE.md` |
| `bin/render-rules.sh --stage review` | prints the review render; an unknown stage is exit 2 |
| `bin/render-rules.sh --write` | writes `rules/CLAUDE.md` and `rules/stages/<stage>.md` for every stage, and deletes any other `rules/stages/*.md` |
| `bin/render-rules.sh --stage review --write` | writes `rules/stages/review.md` only |
| `bin/render-rules.sh --check` | compares `rules/CLAUDE.md` and every PRESENT stage file |
| `bin/render-rules.sh --stage review --check` | compares `rules/stages/review.md` (a missing file is drift) |

`--check` prints `DRIFT <path>` for a stale file, `ORPHAN <path>` for a stage
file outside the set and `TRACKED <path>` for a stage file in git. Each is exit 1.
A render failure under `--check` is exit 2.

## Stage files are not in git

`rules/stages/.gitignore` holds `*.md`. A stage render is a pure function of
`rules/topics/`, and seven committed renders would be seven more files that
every rules PR must regenerate. So CI checks `rules/CLAUDE.md` (committed) and
the lint, and a box or a builder that ran `--write` gets the stage files checked
too. A reader must get a stage render from `bin/render-rules.sh --stage <s>`, or
from a file that `--write` made on that box. It must never assume a committed
copy.

## The next slices

- C1, runtime switch. A resolver picks the stage render for an agent session
  when the knob is on, else the full `~/.claude/CLAUDE.md`. Knobs (settings
  rows): `rules.stage_render.<project>.enabled` (default 0) and
  `rules.stage_render.stages` (the stages that may use a stage render; the code
  fallback names the row).
- C2, A/B replay. Replay 20 recorded cromford tickets (plan and review),
  full rules against stage rules, on the same model route. Keep the switch only
  if verdict agreement is 90% or more and the stage run misses no always-BLOCK
  class that the full run found.
