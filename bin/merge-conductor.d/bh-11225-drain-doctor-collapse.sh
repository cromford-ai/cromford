# shellcheck shell=bash
# bin/merge-conductor.d/bh-11225-drain-doctor-collapse.sh - THE DRAIN DOCTOR'S
# DAILY TABLE REPLACES THE PER-STATE STUCK PAGE (BH-11225, slice 1). Sourced by
# bin/merge-conductor.sh (the BH-7453 fragment block). It defines one function
# and sets no variable. mc_stuck_check (bin/lib/mc/classify.sh) calls it when it
# is defined; with this file absent the STUCK page is sent as before.
#
# mc_stuck_collapsed — rc 0 when the per-state STUCK page is folded into the
#   drain doctor's daily table (BH-11225): bin/drain-doctor.sh is installed,
#   its switch lane-off-drain-doctor (lane_switch: the row, else the file) is
#   not on, and its knob DRAIN_DOCTOR_COLLAPSE (row
#   lane.drain-doctor.drain_doctor_collapse, code fallback 1) is not 0. In a
#   subshell, so the libs it may source and the knobs it may export stay out of
#   the tick. Any failure keeps the page as before (rc 1).
mc_stuck_collapsed() {
  [ -x "$MC_H/bin/drain-doctor.sh" ] || return 1
  (
    command -v lane_switch >/dev/null 2>&1 || . "$MC_H/bin/lib/lane-switch.sh" >/dev/null 2>&1 || exit 1
    lane_switch lane-off-drain-doctor && exit 1
    if [ -z "${DRAIN_DOCTOR_COLLAPSE:-}" ] && command -v lane_env_apply >/dev/null 2>&1; then
      lane_env_apply drain-doctor >/dev/null 2>&1
    fi
    [ "${DRAIN_DOCTOR_COLLAPSE:-1}" != 0 ]
  ) 2>/dev/null
}
