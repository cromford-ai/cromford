# BH-11665 — pool gate could-not-run loops; call-guard refusals spawn plan machines

TK-696 ran 4 gate rounds with the same cause (`could-not-run: DATABASE_URL (suite rc 1)`),
and after the call guard refused EXECUTE it got 3 more plan machines. This change has three parts.

1. A soft env miss opens the PR (`bin/lib/prepr-verify.sh`, `pv_soft_cnr`).
   The last `HARNESS_EXIT:` line has the `sp_build_post` shape `could-not-run: <ENV>[, <ENV>] (suite rc N)`.
   For this line the gate does not retry on a clean state and does not hand off at the gate.
   The PR opens with a `## Pre-PR verify: could-not-run on the build box (CI decides)` section, and repo CI runs the suite.
   Row `run_build.verify.soft_cnr_to_ci[.<project>]` (seed 1; 0 = the old path).
2. A gate re-offer goes to the gate.
   - `ps_cap_keep_plan` reads the gate brief line `- stopped at stage: gate (`, so the published plan is kept.
   - `pcf_handover_due` skips EXECUTE for a gate directive (` lenses=`) on another tree only when the brief's
     `- gate-retry:` line names the directive tree and its work id equals the head's (the base moved, the work is the same).
     New work or an unknown work id still runs EXECUTE (BH-11583 N3).
   - The hub `CAP FORWARD` line now says what the next machine does.
3. A call-guard refusal of EXECUTE parks the key (`config/fly-pool.d/3370-bh-11665-cg-refused-park.sh`).
   The queue row is FAILED (`call-guard park: ...`), nothing is requeued and one alert per key and fingerprint goes out.
   Knob `POOL_CG_REFUSED_PARK` (row `lane.fly-pool.<p>.pool_cg_refused_park`, fallback 1; 0 = requeue as before).

Tests: `tests/prepr-soft-cnr.bh-11665-test.sh`, `tests/gate-handoff-match.bh-11665-test.sh`,
`tests/pool-cg-refused-park.bh-11665-test.sh`, `tests/pool-gate-dburl.bh-11665-test.sh`.
