# tests/lib/fake-flow-world.d/9.sh: fake-world additions for the diagnosis (#9958).
# owner: BH-9924.9
#   ffw_fake_agent_call <h> <answer-file|-> [rc]   <h>/bin/agent-call.sh: each
#                  call is one line in $T/ffw-agent-call.log (`$*`, then
#                  fp=<AGENT_CALL_FP> lane=<AGENT_CALL_LANE>
#                  notools=<AGENT_CALL_NO_TOOLS> claimed=<n>, where n is the
#                  count of flow_actions rows in outcome `claimed` for the
#                  decision key of the fp AT CALL TIME), the prompt is kept in
#                  $T/ffw-agent-prompt.<n>.txt, the answer file (or nothing for
#                  `-`) is copied to arg 5, and the exit code is rc (default
#                  0). No model, no network outside 127.0.0.1.
#   ffw_model_route <role> <model|->   the hub ladder of <role> becomes one
#                  row at position 0 (runner claude) with a fixture model
#                  name, never a vendor id; `-` deletes the role's rows (no
#                  route; the seed fragment seeds flow.diagnose).
ffw_fake_agent_call() {
  local h="${1:?harness}" ans="${2:?answer-file or -}" rc="${3:-0}"
  mkdir -p "$h/bin"; [ -f "$T/ffw-agent-call.log" ] || : > "$T/ffw-agent-call.log"
  cat > "$h/bin/agent-call.sh" <<EOF
#!/bin/bash
# fake agent-call (tests/lib/fake-flow-world.d/9.sh): no model, no network
n=\$(( \$(wc -l < "$T/ffw-agent-call.log") + 1 ))
dk="\${AGENT_CALL_FP#flow-diagnose:}"
c=\$("$FFW_REAL_CURL" -sS -X POST "$FFW_BASE/__sql" -d "\$(jq -nc --arg k "\$dk" '{sql:"SELECT COUNT(*) AS n FROM flow_actions WHERE decision_key=? AND outcome=?", params:[\$k,"claimed"]}')" | jq -r '.rows[0].n // "?"')
echo "\$* fp=\${AGENT_CALL_FP:-} lane=\${AGENT_CALL_LANE:-} notools=\${AGENT_CALL_NO_TOOLS:-} claimed=\$c" >> "$T/ffw-agent-call.log"
p="\${6#@}"; [ -f "\$p" ] && cp "\$p" "$T/ffw-agent-prompt.\$n.txt"
if [ "$ans" = - ]; then : > "\$5"; else cat "$ans" > "\$5"; fi
exit $rc
EOF
  chmod +x "$h/bin/agent-call.sh"
}
ffw_model_route() {
  ffw_sql "DELETE FROM model_routes WHERE role=?" "$1" >/dev/null
  [ "$2" = - ] && return 0
  ffw_sql "INSERT INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at) VALUES ('hub', NULL, ?, 0, ?, 'claude', 'fixture', ?)" \
    "$1" "$2" "${FFW_NOW_ISO:-2026-11-01T00:00:00Z}" >/dev/null
}
