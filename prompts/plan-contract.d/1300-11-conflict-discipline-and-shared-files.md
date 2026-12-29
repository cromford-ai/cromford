applies: always
## 11. Conflict discipline and `## Shared files` (BH-5269)

- Read the CONFLICT HOTSPOTS section of the project primer before choosing files. Those rows are the project's own weekly measurement.
- Prefer the seam to the hotspot: a new file to a shared list, a fragment directory to a registry, a module to a big script, a dated note to a changelog header, `scratch_install_closure` to a hand-written lib list.
- The plan carries a `## Shared files` section. One line per hotspot file the plan names: `- <path> — <reason>` (why this change must touch it, or "named only, not edited"). Write `None` when the plan names no hotspot.
- `bin/plan-gate.sh` reports a hotspot named outside that section and not listed in it (`SHARED_UNLISTED: <path>`, `PLAN_SHARED: unlisted`). It is a report, not a refusal (§10): the trace verdict and the exit code do not change.
- A plan that adds a helper function or a script carries a `## Reuse` section: one line per existing one you looked at, and why it does not fit (build-discipline D71).

