# The closed-ticket sweep reads an issue through the lane's own function (BH-11903)

Doc: FLY-POOL

- What changed: `config/fly-pool.d/1200-hold-cache.sh` has a new function,
  `pool_hold_issue_read <n>`. It reads one issue with the hold read's cut
  (`POOL_HOLD_READ_TIMEOUT_S`, fallback 45). The sweep in
  `bin/lib/pool-closed-ticket.sh` calls it.
- Why: the lib set `POOL_GH_READ_TIMEOUT_S` itself (BH-11869). Only the fly-pool
  lane script and its fragments may set that knob (BH-7436, BH-8581), so the lint
  was red on main.
- What did not change: the lint, the path, the token, the cut and the sweep's
  answers. The other GitHub reads of the tick keep their own cut.
- Check: `bash bin/lane-scoped-knob-lint.sh .` gives rc 0 and no output.
