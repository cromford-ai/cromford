# shellcheck shell=bash
# bin/merge-conductor.d/bh-10658-std-lock.sh — exports the std_lock_fd waits
# (BH-10658; rows in catalog/lanes.d/_lib.std-lock.json) once per tick, so the
# detached jobs this lane spawns inherit them. std_lock_fd itself comes from
# bin/lib/mc/load.sh (bin/lib/std/lock.sh). A tree without lib_env_apply sets
# nothing, and std_lock_fd uses its documented fallback of 30 s.
command -v lib_env_apply >/dev/null 2>&1 && lib_env_apply std-lock >/dev/null 2>&1
:
