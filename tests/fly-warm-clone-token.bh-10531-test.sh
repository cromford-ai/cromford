#!/bin/bash
# tests/fly-warm-clone-token.bh-10531-test.sh — BH-10531 item 4: the fly image
# warm clone never puts the GitHub token in a URL, a trace line or the layer
# that runs the project's own code.
#
# What this pins (fly/Dockerfile, RUN blocks with continuation lines joined):
#   A. Some RUN mounts the secret id=gh_token (the test fails if none does).
#   B. No RUN has `@github.com` after a `$` expansion (no token in a clone URL).
#   C. The gh_token RUN uses an http extraheader, and `set +x` comes before its
#      read of /run/secrets/gh_token; it unsets TOKEN and AUTH after the clone.
#   D. The RUN that runs warm-bake.sh has no --mount=type=secret.
#   E. The gh_token RUN, run under sh with a fake git: the clone URL is the bare
#      https://github.com/<slug>.git, the token rides only in the extraheader as
#      base64 of x-access-token:<token>, and no xtrace line holds the token or
#      its base64.
#   F. The warm-bake RUN, run with a stub warm-bake.sh: it runs warm-bake.sh on
#      the clone and moves the pnpm home under /opt/warm in the same RUN.
# No Docker build: that needs a daemon and a token, which the PR path must not use.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/fly-warm-clone-token.bh-10531-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

DF="${WARM_CLONE_DOCKERFILE:-$DIR/fly/Dockerfile}"
[ -f "$DF" ] || { echo "FAIL: $DF missing"; exit 1; }

# One line per RUN block: continuation lines joined, comment lines inside a
# continuation dropped (Docker drops them too).
runs() {
  awk '
    !f && /^RUN / { f=1; buf="" }
    f {
      if ($0 ~ /^[[:space:]]*#/) next
      line=$0; cont=(line ~ /\\$/)
      if (cont) sub(/\\$/, "", line)
      buf = buf line
      if (!cont) { print buf; f=0 }
    }' "$1"
}
RUNS=$(runs "$DF")
TOKEN_RUN=$(grep -F 'id=gh_token' <<<"$RUNS")
BAKE_RUN=$(grep -F 'warm-bake.sh /opt/warm/repo' <<<"$RUNS")

# A.
[ -n "$TOKEN_RUN" ] && ok || bad "A: no RUN block names gh_token"
[ "$(grep -c . <<<"$TOKEN_RUN")" = 1 ] && ok || bad "A: expected exactly 1 gh_token RUN"
[ "$(grep -c . <<<"$BAKE_RUN")" = 1 ] && ok || bad "A: expected exactly 1 RUN that runs warm-bake.sh"

# B.
HIT=$(grep -E '\$[^[:space:]"'"'"']*@github\.com' <<<"$RUNS")
[ -z "$HIT" ] && ok || bad "B: a RUN puts a \$ expansion before @github.com: $HIT"

# C.
grep -qF 'http.https://github.com/.extraheader=AUTHORIZATION: basic' <<<"$TOKEN_RUN" && ok \
  || bad "C: the gh_token RUN does not clone through an extraheader"
SECRET_AT=$(awk 'BEGIN{print index(ARGV[1], "/run/secrets/gh_token")}' "$TOKEN_RUN")
QUIET_AT=$(awk 'BEGIN{print index(ARGV[1], "set +x")}' "$TOKEN_RUN")
[ "$SECRET_AT" -gt 0 ] && [ "$QUIET_AT" -gt 0 ] && [ "$QUIET_AT" -lt "$SECRET_AT" ] && ok \
  || bad "C: set +x (at $QUIET_AT) must come before /run/secrets/gh_token (at $SECRET_AT)"
grep -qF 'unset TOKEN AUTH' <<<"$TOKEN_RUN" && ok || bad "C: the gh_token RUN must unset TOKEN AUTH"

# D.
if [ -n "$BAKE_RUN" ]; then
  grep -qF -- '--mount=type=secret' <<<"$BAKE_RUN" && bad "D: the warm-bake.sh RUN mounts a secret" || ok
else bad "D: no RUN runs warm-bake.sh"; fi

# Turn a joined RUN line into a shell body that runs inside $T.
body() {
  sed -E 's/^RUN( --[^ ]+)* //' <<<"$1" \
    | sed -e "s#/run/secrets/gh_token#$T/secrets/gh_token#g" \
          -e "s#/opt/fly-boot/#$T/fly-boot/#g" \
          -e "s#/opt/warm#$T/warm#g" \
          -e "s#/root/.local/share/pnpm#$T/root/.local/share/pnpm#g"
}

# E. Run the gh_token RUN with a fake git.
ID="bh10531-e-$$"
TOK="ghs_fake${ID//-/}"
SLUG="acme/warm-$ID"
B64=$(printf 'x-access-token:%s' "$TOK" | base64 | tr -d '\n')
mkdir -p "$T/fakebin" "$T/secrets" "$T/fly-boot" "$T/root/.local/share/pnpm/store"
printf '%s' "$TOK" > "$T/secrets/gh_token"
cat > "$T/fakebin/git" <<'GIT'
#!/bin/bash
printf '%s\n' "$@" > "$GIT_ARGV_SINK.$(date +%s%N)"
for a in "$@"; do last="$a"; done
case " $* " in *" clone "*) mkdir -p "$last/.git" ;; esac
exit 0
GIT
chmod +x "$T/fakebin/git"
if [ -n "$TOKEN_RUN" ]; then
  body "$TOKEN_RUN" > "$T/token-run.sh"
  : > "$T/token-run.err"
  ( cd "$T" && PATH="$T/fakebin:$PATH" GIT_ARGV_SINK="$T/git-argv" WARM_REPO_SLUG="$SLUG" WARM_BUST="$ID" \
      sh "$T/token-run.sh" >"$T/token-run.out" 2>"$T/token-run.err" )
  RC=$?
  [ "$RC" = 0 ] && ok || bad "E: the gh_token RUN failed (rc=$RC): $(cat "$T/token-run.err")"
  CLONE=$(grep -l '^clone$' "$T"/git-argv.* 2>/dev/null | head -n 1)
  if [ -n "$CLONE" ]; then
    grep -qxF "https://github.com/$SLUG.git" "$CLONE" && ok || bad "E: clone URL is not the bare https URL: $(tr '\n' ' ' < "$CLONE")"
    grep -qxF "http.https://github.com/.extraheader=AUTHORIZATION: basic $B64" "$CLONE" && ok \
      || bad "E: the extraheader is not base64 of x-access-token:<token>: $(tr '\n' ' ' < "$CLONE")"
  else bad "E: the gh_token RUN never ran git clone"; fi
  # The raw token must appear in no git argument at all.
  if grep -qF "$TOK" "$T"/git-argv.* 2>/dev/null; then bad "E: the raw token is in a git argument"; else ok; fi
  # The xtrace (stderr) must hold neither the token nor its base64.
  grep -qF "$TOK" "$T/token-run.err" && bad "E: the xtrace prints the token" || ok
  grep -qF "$B64" "$T/token-run.err" && bad "E: the xtrace prints the token's base64" || ok
  grep -q 'warm bake:' "$T/token-run.err" "$T/token-run.out" && ok || bad "E: the RUN did not start (no 'warm bake:' line)"
fi

# F. Run the warm-bake RUN with a stub warm-bake.sh, after E made the clone.
if [ -n "$BAKE_RUN" ]; then
  printf '#!/bin/bash\necho "$1" > "%s/bake-ran"\n' "$T" > "$T/fly-boot/warm-bake.sh"
  body "$BAKE_RUN" > "$T/bake-run.sh"
  mkdir -p "$T/warm/repo/.git"
  ( cd "$T" && WARM_REPO_SLUG="$SLUG" sh "$T/bake-run.sh" >"$T/bake-run.out" 2>&1 )
  RC=$?
  [ "$RC" = 0 ] && ok || bad "F: the warm-bake RUN failed (rc=$RC): $(cat "$T/bake-run.out")"
  [ "$(cat "$T/bake-ran" 2>/dev/null)" = "$T/warm/repo" ] && ok || bad "F: warm-bake.sh did not run on the clone"
  [ -d "$T/warm/pnpm-home/store" ] && [ -L "$T/root/.local/share/pnpm" ] && ok \
    || bad "F: the pnpm home did not move under /opt/warm in the warm-bake RUN"
fi

echo "fly-warm-clone-token: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
