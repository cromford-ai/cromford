#!/bin/bash
# shellcheck shell=bash
# bin/lib/gate-ledger.sh — the gate rows in the `ledgers` table (BH-11938).
# Sourced, never executed. It runs bin/jobs-client.sh of $HARNESS.
#
#   gl_put <kind> <key> <status> <detail>   rc 0 stored, rc 1 not stored
#   gl_rows <kind>   one JSON object per row: key, status, detail (the stored
#                    text), updated_at; newest first. rc 0 only when every page
#                    was read. A failed call, a body with no `ledgers` array, a
#                    row with no key or updated_at, or a cursor that does not
#                    move back is rc 2 with nothing on stdout: a partial list
#                    is never printed. No row is rc 0 with nothing on stdout.

gl_put() {
  [ -n "${HARNESS:-}" ] || return 1
  "$HARNESS/bin/jobs-client.sh" ledger-put "$1" "$2" "$3" "$4" >/dev/null 2>&1 || return 1
}

gl_rows() {
  local before="" bkey="" page cur all=""
  [ -n "${HARNESS:-}" ] || return 2
  while :; do
    # 1000 is the worker's own page cap (routes/ledger.js), not a limit of this
    # list: the loop ends only at an empty page.
    page=$("$HARNESS/bin/jobs-client.sh" ledger-page "$1" 1000 ${before:+"$before" "$bkey"} 2>/dev/null) || return 2
    # The cursor of this page, or an error when the page cannot be used.
    cur=$(jq -r --arg b "$before" --arg k "$bkey" '
      .ledgers | if type != "array" then error("no ledgers array") else . end
      | if all(.[]; (.key | type) == "string" and (.updated_at | type) == "string") then . else error("bad row") end
      | if length == 0 then "" else .[-1]
          | if $b == "" or [.updated_at, .key] < [$b, $k] then "\(.updated_at)\t\(.key)" else error("the cursor did not move") end
        end' <<<"$page" 2>/dev/null) || return 2
    [ -n "$page" ] || return 2
    [ -n "$cur" ] || break
    all+=$(jq -c '.ledgers[] | {key, status, detail, updated_at}' <<<"$page")$'\n' || return 2
    before="${cur%%$'\t'*}"; bkey="${cur#*$'\t'}"
  done
  # Newest first, so the first of two rows with one key is the current one.
  printf '%s' "$all" | jq -cn 'foreach inputs as $r ({}; .new = (.seen[$r.key] | not) | .seen[$r.key] = true; select(.new) | $r)'
}
