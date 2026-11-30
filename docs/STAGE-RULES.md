# Per-stage rule renders (BH-9048)

Every plan, execute and review session loads the full `rules/CLAUDE.md`. Most of
it does not apply to the stage. A stage render holds only the topics that apply
to one stage. Slice C0 added the front matter, the renderer and the lint. Slice
C1 (BH-10908) added the runtime switch. No project has the switch on yet.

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

## The runtime switch (C1, BH-10908)

`bin/agent-call.sh` calls `sr_resolve <stage> <project>` (`bin/lib/stage-rules.sh`)
one time per call. The result is the full `~/.claude/CLAUDE.md` (today) or the
stage render.

Knobs (settings rows, read from the box settings cache):

| row | value | default |
|---|---|---|
| `rules.stage_render.<project>.enabled` | exactly `1` turns it on. `true`, `yes`, ` 1`, `01` are off. | no row = off (no row is seeded) |
| `rules.stage_render.stages` | stages that may use a stage render, split by spaces or commas | seed and code fallback `plan review` |

A stage matches by whole word. Every miss gives the full file. Misses, in check
order: `no-settings`, `no-row`, `off`, `stage-not-listed`, `fleet-canon` (the box
canon is `state/prompts/_fleet/rules.md`), `render-failed` (no renderer, an old
renderer with no `--stage`), `not-a-render-stage` (renderer exit 2, unknown
stage), `render-empty`, `too-large` (over 131072 - 4096 bytes, the Linux
per-argument limit), `cache-write-failed`.

The render root is `$HARNESS`. The cache is `state/stage-rules/<stage>-<hash16>.md`:
the stage render plus the box `CLAUDE.local.md`, the same tail that
`sync-agent-rules.sh apply` puts on the full file. The hash covers
`rules/topics/*.md`, `bin/render-rules.sh`, `bin/lib/render-fragments.sh` and
`CLAUDE.local.md`. A cache hit runs no renderer. A write deletes the other
hashes of that stage.

What a session gets with a stage render:

- claude: the stage text goes first on the one `--append-system-prompt`, before
  the caller append, the iron laws and the advisor line. A settings file
  `state/stage-rules/exclude-<cksum>.json` = `{"claudeMdExcludes":[...]}` joins
  the `--settings` merge before the guard. It names
  `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/CLAUDE.md`, and `$HOME/.claude/CLAUDE.md`
  when that differs. If the exclude file cannot be written, the call uses the
  full file (`full exclude-failed`). A session never loads both or neither.
- codex, gemini, openrouter, fireworks, xai: `sync-agent-rules.sh render --file
  <stage file>`, the same header and footer. If that fails, the call uses
  `render` (`full render-file-failed`).
- grok: no change. It loads the full file by itself.

The `@RTK.md` import does not expand inside `--append-system-prompt`, so a stage
session has no RTK usage notes. The rtk hook still runs.

Record: with the knob on, each call writes one line to `$OUT.rules`:
`stage <stage> <hash12> <file>` or `full <reason>`. With the knob off it writes
nothing.

Turn it on for one project:

1. Set the row `rules.stage_render.<project>.enabled` to `1`.
2. Read `$OUT.rules` next to the stage outfiles of the next build.

Tests: `tests/stage-rules.bh-10908-test.sh` (fake CLIs, 0 vendor calls).
`tests/contract/claude-md-excludes.bh-10908.contract-test.sh` proves that the
real claude CLI honors `claudeMdExcludes`. It runs on main and nightly only.

## The next slice

- C2, A/B replay. Replay 20 recorded cromford tickets (plan and review),
  full rules against stage rules, on the same model route. Keep the switch only
  if verdict agreement is 90% or more and the stage run misses no always-BLOCK
  class that the full run found.
