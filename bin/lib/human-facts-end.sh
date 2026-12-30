# shellcheck shell=bash
# bin/lib/human-facts-end.sh — the end-condition sweep. Owner: BH-11922.1. A
# no-op until that ticket lands. bin/human-gate-sweep.sh calls hfe_tick once
# per tick, after its facts step. Sourced, never run.
hfe_tick() { return 0; }
