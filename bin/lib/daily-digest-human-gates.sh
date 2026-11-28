# shellcheck shell=bash
# bin/lib/daily-digest-human-gates.sh — BH-9581 (BH-9559 part B): the "Open
# questions for you" section of the daily digest. bin/daily-digest.sh sources
# it and appends the section to the rendered text, before the cut, so it rides
# the one existing send (bin/archie-tg-send.sh). No second channel. Doc:
# docs/human-gates/digest-and-replies.md.
#
#   dg_human_gates_section [now-epoch]
#     The section on stdout, or nothing:
#       - the kill flag, settings row human_gate.digest.enabled=0;
#       - GET /api/human-gates/open answered 404 (one note line);
#       - any other failure (one note line);
#       - no open gate.
#     Irreversible gates first, each with its age ("open 3d 4h") and the reply
#     line; then each defaultable gate with its recommended answer, its default
#     and deadline, and the one-tap reply `Gate g-<id> 1` (a needs-human gate: `Gate g-<id> done: <what you did>`, or `HUMAN-STEP-DONE: <what you did>` on the ticket) (bin/unblock-reply.sh
#     reads it). rc 0 always. `note` is the caller's note function when it
#     exists. Needs _jobs_req and setting_get (bin/jobs-client.sh, library
#     mode).

_dghg_note() { command -v note >/dev/null 2>&1 && note "$*"; return 0; }

# _dghg_age <now-epoch> <iso> — "3d 4h", "5h 12m" or "12m".
_dghg_age() {
  local t s d h m
  [ -n "${2:-}" ] || { printf '?'; return 0; }
  t=$(date -u -d "$2" +%s 2>/dev/null) || { printf '?'; return 0; }
  s=$(( $1 - t )); [ "$s" -ge 0 ] || s=0
  d=$((s / 86400)); h=$((s % 86400 / 3600)); m=$((s % 3600 / 60))
  if [ "$d" -gt 0 ]; then printf '%dd %dh' "$d" "$h"
  elif [ "$h" -gt 0 ]; then printf '%dh %dm' "$h" "$m"
  else printf '%dm' "$m"; fi
}

dg_human_gates_section() {
  local now="${1:-$(date -u +%s)}" flag f rc n more g id
  command -v _jobs_req >/dev/null 2>&1 || return 0
  f=$(mktemp "${TMPDIR:-/tmp}/dghg.XXXXXX") || return 0
  flag=""; command -v setting_get >/dev/null 2>&1 && flag=$(setting_get human_gate.digest.enabled 2>/dev/null)
  if [ "$flag" = 0 ]; then rm -f "$f"; _dghg_note "human-gates: kill flag human_gate.digest.enabled is 0; no section"; return 0; fi
  _jobs_req GET "/api/human-gates/open?order=digest" > "$f" 2>/dev/null; rc=$?
  if [ "$rc" = 2 ] && [ "${JOBS_HTTP:-}" = 404 ]; then
    rm -f "$f"; _dghg_note "human-gates: GET /api/human-gates/open answered 404 (not deployed yet); no section"; return 0
  fi
  if [ "$rc" != 0 ] || ! jq -e '(.gates | type) == "array"' "$f" >/dev/null 2>&1; then
    rm -f "$f"; _dghg_note "human-gates: GET /api/human-gates/open failed (rc $rc http=${JOBS_HTTP:-none}); no section"; return 0
  fi
  n=$(jq '.gates | length' "$f"); more=$(jq -r '.more // false' "$f")
  [ "$n" -gt 0 ] || { rm -f "$f"; return 0; }
  printf 'Open questions for you (%s%s)\n' "$n" "$([ "$more" = true ] && printf '+')"
  while IFS= read -r g; do
    id=$(jq -r '.id' <<<"$g")
    if [ "$(jq -r '.lane' <<<"$g")" = conductor ]; then
      # No answer lifts a conductor park (human-gate-release.d/conductor.sh):
      # the reply form is a note, and the line says what lifts it.
      printf -- '- %s %s (conductor, %s), open %s: %s Next step: %s. The park lifts when its cause changes. Note: `Gate g-%s <note>`.\n' \
        "$(jq -r '.repo' <<<"$g")" "$(jq -r '.key' <<<"$g")" "$(jq -r '.reason' <<<"$g")" \
        "$(_dghg_age "$now" "$(jq -r '.created_at' <<<"$g")")" "$(jq -r '.question' <<<"$g")" \
        "$(jq -r '.recommended' <<<"$g")" "$id"
    elif [ "$(jq -r '.gate_class' <<<"$g")" = irreversible ]; then
      printf -- '- %s %s (%s, %s), open %s, no default: %s Recommended: %s. Reply `Gate g-%s 1` or `Gate g-%s <your answer>`.\n' \
        "$(jq -r '.repo' <<<"$g")" "$(jq -r '.key' <<<"$g")" "$(jq -r '.lane' <<<"$g")" "$(jq -r '.reason' <<<"$g")" \
        "$(_dghg_age "$now" "$(jq -r '.created_at' <<<"$g")")" "$(jq -r '.question' <<<"$g")" \
        "$(jq -r '.recommended' <<<"$g")" "$id" "$id"
    else
      local dl reply; dl=$(jq -r '.deadline_at // ""' <<<"$g")
      # A needs-human pause lifts on a done answer, never on `1`
      # (human-gate-release.d/needs-human.sh posts the tagged HUMAN-STEP-DONE:
      # comment for it), or on a person's HUMAN-STEP-DONE: comment on the
      # ticket, which the sweep reads to close the gate.
      if [ "$(jq -r '.lane' <<<"$g")" = needs-human ]; then reply="Reply \`Gate g-$id done: <what you did>\`, or post \`HUMAN-STEP-DONE: <what you did>\` on the ticket"
      else reply="Reply \`Gate g-$id 1\`"; fi
      printf -- '- %s %s (%s): %s Recommended: %s. Default: %s at %s %s UTC. %s.\n' \
        "$(jq -r '.repo' <<<"$g")" "$(jq -r '.key' <<<"$g")" "$(jq -r '.lane' <<<"$g")" "$(jq -r '.question' <<<"$g")" \
        "$(jq -r '.recommended' <<<"$g")" "$(jq -r '.default_answer' <<<"$g")" "${dl:0:10}" "${dl:11:5}" "$reply"
    fi
  done < <(jq -c '(.gates | map(select(.gate_class == "irreversible"))) + (.gates | map(select(.gate_class != "irreversible"))) | .[]
                  | .question |= (gsub("[\\r\\n\\t]+"; " "))' "$f")
  rm -f "$f"
  return 0
}
