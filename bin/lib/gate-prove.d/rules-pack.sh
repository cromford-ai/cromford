#!/bin/bash
# shellcheck shell=bash
# bin/lib/gate-prove.d/rules-pack.sh — the runner for a registry row with source
# rules-pack and no cmd. Sourced by bin/gate-prove.sh.
# OWNER: BH-11939, the "examples for every gate" slice of BH-11927.
#
# gp_run_rules_pack <id> <example> <outfile>
#   Runs rules-pack component <id> on <example>, a path below the current
#   directory (the scratch copy), and appends its output to <outfile>. Returns
#   the component's exit code. PLACEHOLDER: 127, so the gate is could-not-run.
gp_run_rules_pack() { return 127; }
