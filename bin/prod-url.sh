#!/bin/bash
# prod-url.sh <project> — echo the client-facing production base URL.
# The one source is the registry row (bin/fleet-conf.sh <project> prod: the D1
# registry in REGISTRY_SOURCE=db, else fleet.conf). A `-` (no prod) prints `-`.
# No row, no value or no reader is rc 1, no stdout, and one stderr line that
# names the project and the field (BH-10668: the builtin URL map is gone).
P="${1:?project}"
FC="$(dirname "$0")/fleet-conf.sh"
if [ ! -x "$FC" ]; then
  echo "prod-url: project $P has no prod: no $FC to read the registry" >&2
  exit 1
fi
"$FC" --require "$P" prod || exit 1
