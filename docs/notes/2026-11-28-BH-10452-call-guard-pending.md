# BH-10452: a call-guard refusal with work pending is a failure

Doc: CALL-GUARD, STATE-STORES

## The gap

A triage tick on gate `RUN queue-pending` set no `AGENT_CALL_FP`, so the
call-guard used its fallback `-:<HEAD>:p<prompt sha>`. An unchanged queue
repeated that fingerprint. The third call in 24 h was refused with rc 74, and
`rt_cg_skip_log` logged it as `rc=skip` with a beat rc of 0. Ready work waited
and nothing said so (live 2026-11-11: project-6-os, project-8,
project-6, project-21).

## What changed

- `bin/lib/cg-pending.sh` (new, sourced): `cg_pending_hash`, `cg_box_health_vec`,
  `cg_fp_tag`, `cg_work_pending`, `cg_key_pending`, `cg_last_outcome`,
  `cg_pending_refused`, `cg_knobs_load`.
- `bin/lib/rt/launch.sh`: on `RUN queue-pending` the call carries
  `AGENT_CALL_FP=triage:<p>:q..:h..:p..`. A repeat refusal with a pending key
  logs `rc=74 :: call-guard refused with work pending`, beats rc 74, ticks the
  lane `failed`, posts one counter row and raises one deduped alert. With no
  pending key it stays `rc=skip` (BH-4120). The fingerprint export lives in
  `rt_launch`, not in the driver, because `tests/rt-split-layout-test.sh` keeps
  logic out of `bin/run-triage.sh`.
- `bin/triage-shard.sh`: the shard fp gains `:q..:h..`; a repeat refusal with a
  ready line for the key is the same failure; a repeat refusal after a
  could-not-read skip clears the stamp (`REARM_UNOWNED`).
- `bin/lib/triage-park.sh`: `triage_park_on_refusal` accepts `:` in the fp.
- `worker/jobs`: table `cg_pending_refusals`, `POST`/`GET /api/cg-pending-refusals`,
  retention 30 days, six settings rows.
- `bin/lib/ph-cg-pending.sh` + `bin/pipeline-health.sh`: detector `cgpending`.
- Knobs `CALL_GUARD_PENDING_FAIL`, `CALL_GUARD_PENDING_ALERT_S`,
  `TRIAGE_CG_AGE_BUCKET_S`, `CG_HEALTH_TTL_S` in `catalog/lanes.d/_lib.call-guard.json`.

## Verified by

`tests/call-guard-pending.bh-10452-test.sh`, `tests/call-guard-shard-infra.bh-10452-test.sh`,
`worker/jobs/test/cg-pending.bh-10452.test.js`.
