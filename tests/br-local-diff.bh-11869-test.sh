#!/bin/bash
# tests/br-local-diff.bh-11869-test.sh — BH-11869 fault 1: the blocked-resolver
# rules on an iron-law hold when GitHub's API refuses the PR diff.
#
# 2026-12-24: #11855 has 352 files. GitHub answers 406 for a diff over 300
# files, on every read, so the resolver logged "the PR diff is UNVERIFIABLE
# (HTTP 406) — adjudication not bought this tick" on every tick and the PR
# waited for a person. The conductor's scan has read such a PR from a local git
# diff since BH-5914.
#
#   Part W  the REAL bin/blocked-resolver.sh, one iron-law row, API diff 406,
#           a local git remote that holds refs/pull/9/head:
#     W1  one model call; its prompt holds the flagged line, which only the git
#         remote has; the log says which diff was read
#     W2  a 403 rate limit does the same
#     W3  refs/pull/9/head is another commit: no model call, no counter
#     W4  a binary file in the diff: ruled, and the prompt says 1 file was not
#         scanned
#     W5  the API answers: the API diff is what the model reads (as before)
#     W6  no base branch on the PR: no model call
#   Part U  the other three diff reads, each with the API at 406:
#     U1  brlad_ila_head_n scans the moved head from the local diff
#     U2  brlad_ila_note_rules writes its RULES line
#     U3  br_family_key gives the key the API diff gives
#     U4  a wrong local head keeps each one's failure arm
#   Z  0 network calls, 0 unplanned vendor calls
# Run: HARNESS_TEST_SANDBOX=1 bash tests/br-local-diff.bh-11869-test.sh
# hub-load: part W runs the whole resolver tick, which reads fleet-conf and calls agent-call; br_adjudicate is only reachable there.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
for c in jq git sha1sum; do command -v "$c" >/dev/null || { echo "$c missing — skipping"; exit 0; }; done
FRAG="$DIR/bin/blocked-resolver.d/bh-11869-pr-diff.sh"
[ -r "$FRAG" ] || bad "setup: bin/blocked-resolver.d/bh-11869-pr-diff.sh does not exist"

# shellcheck source=tests/lib/fixture-harness.sh
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
H="$T/h"; mkdir -p "$H/bin"
cp "$DIR/bin/blocked-resolver.sh" "$DIR/bin/fly-pool.sh" "$DIR/bin/merge-sweep.sh" "$DIR/bin/merge-conductor.sh" \
   "$DIR/bin/fleet-conf.sh" "$DIR/bin/project-of.sh" "$DIR/bin/box-for.sh" "$H/bin/" || exit 1
fx_br_harness "$DIR" "$T" || exit 1
[ -r "$FRAG" ] && { cp "$FRAG" "$H/bin/blocked-resolver.d/" || exit 1; }
cp "$DIR/bin/blocked-resolver.d/bh-9437-ironlaw-adj.sh" "$H/bin/blocked-resolver.d/" || exit 1
cat > "$H/bin/lib/hold.sh" <<'EOF'
hold_check() { printf 'clear\tno hold on this ticket\n'; return 0; }
hold_check_thread() { printf 'clear\tno-hold\n'; return 0; }
hold_is_pause()   { return 1; }
hold_is_abandon() { return 1; }
EOF
cat > "$H/bin/jobs-client.sh" <<EOF
queue_put() { printf '%s\n' "\$*" >> "$T/queue.txt"; echo queued; }
queue_done() { return 0; }
queue_list() { return 1; }
EOF
# The model: counts the call, keeps the prompt, rules ACCEPT.
cat > "$H/bin/agent-call.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$1" >> "$T/model.txt"
printf '%s' "\$6" > "$T/prompt.txt"
printf 'fixture reasoning\nACCEPT\n' > "\$5"
exit 0
EOF
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/net.txt"\nexit 7\n' "$T" > "$T/fakebin/curl"
chmod +x "$H/bin/agent-call.sh" "$T/fakebin/curl"
# shellcheck source=tests/lib/model-route-stub.sh
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
mrs_fixture "$H" tproj

# The git remote. main, the PR head (one flagged line that no API fixture has)
# and a second head with a binary file. git reaches it by insteadOf, so the
# lane's own https remote never leaves the box.
export GIT_CONFIG_NOSYSTEM=1
git config --global init.defaultBranch main
git config --global commit.gpgsign false
git config --global protocol.file.allow always
git config --global "url.$T/origin.git.insteadOf" "https://x-access-token@github.com/o/tproj.git"
git config --global "url.$T/origin.git.insteadOf" "https://github.com/o/tproj.git" --add
S="$T/seed"; git init -q --bare "$T/origin.git"; git init -q "$S"
mkdir -p "$S/src"; printf 'a\n' > "$S/src/ui.js"; git -C "$S" add -A; git -C "$S" commit -qm base; BASE=$(git -C "$S" rev-parse HEAD)
printf 'a\nif (window.confirm("from the local git diff")) go();\n' > "$S/src/ui.js"; git -C "$S" commit -qam pr; PRH=$(git -C "$S" rev-parse HEAD)
printf '\000\001\002' > "$S/logo.png"; git -C "$S" add -A; git -C "$S" commit -qm bin; BINH=$(git -C "$S" rev-parse HEAD)
git -C "$S" push -q "$T/origin.git" "$BASE:refs/heads/main" || { echo "seed push failed"; exit 1; }
pull() { git -C "$S" push -q -f "$T/origin.git" "$1:refs/pull/9/head" || bad "fixture: push of refs/pull/9/head"; }

URL="https://github.com/o/tproj/pull/9"
LOGF="$H/logs/blocked-resolver.log"
BRENV=(GH_TOKEN=pat-fixture MC_REPOS="$T/repos")
n() { if [ -f "$T/$1.txt" ]; then grep -c . "$T/$1.txt"; else echo 0; fi; }
RESET() { # RESET <pr head sha> [api diff status]
  local f
  for f in "$H/state/blocked-resolver" "$T/model.txt" "$T/prompt.txt" "$T/prdiff" "$T/st-diff" "$T/prbase"; do [ -e "$f" ] && scratch_rm "$f"; done
  : > "$LOGF"; printf '%s' "$1" > "$T/prhead"
  [ -n "${2:-}" ] && printf '%s' "$2" > "$T/st-diff"
  ROW "o/tproj#9" "iron-law (1 hit(s) on this head: src/ui.js (window.confirm()" "$URL"
}
adjs() { cat "$H/state/blocked-resolver/tproj/"*.json 2>/dev/null | jq -rs 'map(.adjudications // 0) | add // 0'; }
inprompt() { grep -qF -- "$1" "$T/prompt.txt" 2>/dev/null; }

RESET "$PRH" 406; pull "$PRH"; RUN
[ "$(n model)" = 1 ] && ok || bad "W1: THE BUG: a 406 diff must still be adjudicated, model calls $(n model): $(tail -3 "$LOGF")"
inprompt 'from the local git diff' && ok || bad "W1: the prompt must hold the flagged line of the local diff"
grep -q "local git diff of ${PRH:0:8}" "$LOGF" && ok || bad "W1: the resolver log says which diff it read: $(tail -4 "$LOGF")"
[ "$(adjs)" = 1 ] && ok || bad "W1: one adjudication is recorded, got $(adjs)"

RESET "$PRH" 403; RUN
[ "$(n model)" = 1 ] && inprompt 'from the local git diff' && ok || bad "W2: a 403 reads the local diff too (model $(n model)): $(tail -3 "$LOGF")"

RESET "$PRH" 406; pull "$BASE"; RUN
[ "$(n model)" = 0 ] && [ "$(adjs)" = 0 ] && ok || bad "W3: a wrong local head buys no ruling (model $(n model), counter $(adjs))"
grep -q 'the PR diff is UNVERIFIABLE (HTTP 406' "$LOGF" && ok || bad "W3: the say line stays: $(tail -3 "$LOGF")"

RESET "$BINH" 406; pull "$BINH"; RUN
[ "$(n model)" = 1 ] && inprompt 'from the local git diff' && ok || bad "W4: the text hits are ruled beside a binary file (model $(n model)): $(tail -3 "$LOGF")"
inprompt '1 binary file(s) were not scanned; this ruling does not cover them.' && ok || bad "W4: the prompt must say what was not scanned"

RESET "$PRH"; pull "$PRH"; printf '+++ b/src/ui.js\n+window.confirm("from the API")\n' > "$T/prdiff"; RUN
[ "$(n model)" = 1 ] && inprompt 'from the API' && ! inprompt 'from the local git diff' && ok || bad "W5: an API diff that answers is the one read (model $(n model))"
inprompt 'were not scanned' && bad "W5: no unscanned line on an API diff" || ok

RESET "$PRH" 406; : > "$T/prbase"; RUN
[ "$(n model)" = 0 ] && ok || bad "W6: no base branch, no diff, no ruling (model $(n model))"
rm -f "$T/prbase"

# ── Part U: the other three reads ─────────────────────────────────────────
# shellcheck source=tests/lib/br-9437.sh
. "$DIR/tests/lib/br-9437.sh" || exit 1
mkdir -p "$T/u"
bl9_extract "$DIR" "$T/u" br_file br_load br_save br_num br_json_edit br_set_field br_slug_of_url br_pr_field || exit 1
cat > "$T/u/drv.sh" <<EOF
set -u
export HARNESS="$H" MC_REPOS="$T/repos" GH_TOKEN=pat-fixture GH_REST_REASON="" GH_REST_STATUS=000
. "$H/bin/lib/merge-conductor-lib.sh"; mc_init
H="$H"; ST="$T/u/st"; LOG="$T/u/say.txt"; OBSERVE=0
STAMP() { printf '2026-12-24 00:00:00Z'; }
say() { printf '%s\n' "\$*" >> "\$LOG"; }
. "$T/u/fns.sh"
gh_rest() {
  case "\$*" in
    *application/vnd.github.v3.diff*)
      if [ -e "$T/u/api-ok" ]; then GH_REST_STATUS=200; cat "$T/u/api-ok"; return 0; fi
      GH_REST_STATUS=406; return 75 ;;
    "GET repos/o/tproj/pulls/9") GH_REST_STATUS=200; jq -nc --arg h "\$(cat "$T/prhead")" '{state:"open",head:{sha:\$h},base:{ref:"main"}}'; return 0 ;;
  esac
  printf 'gh_rest %s\n' "\$*" >> "$T/u/vendor.txt"; return 75
}
. "$H/bin/blocked-resolver.d/bh-9437-ironlaw-adj.sh"
[ -r "$FRAG" ] && . "$FRAG"
brlad_knob() { printf '%s' "\$2"; }
ilc_hits() { grep confirm "\$1"; }
ilc_covered() { cp "\$3" "$T/u/covered"; return 0; }
ila_put() { printf '%s\n' "\$2" >> "$T/u/ila.txt"; }
ilr_rules() { grep -c 'from the local git diff' "\$1"; }
ilr_join() { cat; }
. "$DIR/bin/lib/br/opt/family.sh"
EOF
U() { ( . "$T/u/drv.sh" >/dev/null 2>&1; "$@" ); }
ureset() { local f; for f in say.txt covered ila.txt api-ok note; do [ -e "$T/u/$f" ] && scratch_rm "$T/u/$f"; done; printf '%s' "$PRH" > "$T/prhead"; pull "$1"; }
RULED="{\"project\":\"tproj\",\"ila_ruled\":[{\"head\":\"$BASE\",\"verdict\":\"ACCEPT\"}]}"
headn() { brlad_ila_head_n tproj o-tproj-9 "$URL" "$RULED" 1; }

ureset "$PRH"; U headn
grep -q 'from the local git diff' "$T/u/covered" 2>/dev/null && [ "$(cat "$T/u/ila.txt" 2>/dev/null)" = "$PRH" ] && ok || bad "U1: the moved head is scanned from the local diff: $(cat "$T/u/say.txt" 2>/dev/null)"
ureset "$PRH"; U brlad_ila_note_rules tproj o-tproj-9 "$URL" "$T/u/note"
grep -qx 'RULES: 1' "$T/u/note" 2>/dev/null && ok || bad "U2: the REJECT note names the rules from the local diff: $(cat "$T/u/say.txt" 2>/dev/null)"
ureset "$PRH"; LOCALK=$(U br_family_key iron-law - "$URL")
git -C "$S" diff --no-color --no-renames "$BASE...$PRH" > "$T/u/api-ok"; APIK=$(U br_family_key iron-law - "$URL")
[ -n "$APIK" ] && [ "$LOCALK" = "$APIK" ] && ok || bad "U3: the family key of the local diff ('$LOCALK') is the API diff's ('$APIK')"
ureset "$BASE"; U headn; K=$(U br_family_key iron-law - "$URL"); U brlad_ila_note_rules tproj o-tproj-9 "$URL" "$T/u/note"
[ ! -e "$T/u/covered" ] && [ ! -e "$T/u/ila.txt" ] && [ -z "$K" ] && [ ! -s "$T/u/note" ] && ok || bad "U4: a wrong local head reads as no diff (key '$K')"
grep -q 'the diff of the moved head .* is unreadable' "$T/u/say.txt" && grep -q 'the REJECT note has no RULES line' "$T/u/say.txt" && ok || bad "U4: both failure lines stay: $(cat "$T/u/say.txt")"

[ ! -e "$T/net.txt" ] && ok || bad "Z: a network call: $(cat "$T/net.txt")"
[ ! -e "$T/u/vendor.txt" ] && ok || bad "Z: an unplanned REST call: $(cat "$T/u/vendor.txt")"
echo "br-local-diff.bh-11869-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
