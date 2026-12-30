# shellcheck shell=bash
# bin/lib/human-gate-defaults.sh — the topic and the default of a human gate.
# Owner: BH-11922.1. No-ops until that ticket lands. hg_ask
# (bin/lib/human-gate.sh) calls both before its POST, for the lanes plan,
# tackler and needs-human. Sourced, never run.
#   hg_topic <reason> <question>
#     a topic that replaces the gate's reason, or `none`
#   hg_default <repo> <key> <lane> <reason> <question> <recommended> <old default>
#     the default answer
hg_topic() { echo none; }
hg_default() { printf '%s' "${7:-}"; }
