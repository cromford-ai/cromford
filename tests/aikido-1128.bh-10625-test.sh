#!/bin/bash
# tests/aikido-1128.bh-10625-test.sh — BH-10625: the Aikido 2026-11-28 scan
# (aikido-1128-bh-a) cannot come back.
#
#   A1  Aikido 1139093341. console-ui's lock resolves node_modules/vite to
#       >= 6.4.6 and < 7, and console-ui/package.json's vite range floor is
#       >= 6.4.6. Numeric compare, not string compare. Fixtures: 6.4.5 red,
#       6.4.6 green, 6.10.0 green, 7.0.0 red, malformed 6.4 red, a 6.4.5
#       package.json floor red.
#   A2  Aikido 1022699021. Every actions/checkout step in the share overlay
#       ci.yml (bin/share/overlay/.github/workflows/ci.yml) has YAML
#       `persist-credentials: false`. Fixtures: no `with` red, the string
#       'false' red, true red, boolean false green, a second checkout step
#       without it red.
#   A3  Aikido 1022698495/96/99/501/502/504/507 (FALSE POSITIVE). Each of the 7
#       Dockerfiles has a USER line whose user is not root/0, OR exactly one
#       `# aikido-root-required (BH-10625): <reason>` line with a non-empty
#       reason. Fixtures: neither red, USER root red, USER 0 red, empty reason
#       red, two markers red, marker green, USER app green.
#   A4  The PyYAML-missing branch: red on CI, a skip (rc 0) off CI.
#
# Reads repo files only. 0 network calls.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/aikido-1128.bh-10625-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
# The absolute path of this file from $0 (nothing here changes directory). A
# path built from the checkout root plus the suites folder plus basename reads to
# the impact map as a glob over every suite, and selects this one for each test.
case "$0" in /*) SELF="$0" ;; *) SELF="$PWD/$0" ;; esac
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
finish() { echo "aikido-1128.bh-10625: $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit; }

command -v jq >/dev/null || { echo "aikido-1128.bh-10625: jq missing — skipped"; exit 0; }
if ! python3 -c 'import yaml' 2>/dev/null; then
  [ -n "${CI:-}" ] && { bad "PyYAML missing on a CI runner"; finish; }
  echo "aikido-1128.bh-10625: PyYAML missing — skipped on this dev machine"; exit 0
fi

LOCK="$DIR/console-ui/package-lock.json"
PKG="$DIR/console-ui/package.json"
OVERLAY_CI="$DIR/bin/share/overlay/.github/workflows/ci.yml"
DOCKERFILES="fly/hub/Dockerfile fly/lane-run.Dockerfile fly/Dockerfile fly/testhost/Dockerfile ci-images/cromford/Dockerfile ci-images/base/Dockerfile ci-images/project-layer/Dockerfile"

# ── A1. vite floor
# vite_ok <package-lock.json> <package.json> — rc 0 when the lock's vite is
# >= 6.4.6 and < 7 and the package.json range floor is >= 6.4.6.
cat > "$T/vite.py" <<'PY'
import json, re, sys
MIN = (6, 4, 6)
def ver(s):
    m = re.fullmatch(r'(\d+)\.(\d+)\.(\d+)', s or "")
    return tuple(int(x) for x in m.groups()) if m else None
lock = json.load(open(sys.argv[1]))
pkg = json.load(open(sys.argv[2]))
got = ver(lock.get("packages", {}).get("node_modules/vite", {}).get("version"))
if got is None or not (MIN <= got < (7, 0, 0)):
    print(f"lock vite {got} not in [6.4.6, 7)"); sys.exit(1)
rng = (pkg.get("devDependencies", {}) | pkg.get("dependencies", {})).get("vite", "")
floor = ver(re.sub(r'^[\^~>=\s]+', '', rng))
if floor is None or not (MIN <= floor < (7, 0, 0)):
    print(f"package.json vite range {rng!r} floor below 6.4.6"); sys.exit(1)
PY
vite_ok() { python3 "$T/vite.py" "$1" "$2"; }

mklock() { printf '{"packages":{"node_modules/vite":{"version":"%s"}}}\n' "$1" > "$T/lock.json"; }
mkpkg()  { printf '{"devDependencies":{"vite":"%s"}}\n' "$1" > "$T/pkg.json"; }

vite_ok "$LOCK" "$PKG" >/dev/null && ok || bad "A1 console-ui: $(vite_ok "$LOCK" "$PKG")"
mkpkg '^6.4.6'
for v in 6.4.6 6.10.0; do
  mklock "$v"; vite_ok "$T/lock.json" "$T/pkg.json" >/dev/null && ok || bad "A1 fixture lock $v must be green"
done
for v in 6.4.5 7.0.0 6.4; do
  mklock "$v"; vite_ok "$T/lock.json" "$T/pkg.json" >/dev/null && bad "A1 fixture lock $v must be red" || ok
done
mklock 6.4.6; mkpkg '^6.4.5'
vite_ok "$T/lock.json" "$T/pkg.json" >/dev/null && bad "A1 fixture package.json ^6.4.5 must be red" || ok

# ── A2. overlay checkout credentials
# creds_ok <workflow.yml> — rc 0 when there is at least one checkout step and
# every one has YAML persist-credentials: false.
cat > "$T/creds.py" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
steps = [s for j in (d.get("jobs") or {}).values() for s in (j.get("steps") or [])
         if str(s.get("uses", "")).startswith("actions/checkout")]
bad = [s for s in steps if (s.get("with") or {}).get("persist-credentials", None) is not False]
if not steps or bad:
    print(f"{len(steps)} checkout steps, {len(bad)} without persist-credentials: false"); sys.exit(1)
PY
creds_ok() { python3 "$T/creds.py" "$1"; }

creds_ok "$OVERLAY_CI" >/dev/null && ok || bad "A2 overlay ci.yml: $(creds_ok "$OVERLAY_CI")"
wf() { # wf <with-block lines for step 1> [second step block]
  { printf 'on: push\njobs:\n  checks:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/checkout@v4\n'
    printf '%s' "$1"; printf '%s' "${2:-}"; printf '      - run: true\n'; } > "$T/wf.yml"
}
W_FALSE=$'        with:\n          persist-credentials: false\n'
wf "";                                                       creds_ok "$T/wf.yml" >/dev/null && bad "A2 fixture no with must be red" || ok
wf $'        with:\n          persist-credentials: \'false\'\n'; creds_ok "$T/wf.yml" >/dev/null && bad "A2 fixture string 'false' must be red" || ok
wf $'        with:\n          persist-credentials: true\n';   creds_ok "$T/wf.yml" >/dev/null && bad "A2 fixture true must be red" || ok
wf "$W_FALSE";                                               creds_ok "$T/wf.yml" >/dev/null && ok || bad "A2 fixture boolean false must be green"
wf "$W_FALSE" $'      - uses: actions/checkout@v4\n';         creds_ok "$T/wf.yml" >/dev/null && bad "A2 fixture second checkout without it must be red" || ok

# ── A3. Docker root: a non-root USER or one reasoned marker
# root_ok <Dockerfile> — rc 0 when the file has a USER line that is not root/0,
# or exactly one marker line with a non-empty reason.
root_ok() {
  local f=$1 u n
  u=$(grep -E '^[[:space:]]*USER[[:space:]]+' "$f" | tail -1 | awk '{print $2}')
  case "$u" in
    ''|root|0|root:*|0:*) ;;
    *) return 0 ;;
  esac
  n=$(grep -cE '^# aikido-root-required \(BH-10625\): .*[^[:space:]]' "$f")
  [ "$(grep -c '^# aikido-root-required' "$f")" -eq 1 ] && [ "$n" -eq 1 ]
}
for f in $DOCKERFILES; do
  if [ ! -f "$DIR/$f" ]; then bad "A3 $f is missing"; continue; fi
  root_ok "$DIR/$f" && ok || bad "A3 $f: no non-root USER and no single aikido-root-required reason"
done
df() { printf 'FROM debian:trixie-slim\n%s\nRUN true\n' "$1" > "$T/Dockerfile"; }
df '# plain comment';                                    root_ok "$T/Dockerfile" && bad "A3 fixture neither must be red" || ok
df 'USER root';                                          root_ok "$T/Dockerfile" && bad "A3 fixture USER root must be red" || ok
df 'USER 0';                                             root_ok "$T/Dockerfile" && bad "A3 fixture USER 0 must be red" || ok
df '# aikido-root-required (BH-10625): ';                root_ok "$T/Dockerfile" && bad "A3 fixture empty reason must be red" || ok
df $'# aikido-root-required (BH-10625): a\n# aikido-root-required (BH-10625): b'
                                                         root_ok "$T/Dockerfile" && bad "A3 fixture two markers must be red" || ok
df '# aikido-root-required (BH-10625): sshd needs root'; root_ok "$T/Dockerfile" && ok || bad "A3 fixture marker must be green"
df 'USER app';                                           root_ok "$T/Dockerfile" && ok || bad "A3 fixture USER app must be green"

# ── A4. PyYAML missing: red on CI, skip off CI (a fake python3 that cannot import yaml)
if [ -z "${AIKIDO_1128_INNER:-}" ]; then
  REALPY=$(command -v python3)
  mkdir -p "$T/fakebin"
  cat > "$T/fakebin/python3" <<SH
#!/bin/bash
[ "\$1" = "-c" ] && [ "\$2" = "import yaml" ] && exit 1
exec "$REALPY" "\$@"
SH
  chmod +x "$T/fakebin/python3"
  out=$(AIKIDO_1128_INNER=1 CI=true PATH="$T/fakebin:$PATH" bash "$SELF" 2>&1); rc=$?
  { [ "$rc" -ne 0 ] && case "$out" in *"PyYAML missing on a CI runner"*) true ;; *) false ;; esac; } \
    && ok || bad "A4 PyYAML missing on CI must be red (rc=$rc): $out"
  out=$(AIKIDO_1128_INNER=1 CI= PATH="$T/fakebin:$PATH" bash "$SELF" 2>&1); rc=$?
  { [ "$rc" -eq 0 ] && case "$out" in *"skipped on this dev machine"*) true ;; *) false ;; esac; } \
    && ok || bad "A4 PyYAML missing off CI must skip rc 0 (rc=$rc): $out"
fi

finish
