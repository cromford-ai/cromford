# BH-12037: CI log reads work on a gh that refuses `--allow-escape-sequences`

Doc: GH-REST, FLY-POOL

## Cause

The lane machines (`lane-run`, `lane-run-mk`) had gh 2.45.0 from the Ubuntu
package. It refuses `--allow-escape-sequences` with `unknown flag:
--allow-escape-sequences`, rc 1, and sends no request. `gh_rest` and
`gh_ci_api` sent stderr to `/dev/null`, so the refusal read as a network fault.
Mr Red's proof row then ended `read-log <id> rc=75`.

## Change

- `gh_rest` (`bin/lib/gh-rest.sh`) and `gh_ci_api` (`bin/lib/gh-ci-read.sh`)
  repeat the call one time without the option. They do this only when the option
  was passed, gh failed, and one whole stderr line is the refusal text.
- A network fault, an HTTP error and any other refusal are not repeated. A call
  without the option is unchanged.
- The refused try reaches no server. One `gh_rest` read still writes 1 ledger row.
- In `gh_ci_api` the App token rung and the PAT rung also leave the option out.
- `fly/lane-run.Dockerfile` bakes gh from the row `bake.gh.version` with the
  pool image's `bake-gh` block. The apt list has no `gh`.
- The same file read flyctl's checksums from `checksums.txt`, which is 404. It
  now reads `flyctl_<v>_checksums.txt`, as `fly/Dockerfile` does.

## Operator step

Build the lane-run image with the command in `fly/lane-run.toml`. It now needs
`--build-arg GH_VERSION`. The code part works on the old image.

## Check

`tests/gh-old-escape-flag.bh-12037-test.sh`. On a lane machine: a `mr-red`
culprit run whose action row does not end `read-log`.
