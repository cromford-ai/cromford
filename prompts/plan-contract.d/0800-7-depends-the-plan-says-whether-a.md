applies: always
## 7. DEPENDS: the plan says whether a `Blocked-by` line is real (W2-G, 2026-09-14)

Decomposition sequences children with `Blocked-by: #N`, and everything downstream
has treated that line as an ORDER: the child waits for #N to close, or at best
stacks on #N's open PR. But the line is written once, by hand, before either
slice exists, and it over-declares. project-5's #666-#678 wave declares five
chain levels — at 60-75 minutes a level, five sequential hours of a box that is
otherwise idle — while several of those children share no files with their
parent at all. the operator, on being told the wave runs only as wide as its hand-written
Blocked-by lines: *"how do we do that by default?"*

So the line became a claim the harness checks (`bin/dep-verify.sh`), and the plan
is half the evidence.

- **A plan for a ticket whose body carries `Blocked-by:` lines MUST carry a
  `## Dependencies` section with one line per blocker**, each exactly
  `DEPENDS: #N hard — <reason>` or `DEPENDS: #N soft — <reason>`.
- **hard** = this slice imports, calls, extends or migrates on top of code `#N`
  adds; it cannot compile or run until `#N` lands. **soft** = ordering preference
  only — nothing here reads a symbol, table or route `#N` introduces.
- The call is made from the code the planner just read, never from the fact that
  somebody typed the line.
- **Missing, unreadable or absent is UNKNOWN.** What UNKNOWN does is the box's
  `DEP_UNKNOWN_MODE` (default `soft` since 2026-09-16: the child is released and
  the merge conductor rebases it if a real overlap surfaces; `hard` holds it like
  a hard verdict). Either way the line you write is the evidence that decides the
  pair for real, so say hard when it is hard: a wrong `soft` costs a build
  against a base that does not carry the code it needs.
- The other half of the evidence is mechanical and the plan does not get a vote
  on it: the child's `planned-files.txt` must be **disjoint** from the blocker's
  file set (its open PR's changed files, else its merged PR's, else the blocker's
  own pre-plan list), under the same overlap rule `bin/conflict-check.sh` and
  `bin/plan-overlap.sh` apply. Both halves, or the ticket waits.
- **The author's escape hatch outranks both**: `Blocked-by: #N (hard)` or
  `Needs: #N` in the issue body is hard with no verification at all. A split
  child gets exactly one of those and it is the contract chunk
  (`bin/run-decompose.sh`, BH-481): every sibling imports it, so that link is
  real and nothing second-guesses it.
- **A decomposed child's body already carries its `DEPENDS:` lines** — the filer
  writes one per sibling, `hard` with the symbol when the spec said this slice
  imports that sibling's code and `soft` otherwise. Carry them into the plan's
  `## Dependencies` section, and change one only when the code you just read
  says the filer was wrong. Say so in the plan when you do.
- `DEPENDS:` is deliberately not a `VALIDATE:`/`SATISFIES:` line and the section
  is not a task block — `bin/plan-gate.sh` scores neither, for the same reason
  `## Reproduction` is written the way it is in §5.

