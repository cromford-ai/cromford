#!/bin/bash
# tests/gh-fake.bh-11176-test.sh — BH-11176 (C2 of #10688): two more actions of
# the shared gh fake in tests/lib/gh-rest-stub.bh-10688.sh:
#   --restpr [--with <arg>]…           runs `restpr <args…>` from PATH
#   --printf <fmt> --with-cat-or <file> <default>
#                                      the printf arg "$(cat F 2>/dev/null || echo D)"
# Every case installs its own fake in its own $T/<case>/ dir and calls the
# INSTALLED executable, the way a lane under test calls `gh` from PATH.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }

OUT=""; ERR=""; RC=0
call() {
  local g="$1"; shift
  "$g" "$@" > "$T/.out" 2> "$T/.err"; RC=$?
  OUT=$(cat "$T/.out"); ERR=$(cat "$T/.err")
}
fresh() { mkdir -p "$T/$1/fakebin"; G="$T/$1/fakebin/gh"; ghfake_install "$G" "${@:2}"; }

# A stub restpr: one line per arg, in brackets, so a split or a lost empty arg
# shows. RESTPR_RC sets its rc.
SB="$T/stubbin"; mkdir -p "$SB"
cat > "$SB/restpr" <<'EOF'
#!/bin/bash
printf 'n=%s\n' "$#"
for a in "$@"; do printf '[%s]\n' "$a"; done
exit "${RESTPR_RC:-0}"
EOF
chmod +x "$SB/restpr"
OLDPATH="$PATH"

# ── --restpr ────────────────────────────────────────────────────────────────
fresh restpr
ghfake_route "$G" '*pulls/1*' --restpr --with OPEN --with deadbeef --with '' --with 'a PR body' --with $'two\nlines'
PATH="$SB:$OLDPATH" call "$G" api -i -X GET repos/o/r/pulls/1
WANT=$'n=5\n[OPEN]\n[deadbeef]\n[]\n[a PR body]\n[two\nlines]'
[ "$RC" = 0 ] && [ "$OUT" = "$WANT" ] && [ -z "$ERR" ] && ok || bad "restpr-args: want 5 args intact rc 0, got rc $RC '$OUT' err '$ERR'"

# the restpr rc becomes the route rc
RESTPR_RC=7 PATH="$SB:$OLDPATH" call "$G" api -i -X GET repos/o/r/pulls/1
[ "$RC" = 7 ] && ok || bad "restpr-rc: want rc 7 from restpr, got $RC"

# no args at all
fresh restpr-none
ghfake_route "$G" '*' --restpr
PATH="$SB:$OLDPATH" call "$G" api x
[ "$RC" = 0 ] && [ "$OUT" = 'n=0' ] && ok || bad "restpr-noargs: want n=0, got rc $RC '$OUT'"

# restpr absent from PATH: rc 127 and bash's "command not found"
fresh restpr-absent
ghfake_route "$G" '*' --restpr --with OPEN
PATH="$T/restpr-absent/fakebin:/usr/bin:/bin" call "$G" api x
[ "$RC" = 127 ] && grep -q 'restpr: command not found' <<<"$ERR" && [ -z "$OUT" ] && ok || bad "restpr-absent: want rc 127 'command not found', got rc $RC '$OUT' err '$ERR'"

# the real rest-emit.sh as restpr: a full HTTP response with the status line
RB="$T/realbin"; mkdir -p "$RB"
cp "$(dirname "$0")/lib/rest-emit.sh" "$RB/restpr"; chmod +x "$RB/restpr"
fresh restpr-real
ghfake_route "$G" '*' --restpr --with --raw --with 404
PATH="$RB:$OLDPATH" call "$G" api -i x
[ "$RC" = 0 ] && grep -q '^HTTP/1.1 404 ' <<<"$OUT" && ok || bad "restpr-real: want an HTTP/1.1 404 status line, got rc $RC '$OUT' err '$ERR'"

# --restpr then more actions: the run steps on past its --with pairs
fresh restpr-then
ghfake_route "$G" '*' --restpr --with a --out after --rc 3
PATH="$SB:$OLDPATH" call "$G" api x
[ "$RC" = 3 ] && [ "$OUT" = $'n=1\n[a]\nafter' ] && ok || bad "restpr-then: want restpr then 'after' rc 3, got rc $RC '$OUT' ($ERR)"

# ── --with-cat-or ───────────────────────────────────────────────────────────
fresh cat-or
ghfake_route "$G" '*' --printf 'HTTP/1.1 %s Done\r\n\r\n%s' --with-cat-or "$T/cat-or/st" 201 --with '{"w":1}'
call "$G" api x
[ "$RC" = 0 ] && [ "$OUT" = $'HTTP/1.1 201 Done\r\n\r\n{"w":1}' ] && ok || bad "cat-or-absent: want the default 201, got rc $RC '$OUT' ($ERR)"
printf '422\n\n\n' > "$T/cat-or/st"
call "$G" api x
[ "$OUT" = $'HTTP/1.1 422 Done\r\n\r\n{"w":1}' ] && ok || bad "cat-or-present: want 422 with trailing newlines stripped, got '$OUT' ($ERR)"
printf 'a\nb\n' > "$T/cat-or/st"
call "$G" api x
[ "$OUT" = $'HTTP/1.1 a\nb Done\r\n\r\n{"w":1}' ] && ok || bad "cat-or-multiline: want the inner newline kept, got '$OUT'"
: > "$T/cat-or/st"
call "$G" api x
[ "$OUT" = $'HTTP/1.1  Done\r\n\r\n{"w":1}' ] && ok || bad "cat-or-empty: want an empty value for an empty file, got '$OUT'"

# the file arg expands $NAME at call time; the default stays literal
fresh cat-or-x
ghfake_route "$G" '*' --printf '%s|%s\n' --with-cat-or '${GHX_DIR}/st' '{"a":[]}' --with-cat-or '${GHX_DIR}/none' '$NOPE'
mkdir -p "$T/cat-or-x/d"; printf 'from-env\n' > "$T/cat-or-x/d/st"
GHX_DIR="$T/cat-or-x/d" call "$G" api x
[ "$OUT" = 'from-env|$NOPE' ] && ok || bad "cat-or-expand: want 'from-env|\$NOPE', got '$OUT' ($ERR)"

# --errf takes --with-cat-or too
fresh cat-or-err
ghfake_route "$G" '*' --errf 'code %s\n' --with-cat-or "$T/cat-or-err/c" 9
call "$G" api x
[ "$ERR" = 'code 9' ] && [ -z "$OUT" ] && ok || bad "cat-or-errf: want 'code 9' on stderr, got out '$OUT' err '$ERR'"

# ── both forms in an --if branch that does not run: stepped over ────────────
fresh skip
ghfake_route "$G" '*' --if -f "$T/skip/no" --restpr --with a --with b --printf '%s\n' --with-cat-or "$T/skip/f" D --else --out skipped --fi
PATH="$SB:$OLDPATH" call "$G" api x
[ "$RC" = 0 ] && [ "$OUT" = skipped ] && [ -z "$ERR" ] && ok || bad "skip: want 'skipped' rc 0, got rc $RC '$OUT' err '$ERR'"
: > "$T/skip/no"
PATH="$SB:$OLDPATH" call "$G" api x
[ "$RC" = 0 ] && [ "$OUT" = $'n=2\n[a]\n[b]\nD' ] && ok || bad "skip-taken: want restpr a b then D, got rc $RC '$OUT' err '$ERR'"

# the status pre-scan reads the new actions' args as args: --with-cat-or's
# file and default named --status are never read as the status action, and
# --restpr's --with pairs are stepped as pairs
fresh prescan
ghfake_route "$G" '*' --printf '%s\n' --with-cat-or --status --status --restpr --with --status --status 404
PATH="$SB:$OLDPATH" call "$G" api -i x
[ "$(sed -n 1p "$T/.out")" = $'HTTP/2 404\r' ] && grep -qx -- '--status' <<<"$OUT" && grep -qx -- '\[--status\]' <<<"$OUT" && ok || bad "prescan: want envelope 404, the default '--status' and restpr arg '--status', got rc $RC '$OUT' ($ERR)"

# ── existing actions beside the new ones answer as before ───────────────────
fresh mixed
ghfake_route "$G" '*pulls/1*' --restpr --with OPEN
ghfake_route "$G" '*issues*' --out '[]'
ghfake_route "$G" '*runs*' --printf '%s-%s\n' --with a --with b
call "$G" api repos/o/r/issues
[ "$RC" = 0 ] && [ "$OUT" = '[]' ] && ok || bad "mixed-out: want [], got rc $RC '$OUT'"
call "$G" api repos/o/r/actions/runs
[ "$OUT" = a-b ] && ok || bad "mixed-printf: want a-b, got '$OUT'"
call "$G" api repos/o/r/pulls/2/x
[ "$RC" = 97 ] && grep -q 'gh-fake: no route for: GET repos/o/r/pulls/2/x' <<<"$ERR" && ok || bad "mixed-unrouted: want rc 97 naming the route, got rc $RC '$ERR'"

echo "gh-fake.bh-11176: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
