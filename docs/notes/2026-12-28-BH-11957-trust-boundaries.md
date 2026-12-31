# BH-11957: a comment, a branch and an agent stage are not trusted by default

Doc: OPERATING, MERGE-CONDUCTOR, MERGIFY

One rule covers every change: a read that failed, is missing or does not parse is "not passed".
It is never "passed" and never "zero".

## What changed

| findings | before | now |
|---|---|---|
| F116, F119 | any commenter could lift a HOLD, and any commenter could hold a PR | a lift, a done word and an ABANDON need a trusted author, and so does a HOLD on a PR (`bin/lib/comment-trust.sh`, `bin/lib/hold.sh`) |
| F34 | two stacked pax headers got a tar member past the snapshot allow-list | the snapshot is unpacked to a staging dir, each real file is checked, then copied (`bin/lib/lane-run-inputs.sh`) |
| F37, F101 | Mergify accepts a verdict status by its name only | `vs_publish` also writes `merge-verdict`, and `bin/main-ruleset.sh` pins it to our App in a GitHub ruleset |
| F84, F281, F94, F241, F80, F496 | PR scripts ran as root beside the env files | `bin/lib/unpriv-run.sh`: another user, a snapshot, a clean environment, own namespaces |
| F240, F93, F293, F294 | the gate, the verdict files and the pushed sha came from the branch | the harness's own gate runs, a lens needs a ledger row, the final round decides, and the recorded sha is pushed |
| F78, F318, F47, F493 | a check container and a preview build could write to the box or to production | no hard links, an unprivileged container, reserved aliases refused, one hand-over of the build tree |
| F223, F329 | a stage with no egress row had no fence, and a fenced stage could edit the harness | guarded stages are fenced by default, and `bin/egress-enter.sh` makes the harness and system dirs read-only |
| F140 | a comment marker hid the rest of the line from the merge-gate checks | only a whole-line comment is dropped, and `secret-literals` reads every added line (`bin/checks-run.sh`) |

## Who is trusted

Our own App, an OWNER, MEMBER or COLLABORATOR, or a login with write access. The permission read is
made only for a CONTRIBUTOR or an absent association, once per login. A failed read is "not trusted" for a
word that lifts. For a word that stops work (HOLD on a PR, ABANDON, a human fix) it makes the answer `unreadable`, rc 2, never clear.
Any person can still place a HOLD or a NEEDS-HUMAN on a ticket. In-app board rows keep their old rule.
A held answer names the newest ignored lift: ` (ignored RESUME by <login>)`. A clear answer has no
suffix, because its readers parse it. `issue_comments.author_association` keeps the value that GitHub
sent, so a read of the stored thread makes no permission read.

## Triage in the fence

The output path does not decide if a guarded stage is fenced. Triage writes to `logs/`, and the review
lanes, the lander and the responder write to `logs/` or a temp file. Their `egress-state.txt` and
`egress.log` are in `logs/egress/<stage>/<yyyymmdd>/`, for 14 days (`EGRESS_LOG_KEEP_DAYS`, row
`lib.egress.egress_log_keep_days`).

A triage session starts builds with `run-build.sh`. A build must not run on the session's host list and
must not end with the session. So inside the fence `bin/run-build.sh` files a request, and
`bin/lib/egress-launch.sh` starts the build outside. A request holds a project, a ticket id, a KEY, and
optionally `STACK_BASE` and `STACK_PARENT_PR`. Each value must match a strict pattern, and a session of
one project can ask for that project only. Look for `FENCED-LAUNCH` in `logs/<project>.log`. The build's
output is in `logs/<project>.<key>-build.out`.

Triage also reaches the hosts of `JOBS_URL`, `CONSOLE_URL` and `LOCKS_URL` from the box env, because its
scripts write alerts and queue rows there and its prompts take the cross-harness ticket lock. Each script that the triage prompts name gave the same result with the env
dir hidden. Only the count of running builds differed: `bin/count-builds.sh` now reads the list that the
relay keeps.

## rc 125

`upr_run` answers 125 when it could not isolate the command, and then the command did not run. Each
caller records could-not-run. There is no fallback to root and no off switch. `UPR_USER` (default
`nobody`) comes from the box env only.

## The operator step

A repo admin runs `bin/main-ruleset.sh apply` on the hub with their own `GH_TOKEN`, then `check`.
`apply` refuses while no queued PR carries `merge-verdict`, because then no PR could merge. Until a
person runs it, GitHub enforces nothing and `ci.verdict_pinned` does not read `pass`. An App token
reads 75 (unreadable) on a good ruleset.

## Limits

- The typecheck in the PR stage (`bin/lib/rb/pr.sh`) is still a root run. BH-11958 owns that file.
- `sp_install`, `mc_regen_generated`, `bin/lib/prepr-gate.sh` and `bin/lib/fixround-closure-lint.sh`
  still run branch code as root.
- `merge-verdict` trusts the two verdict statuses by name. A builder token that can write a status
  could forge `harness-verdict` until the token loses that permission (BH-11960).
- `lens_checkpoint` rows are written with the box's `HARNESS_SECRET`, and an agent session has that
  variable in its environment. A session that writes a row for its own head could still skip a lens.
- `bin/lib/ci-local-verify.sh` and `bin/blocked-resolver.d/bh-8339-pr-record.sh` start the branch's copy
  of `bin/ci-local.sh` as root. The installed copy isolates each step; an edited branch copy may not.
- A stage is root inside the fence. An unprivileged agent user is a separate ticket.
- `alert-triage` and `medic` run unfenced. They repair boxes over ssh as root, and a host list cannot
  hold that. Each has an explicit seeded `off` row (`egress.stage.triage.hosts.<lane>`). A person can
  delete the row or replace it with a host list to fence the lane.
- A fenced triage session cannot open an attachment on a host that is not in its list, and cannot ssh
  to another box. `watchdog-responder` is fenced, so it sees the builds of its own box only.
- A fenced session cannot open a database connection. `prompts/project-2.md` names a `psql` read of a
  Loom transcript: that read fails, and the video context of the ticket (docs/VIDEO-CONTEXT.md) has the words.
- `api.atlassian.com` is not in the triage row. Add it before a project-10 project starts again.
- With no settings cache the two `off` rows cannot be read, so `medic` and `alert-triage` are fenced until
  it is back and cannot use ssh.
- With a settings cache that is missing or has no row, a stage gets the built-in list. Triage then cannot
  read an in-app board until the cache is back. One alert a day says so.
- Inside an agent session's own fence, `upr_run` makes a user namespace first. In 1 of about 145 runs of
  the `unpriv-run` suite its probe answered "cannot start a PID namespace" on a busy machine. The cause is
  not known. The result is could-not-run, never a run as root. A box and CI use the direct path.
- A `run_check` command that needs root, or that writes to `.git`, now fails.
- `bin/checks-run.sh` reads an added line that starts `++ b/` as a file header. This is older than this
  ticket. A line inside a multi-line string that starts with `/*` or `<!--` still opens a comment block,
  up to its close or the end of the hunk.
- `bin/merge-sweep.sh` and `bin/lib/mc/classify.sh` still drop a line that starts with a comment
  marker before their red-flag scan.

## Tests

Each suite is named `bh-11957`: `hold-author`, `lane-run-inputs-pax`, `main-ruleset`, `unpriv-run`,
`pr-code-callers`, `review-custody`, `check-preview-isolation`, `egress-default`,
`checks-comment-lines`, and `worker/jobs/test/issue-comment-association.bh-11957.test.js`.
