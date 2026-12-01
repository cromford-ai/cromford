# BH-10104: remote-gate moves a run to a test-host machine with room; a pinned run reaches its pinned machine

Doc: REMOTE-GATE

## Why

- The test-host app runs several machines. An unpinned run landed where Fly sent it. When `rg_room` found that machine short after its sweep, the run was exit 125 ("Retry on another machine (TESTHOST_TARGET)"), and nothing tried the other machines.
- On openssh, `_rg_ensure_proxy` returned on any open `TESTHOST_PORT`. That proxy goes where it first went, so `TESTHOST_TARGET` and `TESTHOST_MACHINE` were ignored with no message.

## What changed

- `rg_room` prints one marker line `<RG_ROOM_MARK> <hostname> <free MB> <need MB>` on stdout before its exit 125, only when the job baked a non-empty mark. The client bakes a mark only for an unpinned run (no `TESTHOST_MACHINE`, empty `TESTHOST_TARGET`) with `REMOTE_GATE_MACHINE_FALLBACK=1`. The awk in `_rg_fly_bash` and a new filter in `_rg_remote_bash` (openssh, armed only) take the line out of the stream into a run-private file.
- The prep, run dir, upload and job are now one function, `_rg_attempt`. After a marked 125, `_rg_fallback` reads the machine list once (`flyctl machine list -a <app> --json`, bounded by `REMOTE_GATE_MACHINE_LIST_TIMEOUT_S`, `jq`), probes each other started machine with one small job (`ROOM <host> <free MB> <runs>`), orders the candidates (fewest runs, most free MB, lower id), prints one move line and runs `_rg_attempt` there. A race that leaves the new machine short tries the next one. No machine with room is exit 125 with one line that lists each machine and its free MB. An unreadable list is exit 125 with one line.
- The pool route (fly-ssh) reads the list with the route's own token and `FLY_ACCESS_TOKEN` unset. `pool-testhost-route.sh` does not change. The pool token's "app read" scope covers `machine list` (BH-8335 note); this was not checked against the live app here.
- Every prep prints `remote-gate: reached test-host machine <hostname>` as its first stderr line.
- A pinned openssh run asks a listening proxy for `hostname`. If the answer is not the pinned id, the run starts its own proxy on the first closed port in `TESTHOST_PORT+1 .. +REMOTE_GATE_PROXY_PORT_SCAN` and says so in one line. `TESTHOST_MACHINE` is now a pin on openssh too (target `<id>.vm.<app>.internal`). `_rg_cleanup` stops only the proxies this run started, each only while `ps` shows it as `flyctl proxy <P>:22`.
- Three knobs, each a fragment in `catalog/lanes.d/_lib.remote-gate.knobs.d/`: `REMOTE_GATE_MACHINE_FALLBACK` (1), `REMOTE_GATE_MACHINE_LIST_TIMEOUT_S` (20), `REMOTE_GATE_PROXY_PORT_SCAN` (20).
- The fallback code uses plain arrays, no `mapfile` and no associative arrays: a Mac's `/bin/bash` is 3.2.

## Not changed

- A pinned run, the knob at 0, and `--image-id` behave as before. Exit 125 still means "nothing ran". The tmpfs size, the machine count and size, and any queue or lock across callers are out of scope.

## Tests

- `tests/remote-gate-machine-fallback.bh-10104-test.sh` (F1-F6, K1, K2, J1, J2) and `tests/remote-gate-proxy-pin.bh-10104-test.sh` (P1-P6). Both run the real gate with fake `flyctl`, `ssh`, `rsync`, `nc`, `df` and `hostname`, and execute every composed job locally as the fake machine.
