# BH-9977 — Claude CLI pin follow-ups

Follow-ups to the BH-9911 pin (`bin/lib/claude-cli-pin.sh`,
`bin/claude-cli-pin.sh`, `bin/claude-cli-smoke.sh`).

## T0: does headless `claude -p` update itself?

Proof method: a static read of the installed bundle
`/usr/local/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe` with
`grep -a` and a byte search. No `claude -p` call was made to the vendor. The
box's own install was not changed.

headless proof: bundle 2.1.336 (BUILD_TIME 2026-12-03T04:26:24Z, GIT_SHA ad4c1fe6) — headless `claude -p` does not update itself; the background auto-updater runs only in the interactive REPL. Verdict: does not update (static bundle read, not a live run).

Evidence (minified names are of this bundle only):

- (a) The guard. The background updater is three Ink components: `Ar`
  (package manager), `gn` and `hn` (npm and native; `hn` emits
  `tengu_native_auto_updater_start` and calls the install function `Lin`). A
  chooser component `Awn` mounts one of them. `Awn` is mounted in two places
  only: the REPL prompt footer (`CO`, with `atPrompt:!0`) and the session
  roster view (`Bu`). Print mode renders neither, so no update check starts.
  Each component first checks `if(oIt())return` (updates disabled) and then
  the throttle `iFn()` (`lastAutoUpdateCheckAt`, 300000 ms).
- (b) The env check is truthy. `function Ebo(e=!1){return mC(Pe(process.env.DISABLE_AUTOUPDATER),e)}`
  and `mC` returns `{type:"env",envVar:"DISABLE_AUTOUPDATER"}` when the parsed
  value is true. `oIt()` is `Ebo()!==null`. So "1" turns the updater off;
  "0" or no variable leaves it on.
- (c) The managed-settings drop-in dir. The bundle holds the strings
  `/etc/claude-code` and `managed-settings.d` ("this machine's managed
  settings files (managed-settings.json, managed-settings.d)").
  `applySafeConfigEnvironmentVariables` assigns the `policySettings` `env`
  block to `process.env` (`this.filterSettingsEnv(R,"policySettings")`), and
  `DISABLE_AUTOUPDATER` is in the safe-env set
  (`new Set([...GC,"DISABLE_AUTOUPDATER","DISABLE_UPDATES"])`). So a drop-in
  file `{"env":{"DISABLE_AUTOUPDATER":"1"}}` reaches `oIt()`. The single-file
  fallback (`managed-settings.json`) is not needed.
- (d) An explicit install still runs. `claude install <v>` (component `U`,
  `Lin(p,c,h,{isInstallCommand:!0})`) and `claude update` check only
  `r.DISABLE_UPDATES` ("Updates are disabled by your administrator"). Neither
  checks `DISABLE_AUTOUPDATER`. So `bin/cli-update.sh` can still install the
  pinned version with the variable set. Do not set `DISABLE_UPDATES`: it
  blocks the explicit install too.

Result: a headless lane does not move the version by itself. An interactive
session on a box (an operator at the REPL) does. `DISABLE_AUTOUPDATER=1`
while the pin is on closes that path and leaves `cli-update` working.

## Promote before watch (item 1)

`cron/lanes/784-claude-cli-pin.cron` runs `promote` at 04:37 and `watch` at
04:47. A canary that passed its soak is promoted before watch looks at npm.

`watch` replaces the canary version C with the newest release L only when:

1. C is empty, or C is not newer than the pin P, or
2. C is newer than P, L is newer than C, and the canary box has a red model
   step for C (`ccp_red_step`).

A green canary, or a canary in its soak, keeps its place ("canary C is not red
(soak or green) — no change"). A failed read of the smoke rows writes nothing.

## Forced runs (item 3)

`bin/claude-cli-smoke.sh --force` gives the run_id the suffix `-force`. No
column and no worker change.

`ccp_effective_rows` keeps only the rows from the newest COMPLETE forced run on
(all 5 `CCP_MODEL_STEPS` present). With no complete forced run, all rows count.
`ccp_red_step` reads those rows. `promote`, the smoke's "red is terminal" check
and the canary target use this one rule. So a red row, then a green forced run,
lets `promote` pass after the soak, and the hourly smoke runs again.

A forced run that was void before its last step is not complete. It does not
clear an earlier red.

## Void steps (item 3)

A failed smoke step is void, not red, when:

- `refused`: rc 74 to 79, or a line that starts `AGENT_CALL_REFUSED`.
- `vendor`: the `.class` file holds `class=transient(vendor)`,
  `class=transient(rate_limited)` or `class=account-exhausted`, or the output
  holds `API Error: 5xx`.

A void step writes no row, sends no alert and ends the run. Rows of earlier
steps stay, so a real red before it stays red. An empty run writes no pending
file and POSTs nothing. A timeout (rc 124, `class=transient(timeout)`) stays
red: 2.1.317 failed as a stdin timeout. The lane tick uses the same rule.

## Pinned-read outage (item 4)

With the pin on, a failed GET of `claude_cli.pinned_version` (worker outage)
holds the install. `ccp_pinned_version` prints nothing and returns 1.
`cli-update` sets `PIN_MODE=unknown` and does not touch claude.
`fly-image-build` exits FATAL before the deploy. `claude-cli-pin.sh` and the
smoke log "pinned version not readable" and do nothing. No row, or a value that
is not a version, still gives the documented fallback 2.1.330 (BH-7945).

## Red canary box (item 5)

`ccp_target_for` takes a 5th argument, canary-red. When the box is the canary
box and C has a red model step there, the target is the pin. `drift` computes
the red state once and does not warn for a canary box on the pin.

## Lane tick billing (item 6)

`bin/lane-probe.sh` bills `${LANE_PROBE_LANE:-claude-auth-check}`. The smoke
lane tick sets `LANE_PROBE_LANE=claude-cli-smoke`. An inherited
`AGENT_CALL_LANE` does not change the billed lane.

## Auto-updater drop-in (item 2)

While the pin is on, every box and the pool image hold
`/etc/claude-code/managed-settings.d/50-harness-cli-pin.json` =
`{"env":{"DISABLE_AUTOUPDATER":"1"}}`. Pin off: the file is removed (box) or
not written (image). Pin state unknown after an on read: the file stays.

- `bin/update-runners.sh`, block `# >>> claude autoupdater (BH-9977)`.
- `bin/bootstrap-machine.sh`, the same block.
- `bin/fly-image-build.sh` passes `--build-arg CLAUDE_DISABLE_AUTOUPDATER=1|0`;
  `fly/Dockerfile` block `# >>> claude-autoupdater` writes the file.

`~/.claude/settings.json` is not edited, so `bin/rules-drift-check.sh` stays
quiet. `claude install <v>` still runs with the variable set (T0 (d)).

## Operator: re-test a red version

A red canary box runs the pin, so the canary version C is not installed there.

1. On the canary box, install C by hand: `claude install <C>`.
2. Run `bin/claude-cli-smoke.sh --force` before 05:17 (cli-update puts the
   box back on the pin at 05:17).
3. If the forced run is complete and green, `promote` passes after the soak.

## Tests

`tests/claude-cli-pin.bh-9977-test.sh`, `tests/claude-cli-smoke.bh-9977-test.sh`,
`tests/cli-update-pin.bh-9977-test.sh`, `tests/fly-image-cli-pin.bh-9977-test.sh`,
`tests/claude-autoupdater.bh-9977-test.sh`. All use local fakes: 0 vendor calls.
