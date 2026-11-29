# BH-10544: the onboarding canary runs the builder gate once on a pool machine

Doc: onboarding-a-repo

BH-9442 item 4. The canary (C0, #9490) proved only the repo's own CI. Now the
first `--tick` after `bin/onboard-canary.sh --hold <p>` also queues one Fly
pool row `OG-<yyyymmddhhmmss>` (ticket id = the key, meta `{kind:"onboard_gate",
slug, requested_at}`) for a project with `flags/fly-pool-<p>`.

- The pool machine (`fly/builder-runner.sh` arm, `bin/lib/onboard-gate-job.sh`)
  clones the warm clone's default branch and runs install, typecheck, database
  setup and the unit suite. It answers one line:
  `OGATE_DONE <sha40> install=<v> typecheck=<v> db=<v> unit=<v>`, or
  `OGATE_BOX_FAILED <name> <detail>`.
- `OG-*` is a non-build key everywhere the pool lists `CP-*`. The reap closes
  the row `done` with line 1. A stand-down or a dead machine closes it
  `failed`, never requeued. `bin/result-prefix-ok.sh` accepts `OGATE_`.
- The hub writes `onboard.<p>.builder_gate` `{state,sha,faults,red,key,at}` and
  sends one alert `onboard-builder-gate:<p>:<key>` for `could-not-run` or `red`.
  The record does not hold the project.
- New verb: `bin/onboard-canary.sh --builder-gate <p>...`. New `--status`
  line 2: `<p> builder-gate <state> <sha12> <faults|-> <at>`.
- Knobs (`catalog/lanes.d/onboard-canary.knobs.d/`):
  `ONBOARD_CANARY_BUILDER_GATE_TIMEOUT_MIN` (180),
  `ONBOARD_GATE_INSTALL_TIMEOUT_S` (900), `ONBOARD_GATE_TSC_TIMEOUT_S` (900),
  `ONBOARD_GATE_UNIT_TIMEOUT_S` (1500).
