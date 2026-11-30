applies: always
- **D8 Human steps ride in the PR body.** Any manual step (migration apply, env var, prompt push, republish) and any verification you could NOT run (no DATABASE_URL, suite unrunnable) appears verbatim in the PR body AND board comment as a named condition — a step mentioned only in the plan/log is dropped. A verification you could not run is a `[NOTE] not verified here` line, not a condition the review waits on (BH-7123).

