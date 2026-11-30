applies: always
## 9. Rollout: the body convention (BH-816, 2026-09-19)

When the work is a sequence of waves that must land in order, a plan-writing
session emits ONE ticket in the shape below instead of filing N issues by hand
and labelling each one as the previous merges. The harness files one child per
wave, sequences them with `Blocked-by: #<n> (hard)`, and parks the master. No
model call is spent on the master: the waves are already written, and the
ordinary PLAN stage fleshes each child out when its turn comes.

```
## Rollout
### Wave: <title>
after: <title of an earlier wave>[, <title>]     (optional; omit for none)
<body: the wave's own Scope / Acceptance tests / QA screens / Out of scope>
### Wave: <title>
...
```

The shape the parser accepts:

- **`## Rollout` and `### Wave:` are case-insensitive.** Leading and trailing
  whitespace on the heading line is trimmed. `##Rollout` with no space is not
  the heading, and neither is a suffixed `## Rollout risk`.
- **HTML bodies are tolerated.** An in-app board stores `<h2>Rollout</h2>` and
  `<h3>Wave: …</h3>`; the detector strips tags before it looks, so the HTML
  body and the markdown one read the same (`fc_strip_fences` in
  `bin/lib/file-children.sh` maps `<h2>`/`<h3>` to `##`/`###` and drops the
  rest).
- **`after:` only as the first non-blank line of a wave.** It names earlier
  waves by title, comma-separated. A name that resolves to a later wave, to an
  unknown wave or to the wave itself is a refusal, not a guess.
- **Text above the `## Rollout` heading stays on the master** as its own
  description. Write the context there; write nothing below it that is not a
  wave.
- **A heading inside a fence or a code span is NOT a rollout.** Issue #816's own
  body documents this convention inside a fence, and that body must never arm
  the lane. `fc_strip_fences` drops fenced blocks of either marker, backtick
  spans, `<pre>` and `<code>` before `fc_has_rollout` looks for the heading, and an
  unterminated fence or span swallows the rest: a body we cannot parse
  confidently does not file issues on anyone's repo.
- **A blockquoted `> ## Rollout` is a quoted spec, not a declaration**, and does
  not arm the lane either.
- **A stray backtick in front of a raw `<pre>`/`<code>` hides what follows it.**
  The span runs to end of line, and the OPEN tag it would otherwise swallow is
  re-emitted, so the block stays open and everything after it is code. Write the
  waves above any such line, or close the span: a `## Rollout` under an unclosed
  backtick plus a `<pre>` is read as "not a rollout", and one inside an already
  open `## Rollout` section is `ROLLOUT_FAILED unterminated code block`.
- **A `<h2>`/`<h3>` tag inside the section must be the WHOLE trimmed line.**
  `body one <h3>Wave 2: b</h3> trailing` refuses with `mid-line heading tag`,
  because the detector counts it as a wave and the parser does not — that
  divergence used to file fewer waves than the author wrote, quietly. An inline
  tag in the text ABOVE `## Rollout` is prose and is fine.
- **The `after:` line is read strictly.** An indented (4+ space) `after:` is a
  code block, so it refuses with `indented after: line` rather than being
  honoured or dropped; `after:` with nothing after it refuses with `empty after:
  list`; and a name repeated in the list (`after: a, a`) counts once.

The wave count and the rest of the parse belong to `bin/run-rollout.sh`, which
the rollout slice of #816 adds: 2 to 12 waves, unique titles, no `## Rollout`
inside a wave body, and, on an in-app board, a board that advertises the
`dependencies` capability. Until that script is on a box, a `## Rollout` body
there is planned and built like any other ticket.

