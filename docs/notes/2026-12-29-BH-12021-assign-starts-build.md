# BH-12021: an assign starts the build, and one waiting job does not hold the queue

Doc: HOSTED-BOARD-AGENTS

## Cause

- `bin/fly-dispatch.sh` returned from the whole project when its picked job was in the client's court. One such job held every job behind it.
- An assign moves only `lastActivityAt`, like a lane comment. The self-write check absorbed it, and `--buildable` looked only at the newest comment. So an assign after a lane comment started nothing.
- A failed sync of the agent members failed the whole ticket read.

## Change

- `GET tickets/<id>` on a hosted board serves `buildRequestedAt`, the time a person assigned the builder agent that has the ticket. A lane's assign gives no field.
- `bin/triage-gate.sh`, `bin/gate-selfwrite.py` and `bin/triage-signal.py` read it. An assign by a person that is newer than the newest comment starts one round.
- A failed sync answers 200 with `agentsError: true`.
- Both picks of `bin/fly-dispatch.sh` skip a job that the gate refuses, for any reason and on every in-app board. A tick reads each ticket once and at most `FLY_DISPATCH_COURT_READS` tickets (default 10). The next tick goes on from there.
- The ticket page no longer asks for a comment when the assign starts the build.

No schema change. The worker and the box scripts can deploy in any order: with no field, the gate answers as before.
