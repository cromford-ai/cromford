# shellcheck shell=bash
# tests/lib/mergify-lanes-state.sh — the lanes state the committed .mergify.yml
# was rendered with (BH-10987, #11278). Sourced.
#
# The committed .mergify.yml is the render of
# config/mergify/repos/cromford.conf WITH the lanes switch (the settings
# row queue_partition.lanes, exported as MERGIFY_QUEUE_LANES by
# bin/mergify-sync.sh apply). CI never sets the env, so a plain `compare` with
# the env unset renders the row-off (serial) file, and the sync PR of the flip
# (row on: the parallel render) would be red on every suite that compares the
# committed file with the render. The switch itself is a live D1 row and is not
# in the tree; the committed file's own `merge_queue.mode` is the one record
# of the state it was made with.
#
# This does NOT weaken a compare: the file must still equal the WHOLE render
# of that state. A hand edit that adds or drops `mode: parallel` alone, or
# changes any other key, still differs from the render of the state it names
# (the scopes, the narrowed config/mergify paths, every other key).
#
# mergify_committed_lanes <yaml> — prints `on` when merge_queue.mode is
# `parallel`, `off` when merge_queue has no mode (serial). rc 0. Any other
# mode, a file that does not parse, or no PyYAML prints `unknown` and is rc 1;
# MERGIFY_QUEUE_LANES=unknown is refused by the template (compare rc 3), so a
# caller that compares with it can never read "in sync".
mergify_committed_lanes() {
  python3 - "$1" <<'PY' 2>/dev/null || { echo unknown; return 1; }
import sys, yaml
with open(sys.argv[1], encoding="utf-8") as f:
    doc = yaml.safe_load(f)
mq = doc.get("merge_queue") if isinstance(doc, dict) else None
mode = mq.get("mode") if isinstance(mq, dict) else None
if mode == "parallel":
    print("on")
elif mode is None:
    print("off")
else:
    sys.exit(1)
PY
}
