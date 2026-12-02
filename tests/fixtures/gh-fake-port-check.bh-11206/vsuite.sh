#!/bin/bash
# fixture suite (BH-11206): prints data/<name>.txt (@ROOT@ = the repo root),
# sleeps data/<name>.sleep seconds, exits data/<name>.rc (default 0).
f="$(dirname "$0")/data/$(basename "$0" .sh)"
r=$(cd "$(dirname "$0")/.." && pwd)
[ -f "$f.sleep" ] && sleep "$(cat "$f.sleep")"
[ -f "$f.txt" ] && sed "s#@ROOT@#$r#g" "$f.txt"
exit "$(cat "$f.rc" 2>/dev/null || echo 0)"
