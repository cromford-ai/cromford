# Onboarding a repo

Adding a repo is one setting and one command. Getting good builds out of it
takes a little more: Cromford needs to know how your repo installs, tests and
builds.

## Add it to your settings

List the repo in `SELFHOST_PROJECTS` in your `selfhost.conf`, as
`name=owner/repo`. The name is lowercase letters, digits and hyphens. Separate
several with spaces. Run the dry-run again: with `SELFHOST_POOL=fly`, each
project gets its own build app and volume in the plan.

## Enroll it on the hub

```bash
bin/load-project.sh <owner/repo> --project <name> --box <box>
```

This needs a running hub. It adds the project to `fleet.conf`, renders its
prompt, commits and pushes to your fork, creates the `ai-build` label on the
repo, and sets up the box. Always pass `--box`. The script's header explains
its other flags.

To add a machine to the fleet, see [Adding a box](ADDING-A-BOX.md).

Enrolling builds nothing by itself. Cromford only acts on issues labeled
`ai-build`.

Per-project secrets and settings go in the project's own env file under
`/etc/harness/env/`. `env-templates/project.env.example` lists them, with a
line on what each is for.

## Wire browser QA

Browser QA is required. Without it, Cromford merges builds that no browser has
opened, and nothing fails to tell you. At the end of the enroll step,
`bin/load-project.sh` prints a `== browser QA ==` block with one line per
item. Each line is `ok`, `OWED: <fix>`, or `UNKNOWN` when the probe could not
run where you ran it. The items, in the order the block prints them:

1. **A `vercel.conf` row** for the project. Without it, preview QA never runs.
2. **A real prod URL** in `fleet.conf`, not `-`. Without it, post-merge prod
   QA never runs.
3. **A QA account**: `QA_TEST_USER_ID` and `QA_CLERK_SECRET_KEY` in
   `env/<name>.env` on the hub, and a role for the project in
   `state/qa-accounts.json`.
4. **A deploy kind that is not `none`**: the settings row
   `deploy.<name>.kind` is `github-deployment` (also the default when there is
   no row) or `smoke-only`. With `none`, prod smoke is off.
5. **Clerk accepts the prod origin**: `GET https://<fapi>/v1/environment` with
   `Origin: <prod url>` answers 200. The FAPI host comes from the publishable
   key on the prod sign-in page. A Clerk production instance refuses an origin
   it does not list (`origin_invalid`), and then no QA account can sign in.

To check again, run `bin/qa-wiring-check.sh <name>` on the hub. It never prints
a key value, only `set` or `UNSET`. The daily `qa-wiring-sweep` hub lane runs
the same check for every project. It sends one alert per project per day until
every line is `ok`.

Set up the Clerk test account:

1. Create a user with a password in the PRODUCTION Clerk instance of the app.
2. On the hub, record the user id under the project, with a role, in
   `state/qa-accounts.json`.
3. Put the same user id in `env/<name>.env` as `QA_TEST_USER_ID`.
4. Put the production Clerk secret key in `env/<name>.env` as
   `QA_CLERK_SECRET_KEY`. Keep the file at chmod 600.
5. Serve prod on a domain the Clerk instance allows. Do not use a
   `*.vercel.app` host.

If the project has no web UI, exempt it with the settings row
`qa_wiring.<name>.exempt=<reason>`. The check then prints `exempt: <reason>`
and the lane does not alert.

## What the repo needs

- **A `CLAUDE.md` at the root with a Verification Contract.** Add a
  `## Verification Contract` heading. The first fenced block under it is the
  command Cromford runs to check a build, for example
  `npm ci && npm run lint && npm test && npm run build`. Keep deploys out of it.
  This repo's own [CLAUDE.md](../CLAUDE.md#verification-contract) is a worked
  example. An `AGENTS.md` is read as context, but the verify command only comes
  from `CLAUDE.md`.
- **CI on pull requests.** Cromford's merge gate reads your checks, so a repo
  with no CI has nothing to gate on.
- **The `ai-build` label.** The enroll step creates it.
- **Optional: a CodeGraph index.** A repo with a `.codegraph/` directory gets a
  code graph pass before each plan. Without one, that pass is skipped.

## Study it first

```bash
bin/onboard-study.sh <repo-dir>
```

This reads a checkout and reports the install, test, build, lint and deploy
commands it found, a draft Verification Contract, a readiness grade, and any
deploy config. It calls no model and runs none of your repo's code. Its one
write is the `.codegraph/` index inside the checkout. Add `--json` for a
machine-readable report.

## The canary PR

After onboarding, the project is **held**: no ticket builds until a no-op PR
goes green in the repo's own CI. Three repos were onboarded with a
CI that was red on every PR and merged 0 of 16 PRs. The canary finds that
before the first ticket does.

- `bin/load-project.sh` (the `== onboarding canary ==` block) and the
  onboarding runner's `ready` station run `bin/onboard-canary.sh --hold <p>`.
  It writes the settings row `onboard.<p>.canary_gate=held` and opens one PR,
  `[harness] onboarding canary, do not merge`, from the branch
  `harness/onboard-canary-<yyyymmddhhmm>`. The PR's one commit writes
  `.harness/onboard-canary.md`.
- The hub lane `onboard-canary` reads the PR's check runs and commit statuses
  every 5 minutes. Then it writes the verdict to `onboard.<p>.canary`
  (`pending`, `green`, `red` or `no-checks`, with the head sha). Then it closes
  the PR unmerged and deletes the branch.
  - **green**: every check and status passed. The gate row goes to `released`
    and tickets build.
  - **red**: one check failed, or a check still ran at the timeout
    (`ONBOARD_CANARY_TIMEOUT_MIN`, default 60). The project stays held. One
    alert names the failing checks and the first error line.
  - **no checks**: the repo has no workflows and no status after
    `ONBOARD_CANARY_NOCHECK_GRACE_MIN` (default 10), or nothing reported at the
    timeout. The project stays held, and one alert says "no checks".
- While held, a build of the project answers
  `BUILD_DEFERRED onboard-canary held: <state> <sha12>` and the next tick
  offers it again (`bin/lib/rb/gates.d/onboard-canary.sh`). A project with no
  gate row is never held. If the gate row cannot be read, the build runs, with
  one log line: an outage of the settings store must not stop every build.
- A hold is never silent. A project held for `ONBOARD_CANARY_HELD_ALERT_HOURS`
  (default 24) with no override gets the alert `onboard-canary:<p>:held`. It
  stays open until a green canary or `--override` releases the project. The
  alert never releases the project by itself.

Commands (on the hub):

```bash
bin/onboard-canary.sh --status [<project>]   # <p> <gate> <state> <sha12> <pr-url> <at>
bin/onboard-canary.sh --start <project>      # run the canary again after a CI fix
bin/onboard-canary.sh --override <project> "<reason>"   # release a held project
```

Use `--override` only for a repo that cannot have CI. It writes the row
`onboard.<p>.canary_override=<reason>` and releases the gate. An empty reason
is refused.

Every Monday at 06:17Z the lane opens a canary for every fleet project
(`--weekly`). A red weekly canary writes an alert and does not hold the
project. To skip a project, set the row `onboard.<p>.canary_skip=<reason>`.
Log: `logs/onboard-canary.log`. Off: `bin/harness-ctl.sh off onboard-canary`.

### The builder gate

The canary proves the repo's own CI. The builder gate proves the harness's own
build steps on the pool image. A repo can be green in its CI and
still make every build `could-not-run`: no `node_modules`, a red Postgres
setup, a typecheck that runs out of heap.

- The first `--tick` after `--hold` queues one Fly pool row
  `OG-<yyyymmddhhmmss>` for the project. A weekly canary queues none.
- A pool machine clones the repo's default branch fresh and runs 4 steps, one
  at a time: install, typecheck, database setup, unit suite
  (`bin/lib/onboard-gate-job.sh`). It pushes nothing and comments nothing.
- Its answer is one line:
  `OGATE_DONE <sha40> install=<v> typecheck=<v> db=<v> unit=<v>`. Each `<v>`
  is `ok`, `off`, `fail:<rc>` (a red in the code) or `could-not-run:<name>`
  (a fault of the repo or box setup). A box failure is
  `OGATE_BOX_FAILED <name> <detail>`.
- The hub writes the settings row `onboard.<p>.builder_gate`
  `{state,sha,faults,red,key,at}`. `state` is `clean`, `red`,
  `could-not-run` or `off`. `off` means the project is not on the pool
  (no `flags/fly-pool-<p>`), and it is not alerted.
- `could-not-run` or `red` sends one alert, id
  `onboard-builder-gate:<p>:<key>`, that names every fault.
- A fault alerts. It does not hold the project. A green canary still releases
  the gate.

| Fault | Step | Cause |
|---|---|---|
| `install:install` | install | `npm ci` / `pnpm install` / `npm install` failed |
| `install:install-timeout` | install | past `ONBOARD_GATE_INSTALL_TIMEOUT_S` (900 s) |
| `<step>:enospc` | install, unit | "no space left on device" in the output |
| `typecheck:no-install`, `unit:no-install` | typecheck, unit | the install did not pass |
| `typecheck:typecheck-timeout` | typecheck | past `ONBOARD_GATE_TSC_TIMEOUT_S` (900 s) |
| `typecheck:typecheck-oom` | typecheck | exit 134/137, or "heap out of memory" |
| `db:pg-low-disk`, `db:pg-locale`, `db:pg-start` | database | the throwaway Postgres did not start (`POOL_TEST_POSTGRES=1`) |
| `db:pg-setup` | database | the setup row `POOL_TEST_SETUP_CMD` (`bin/lib/pg-test.sh`) failed |
| `unit:no-test-script` | unit | `package.json` has no `test:unit` and no `test` script |
| `unit:no-db` | unit | the database step did not pass, so the suite did not run |
| `unit:unit-timeout` | unit | past `ONBOARD_GATE_UNIT_TIMEOUT_S` (1500 s) |
| `box:<name>` | machine | `warm-up`, `no-lib`, `no-repo`, `no-default-branch`, `no-tmp`, `clone`, `low-disk` |
| `pool:timeout`, `pool:failed`, `pool:row-gone`, `pool:queue-refused` | hub | no answer in `ONBOARD_CANARY_BUILDER_GATE_TIMEOUT_MIN` (180 min), a failed or unknown row answer, the row is gone, the queue refused the row |
| `parse:<step>` | hub | the answer line had no readable value for that step |

A red typecheck or unit suite (`typecheck:2`, `unit:1`) is a red on the
default branch, not a fault: the state is `red`.

```bash
bin/onboard-canary.sh --builder-gate <project>   # run it again (or for an existing project)
bin/onboard-canary.sh --status <project>         # line 2: <p> builder-gate <state> <sha12> <faults|-> <at>
```

`--builder-gate` writes a request; the next `--tick` queues it. A run in flight
is kept. `--status` prints line 2 only when a record exists and is not `off`.

## Your first ticket

Start small: a copy change or a small fix you can check in a minute. Open it
with the `ai-build` label and say how you'll know it's right. If triage asks a
question, answer it in the thread. When the PR opens, read the plan and the
review before the code.
