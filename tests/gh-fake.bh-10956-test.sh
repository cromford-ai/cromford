#!/bin/bash
# tests/gh-fake.bh-10956-test.sh — BH-10956 (C1 of #10688): the conditional and
# fallback actions of the shared gh fake in tests/lib/gh-rest-stub.bh-10688.sh:
# --cat-or <file> <text> and --if <op> <file> … [--else …] --fi. Every case
# installs its own fake in its own $T/<case>/ dir and calls the INSTALLED
# executable, the way a lane under test calls `gh` from PATH.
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

# ── --cat-or ────────────────────────────────────────────────────────────────
fresh cat-or
ghfake_route "$G" '*state*' --cat-or "$T/cat-or/st" OPEN
call "$G" pr view 1 --json state
[ "$RC" = 0 ] && [ "$OUT" = OPEN ] && [ -z "$ERR" ] && ok || bad "cat-or-absent: want OPEN rc 0 no stderr, got '$OUT' rc $RC err '$ERR'"
printf 'MERGED\n' > "$T/cat-or/st"
call "$G" pr view 1 --json state
[ "$RC" = 0 ] && [ "$OUT" = MERGED ] && ok || bad "cat-or-present: want MERGED rc 0, got '$OUT' rc $RC"

# a file arg $NAME expands at call time, not at route time
fresh cat-or-x
ghfake_route "$G" '*' --cat-or '${GHX_DIR}/st' none
mkdir -p "$T/cat-or-x/d"; printf 'from-env\n' > "$T/cat-or-x/d/st"
export GHX_DIR="$T/cat-or-x/d"
call "$G" api x
[ "$OUT" = from-env ] && ok || bad "file-arg-expands: want from-env, got '$OUT' ($ERR)"
unset GHX_DIR

# ── --if / --else / --fi ────────────────────────────────────────────────────
fresh if-else
ghfake_route "$G" '*' --if -f "$T/if-else/flag" --out yes --else --out no --fi
call "$G" api x
[ "$RC" = 0 ] && [ "$OUT" = no ] && ok || bad "if-else-absent: want no rc 0, got '$OUT' rc $RC"
: > "$T/if-else/flag"
call "$G" api x
[ "$RC" = 0 ] && [ "$OUT" = yes ] && ok || bad "if-else-present: want yes rc 0, got '$OUT' rc $RC"

# each file op, driven once true and once false
for op in -e -s -r -d; do
  fresh "op$op"
  ghfake_route "$G" '*' --if "$op" "$T/op$op/x" --out T --else --out F --fi
  call "$G" api x
  [ "$OUT" = F ] && ok || bad "op $op absent: want F, got '$OUT' rc $RC ($ERR)"
  case "$op" in -d) mkdir "$T/op$op/x" ;; *) printf 'a\n' > "$T/op$op/x" ;; esac
  call "$G" api x
  [ "$OUT" = T ] && ok || bad "op $op present: want T, got '$OUT' rc $RC ($ERR)"
done
# -s: an empty file is false
fresh op-s-empty
ghfake_route "$G" '*' --if -s "$T/op-s-empty/x" --out T --else --out F --fi
: > "$T/op-s-empty/x"
call "$G" api x
[ "$OUT" = F ] && ok || bad "op -s empty: want F, got '$OUT'"

# the and-list rc: [ -f F ] && exit 3 → rc 1 when F is absent (the test's rc)
fresh if-rc
ghfake_route "$G" '*' --if -f "$T/if-rc/flag" --rc 3 --fi
call "$G" api x
[ "$RC" = 1 ] && [ -z "$OUT" ] && ok || bad "if-false-rc: want rc 1 (the test's rc), got rc $RC '$OUT'"
: > "$T/if-rc/flag"
call "$G" api x
[ "$RC" = 3 ] && ok || bad "if-rc: want rc 3 when the file is there, got $RC"

# --then-rc wins when the --if falls through
fresh if-then
ghfake_install "$G" --then-rc 0
ghfake_route "$G" '*' --if -f "$T/if-then/flag" --rc 3 --fi
call "$G" api x
[ "$RC" = 0 ] && ok || bad "if-then-rc: want --then-rc 0 when the test is false, got $RC"
: > "$T/if-then/flag"
call "$G" api x
[ "$RC" = 3 ] && ok || bad "if-then-rc: want rc 3 when the test is true, got $RC"

# the or-list: [ -s F ] || { echo gone >&2; exit 4; } then the rest of the arm
fresh if-or
ghfake_route "$G" '*' --if -s "$T/if-or/f" --else --err gone --rc 4 --fi --out after
call "$G" api x
[ "$RC" = 4 ] && [ "$ERR" = gone ] && [ -z "$OUT" ] && ok || bad "if-or-absent: want rc 4 'gone' on stderr, got rc $RC out '$OUT' err '$ERR'"
printf 'x\n' > "$T/if-or/f"
call "$G" api x
[ "$RC" = 0 ] && [ "$OUT" = after ] && [ -z "$ERR" ] && ok || bad "if-or-present: want 'after' rc 0, got rc $RC '$OUT' '$ERR'"

# the file arg of --if expands at call time
fresh if-x
ghfake_route "$G" '*' --if -e '$GHX_FLAG' --out on --else --out off --fi
: > "$T/if-x/on"
GHX_FLAG="$T/if-x/on" call "$G" api x
[ "$OUT" = on ] && ok || bad "if-file-expands: want on, got '$OUT' ($ERR)"

# a --printf with --with args inside a skipped branch is skipped whole
fresh if-skip-printf
ghfake_route "$G" '*' --if -f "$T/if-skip-printf/no" --printf '%s-%s\n' --with a --with b --else --out skipped --fi
call "$G" api x
[ "$OUT" = skipped ] && ok || bad "if-skip-printf: want skipped, got '$OUT' ($ERR)"

# ── refused shapes: exit 96 and print nothing on stdout ─────────────────────
fresh bad-op
ghfake_route "$G" '*' --out early --if -n x --out y --fi
call "$G" api x
[ "$RC" = 96 ] && grep -q 'gh-fake: bad test op: -n' <<<"$ERR" && [ -z "$OUT" ] && ok || bad "bad-op: want rc 96 'bad test op' and no stdout, got rc $RC out '$OUT' err '$ERR'"

fresh nested
ghfake_route "$G" '*' --if -f a --if -f b --out x --fi --fi
call "$G" api x
[ "$RC" = 96 ] && grep -q 'gh-fake: nested --if' <<<"$ERR" && ok || bad "nested: want rc 96 'nested --if', got rc $RC err '$ERR'"

fresh status-in-if
ghfake_route "$G" '*' --if -f a --status 404 --fi
call "$G" api x
[ "$RC" = 96 ] && grep -q 'gh-fake: --status inside --if' <<<"$ERR" && ok || bad "status-in-if: want rc 96, got rc $RC err '$ERR'"

fresh unclosed
ghfake_route "$G" '*' --if -f a --out x
call "$G" api x
[ "$RC" = 96 ] && grep -q 'gh-fake: --if with no --fi' <<<"$ERR" && ok || bad "unclosed: want rc 96, got rc $RC err '$ERR'"

fresh stray-fi
ghfake_route "$G" '*' --out x --fi
call "$G" api x
[ "$RC" = 96 ] && grep -q 'gh-fake: --fi with no --if' <<<"$ERR" && [ -z "$OUT" ] && ok || bad "stray-fi: want rc 96, got rc $RC out '$OUT' err '$ERR'"

# the status pre-scan reads the new actions' args as args: a file named
# --status after --cat-or / --if is never read as the status action
fresh prescan
ghfake_route "$G" '*' --cat-or --status 404 --if -f --status --out in --else --out out --fi
call "$G" api -i x
[ "$RC" = 0 ] && [ "$(sed -n 1p "$T/.out")" = 404 ] && grep -qx out <<<"$OUT" && ok || bad "prescan: want '404' then 'out' rc 0 and no envelope, got rc $RC '$OUT' ($ERR)"

# ── the unknown-route rule still holds beside the new actions ───────────────
fresh unrouted
ghfake_route "$G" '*issues*' --cat-or "$T/unrouted/x" '[]'
call "$G" api repos/o/r/pulls
[ "$RC" = 97 ] && grep -q 'gh-fake: no route for: GET repos/o/r/pulls' <<<"$ERR" && [ -z "$OUT" ] && ok || bad "unrouted: want rc 97 naming the route, got rc $RC '$OUT' '$ERR'"

echo "gh-fake.bh-10956: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
