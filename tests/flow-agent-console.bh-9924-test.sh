#!/bin/bash
# tests/flow-agent-console.bh-9924-test.sh — the FLOW section of the console
# Project page (BH-9958, BH-9924.10) against its verification-map entry.
#
# The behaviour is proved by node --test in
# console-ui/tests/flow-panel.bh-9924.test.js (F1-F7). This suite is the part
# the impact lane can see, and it keeps the map entry honest:
#   S1 each selector the entry names (data-testid="flow-panel", "flow-evidence",
#      "flow-actions", aria-expanded, tbl-expand) is in FlowPanel.js or in the
#      shared SortableTable.js; FlowPanel.js hands SortableTable an expand=.
#   S2 the entry names both coord routes and both worker routes.
#   S3 the checker is not blind: a FlowPanel.js copy with one testid removed
#      makes it report that selector.
#   S4 Project.js imports FlowPanel and mounts it once, in a FLOW Section.
#   S5 console-ui/src/lib/flow-api.js under node with a fake fetch: the two GET
#      paths (URL-encoded), 403 is AuthError, 500 is an Error with .status.
# Run from anywhere: tests/flow-agent-console.bh-9924-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

PANEL="$DIR/console-ui/src/screens/FlowPanel.js"
TABLE="$DIR/console-ui/src/ui/SortableTable.js"
PROJECT="$DIR/console-ui/src/screens/Project.js"
API="$DIR/console-ui/src/lib/flow-api.js"
ENTRY="$DIR/docs/verification-map/entries/flow-agent.md"
for f in "$PANEL" "$TABLE" "$PROJECT" "$API" "$ENTRY"; do
  if [ -f "$f" ]; then ok; else bad "missing $f"; fi
done
if [ "$FAIL" -ne 0 ]; then echo "flow-agent-console: $PASS passed, $FAIL failed"; exit 1; fi

# check_selectors <panel-file>: one "missing <needle>" line per selector the
# panel (or, for the table parts, SortableTable.js) does not carry.
check_selectors() {
  local panel="$1" id
  for id in flow-panel flow-evidence flow-actions; do
    grep -qF "data-testid=\"$id\"" "$panel" || echo "missing data-testid=\"$id\""
  done
  grep -qF 'aria-expanded=' "$panel" || echo "missing aria-expanded"
  { grep -q '[[:space:]]expand=\${' "$panel" && grep -qF 'class="tbl-expand"' "$TABLE"; } || echo "missing tbl-expand"
  grep -qF 'aria-sort=' "$TABLE" || echo "missing aria-sort"
}

# --- S1 ----------------------------------------------------------------------
for needle in 'data-testid="flow-panel"' 'data-testid="flow-evidence"' 'data-testid="flow-actions"' 'aria-expanded' 'tr.tbl-expand' 'th[aria-sort]' 'a[href^="/t/"]'; do
  if grep -qF "$needle" "$ENTRY"; then ok; else bad "S1 the entry does not name $needle"; fi
done
OUT=$(check_selectors "$PANEL")
if [ -z "$OUT" ]; then ok; else bad "S1 FlowPanel.js: $(printf '%s' "$OUT" | tr '\n' ';')"; fi

# --- S2 ----------------------------------------------------------------------
for r in '/api/coord/flow-agent/panel' '/api/coord/flow-agent/actions' 'GET /api/flow-agent/panel' 'GET /api/flow-agent/actions' 'bin/flow-agent.sh' 'flow_waiting' 'flow_actions' 'logs/flow-agent.log' 'no waiting tickets'; do
  if grep -qF "$r" "$ENTRY"; then ok; else bad "S2 the entry does not name $r"; fi
done
if [ "$(grep -c '^|' "$ENTRY")" = 1 ]; then ok; else bad "S2 the entry is not exactly one table row"; fi

# --- S3 ----------------------------------------------------------------------
cp "$PANEL" "$T/FlowPanel.js"
sed -i 's/data-testid="flow-evidence"/data-testid="flow-gone"/' "$T/FlowPanel.js"
OUT=$(check_selectors "$T/FlowPanel.js")
if grep -qF 'missing data-testid="flow-evidence"' <<<"$OUT"; then ok; else bad "S3 the checker did not see the removed flow-evidence: $OUT"; fi

# --- S4 ----------------------------------------------------------------------
if grep -qE "^import FlowPanel from '\./FlowPanel\.js';" "$PROJECT"; then ok; else bad "S4 Project.js does not import FlowPanel"; fi
N=$(grep -c '<\${FlowPanel} project=\${project}/>' "$PROJECT")
if [ "$N" = 1 ]; then ok; else bad "S4 Project.js mounts FlowPanel $N times, want 1"; fi
if grep -qF 'title="FLOW"' "$PROJECT"; then ok; else bad "S4 no FLOW Section in Project.js"; fi

# --- S5 ----------------------------------------------------------------------
cat > "$T/api-drive.mjs" <<'JS'
const api = process.argv[2];
const { AuthError } = await import(new URL('../api.js', 'file://' + api).href);
let next = [200, { ok: 1 }];
const calls = [];
globalThis.fetch = async (url, init) => {
  calls.push([url, init && init.method, init && init.credentials]);
  const [status, body] = next;
  return { ok: status >= 200 && status < 300, status, text: async () => JSON.stringify(body) };
};
const { flowPanel, flowActions } = await import('file://' + api);
const out = [];
out.push(JSON.stringify(await flowPanel('project-3 os')));
await flowActions('project-3', 'OM 1&x');
out.push(...calls.map((c) => c.join(' ')));
next = [403, {}];
try { await flowPanel('p'); out.push('403 no throw'); } catch (e) { out.push(`403 ${e instanceof AuthError}`); }
next = [500, { error: 'boom' }];
try { await flowPanel('p'); out.push('500 no throw'); } catch (e) { out.push(`500 ${e instanceof AuthError} ${e.status} ${e.message}`); }
console.log(out.join('\n'));
JS
GOT=$(cd "$DIR/console-ui" && node "$T/api-drive.mjs" "$API" 2>&1); rc=$?
if [ "$rc" = 0 ]; then ok; else bad "S5 the drive failed rc=$rc: $GOT"; fi
for want in '{"ok":1}' '/api/coord/flow-agent/panel?project=project-3%20os GET same-origin' \
  '/api/coord/flow-agent/actions?project=project-3&ticket=OM%201%26x GET same-origin' '403 true' '500 false 500 boom'; do
  if grep -qxF "$want" <<<"$GOT"; then ok; else bad "S5 want line '$want' in: $GOT"; fi
done

echo "flow-agent-console: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
