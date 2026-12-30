#!/bin/bash
# tests/shell-words.bh-11952-test.sh — bin/lib/shell-words.py, driven for real.
#
# The parser turns a shell command string into the simple commands bash would
# run. bin/iron-law-guard.sh judges those records (BH-11952). Every case sends
# text on stdin to the real script and compares the records it prints. Nothing
# in this file runs a guarded command: they are all text for the parser.
#
#   S separators   K keywords      Q quotes       H heredocs    W wrappers
#   N runners      C recursion     V variables    B braces      I interpreters
#   F files that are written and run             R round trip   U unparsed (rc 3)
#   Z every shell file in bin/lib parses (the parser accepts real bash)
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/shell-words.bh-11952-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PARSER="${PARSER_OVERRIDE:-$DIR/bin/lib/shell-words.py}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# recs <text> — one line per command record: words joined with one space, with
# the subshell edges left out and a newline in a word shown as ⏎. rc in $RC.
recs() {
  printf '%s' "$1" | timeout 20 python3 -I -S "$PARSER" > "$T/out" 2>"$T/err"; RC=$?
  GOT=$(jq -r 'select(.kind != "enter" and .kind != "leave") | (if .kind == "cmd" then "" else .kind + ":" end) + (.words | map(gsub("\n"; "⏎")) | join(" "))' "$T/out")
  # The same with ‹ › around a word that holds a space: one word is not four.
  GOTW=$(jq -r 'select(.kind != "enter" and .kind != "leave") | (if .kind == "cmd" then "" else .kind + ":" end) + (.words | map(gsub("\n"; "⏎") | if test(" ") then "‹" + . + "›" else . end) | join(" "))' "$T/out")
}
# has <id> <text> <line>: one record is exactly <line>.
has() {
  recs "$2"
  [ "$RC" = 0 ] && grep -qxF -- "$3" <<<"$GOTW" && ok || bad "$1 want the record '$3' (rc $RC), got: $GOTW :: $2"
}
# hasnt <id> <text> <line>: it parses, and no record is <line>.
hasnt() {
  recs "$2"
  [ "$RC" = 0 ] && ! grep -qxF -- "$3" <<<"$GOTW" && ok || bad "$1 must not have the record '$3' (rc $RC), got: $GOTW :: $2"
}
# all <id> <text> <every record, one per line>
all() {
  recs "$2"
  [ "$RC" = 0 ] && [ "$GOT" = "$3" ] && ok || bad "$1 want exactly [$3] (rc $RC), got [$GOT] :: $2"
}
field() { printf '%s' "$1" | timeout 20 python3 -I -S "$PARSER" | jq -r "$2"; }
eq() { [ "$2" = "$3" ] && ok || bad "$1 want '$3', got '$2'"; }

M="gh pr merge 5"

# --- S separators -------------------------------------------------------------
for sep in $'\n' ';' ' & ' ' && ' ' || ' ' | ' ' |& ' $' \\\n ; ' $' # note\n'; do
  all "S1 separator $(printf %q "$sep")" "echo ok$sep$M" $'echo ok\n'"$M"
done
all S2 "echo 'a; $M' \"b && $M\" c\\;d" "echo a; $M b && $M c;d"
all S3 "cmd 2>&1 &> f; $M >& g" $'cmd\n'"$M"
eq  S4 "$(field 'cmd 2>&1 &> f >> g < h' '.redirects | map(.op + .target) | join(" ")')" '2>&1 &>f >>g <h'
all S5 "($M)" "$M"
all S6 $'gh \\\n pr merge 5' "$M"
all S7 "echo a#b # $M" 'echo a#b'

# --- K keywords ----------------------------------------------------------------
has K1  "if true; then $M; fi" "$M"
has K2  "if false; then :; elif $M; then :; else :; fi" "$M"
has K3  "while $M; do sleep 1; done" "$M"  # soak-ok: text the parser reads; it never runs
has K4  "until false; do $M; done" "$M"
has K5  "! $M" "$M"
has K6  "time $M" "$M"
has K7  "time -p $M" "$M"
has K8  "coproc $M" "$M"
has K9  "coproc N { $M; }" "$M"
has K10 "{ $M; }" "$M"
has K11 "f() { $M; }" "$M"
has K12 "function f { $M; }" "$M"
has K13 "case x in a|b) $M ;; *) : ;; esac" "$M"
has K14 "for t in a b; do $M; done" "$M"
has K15 "for ((i=0; i<3; i++)); do $M; done" "$M"
has K16 "for t in a b; do :; done" "for:for t in a b"
has K17 "[[ \$x =~ ^(a|b)\$ && y < z ]] && $M" "$M"
has K18 "if (true) then $M; fi" "$M"
all K19 'echo if then "do"' 'echo if then do'
hasnt K20 '"if" x' 'x'

# --- Q quotes --------------------------------------------------------------------
for w in '"gh"' "'gh'" 'g\h' "g''h" "\$'\\x67h'" "\$'gh'" '/usr/bin/gh' '\gh'; do
  recs "$w pr merge 5"
  eq "Q1 command name of $w" "$(jq -r .cmd "$T/out")" gh
done
all Q2 "echo \"it's\" 'a \"b\"' \"a\\\"b\"" "echo it's a \"b\" a\"b"
eq  Q3 "$(field "echo '\$HOME' \"\$HOME\" *.x '*.x' \"[a]\"" '.flags | join(",")')" ',,v,g,,'
all Q4 "x \"\${a:-it's}\" y" "x \${a:-it's} y"
all Q5 "x \"\${a//\\'/}\" \"\${#a}\" y" "x \${a//\\'/} \${#a} y"

# --- H heredocs --------------------------------------------------------------------
all H1 $'cat > f <<\'E\'\n'"$M"$'\nE\necho z' $'cat\necho z'
all H2 $'bash <<\'E\'\n'"$M"$'\nE' $'bash\n'"$M"
all H3 $'cat <<\'E\' | bash\n'"$M"$'\nE' $'cat\nbash\n'"$M"
# \x3c is `<`: see the same note in tests/iron-law-guard.bh-11952-test.sh.
has H4 $'cat <\x3cE | sed s/a/b/ | sh\n'"$M"$'\nE' "$M"
has H5 $'cat <<E\n$('"$M"$')\nE' "$M"
has H6 $'cat <<E\n`'"$M"$'`\nE' "$M"
hasnt H7 $'cat <<\'E\'\n$('"$M"$')\nE' "$M"
has H8 $'echo "<<E"\n'"$M" "$M"
has H9 $'echo $((1 << 2))\n'"$M" "$M"
has H10 $'cat <<\'E\'\n'"$M" "$M"                                  # no end marker: judged
has H11 $'some-tool <<\'E\'\n'"$M"$'\nE' "$M"                      # unknown receiver: judged as shell
has H12 "bash <<<'$M'" "$M"
has H13 $'cat <<-E\n\tx\n\tE\n'"$M" "$M"
has H14 $'cat <<\'A\' <<\'B\'\nx\nA\ny\nB\n'"$M" "$M"
has H15 $'while read x; do bash; done <<\'E\'\n'"$M"$'\nE' "$M"
hasnt H16 $'while read x; do echo "$x"; done <<\'E\'\n'"$M"$'\nE' "$M"
hasnt H17 $'git commit -m "$(cat <<\'E\'\nit\'s\n'"$M"$'\nE\n)"' "$M"
eq  H18 "$(field $'cat <<\'E\'\nl1\nl2\nE' .stdin)" $'l1\nl2'

# --- W wrappers ---------------------------------------------------------------------
while IFS= read -r w; do
  [ -n "$w" ] || continue
  has "W1 $w" "$w $M" "$M"
done <<'WRAP'
sudo
sudo -n
sudo -nu root
sudo -u root --
sudo --user=root
sudo A=b
doas -u root
env
env -i A=b
env -u X
env -u X -C /tmp
nice -n 10
nice -10
ionice -c2 -n 7
nohup
timeout 5
timeout -k 5 --signal=KILL 60
stdbuf -oL -e L
setsid -w
command
command -p
builtin
exec -a x
/usr/bin/time -f %e
xargs -n 1 -P 4
xargs -r0
flock -n /run/l
flock -w 5 /run/l
chroot --userspec=a:b /srv
watch -n 5
rtk
rtk proxy
A=1 B="x y"
sudo env A=b nice -n 5 timeout 9
WRAP
has   W2 "env -S '$M'" "$M"
has   W3 "env -S 'gh pr' merge 5" "$M"
has   W4 "flock /tmp/l -c '$M'" "$M"  # soak-ok: text the parser reads; it never runs
has   W5 "echo 5 | xargs gh pr merge" "$M"
has   W6 "echo merge | xargs -I{} gh pr {} 5" "$M merge"
hasnt W7 "command -v gh pr" "gh pr"
eq    W8 "$(field "sudo --weird x $M" '.words | join(" ")')" "--weird x $M"
eq    W8b "$(field "sudo -nZ x $M" '.words | join(" ")')" "-nZ x $M"
eq    W9 "$(field "A=1 sudo B=2 env C=3 x" '.env | join(",")')" 'A=1,B=2,C=3'
eq    W10 "$(field "sudo -n env x" '.via | join(",")')" 'sudo,env'
has   W11 "find . -name x -exec $M \\;" "$M"
has   W12 "find . -execdir bash -c '$M' \\;" "$M"
has   W13 "su - root -c '$M'" "$M"

# --- N runners -----------------------------------------------------------------------
while IFS='|' read -r want text; do
  [ -n "$text" ] || continue
  recs "$text"
  grep -qx "$want" <<<"$(jq -r '.cmd' "$T/out")" && ok || bad "N1 want the command $want, got $(jq -rc .cmd "$T/out" | tr '\n' ' '):: $text"
done <<'RUN'
vercel|npx vercel@latest --prod
vercel|npx --yes vercel --prod
vercel|npx -p vercel@32 -c "vercel --prod"
vc|npx --package=vercel vc --prod
vercel|npx @vercel/cli@3 deploy
prisma|npx prisma@5.1.0 db push
prisma|npm exec -- prisma@latest db push
prisma|pnpm dlx prisma@5 db push
prisma|pnpm -C app exec prisma db push
vercel|yarn dlx vercel --prod
vercel|bunx vercel@latest
prisma|bun x prisma db push
pnpm|pnpm prisma db push
npm|npm run build
RUN

# --- C recursion -----------------------------------------------------------------------
for t in "x \$($M)" "x \"\$($M)\"" "x \`$M\`" "diff <($M) y" "tee >($M)" "eval '$M'" "eval \"$M\"" \
         "bash -c '$M'" "bash -lc '$M'" "sh -ec '$M'" "bash -c -l '$M'" "bash -euo pipefail -c '$M'" \
         "bash --rcfile x -c '$M'" "zsh -c \"bash -c '$M'\"" "trap '$M' EXIT" "echo '$M' | bash" \
         "printf '%s\\n' '$M' | sh -s" "eval \"\$(echo '$M')\"" "bash <(echo '$M')" "x=\$($M)" \
         "x \${y:-\$($M)}" "echo \$((1 + \$($M)))" "a=(\$($M))" "{ echo '$M'; } | bash"; do
  has C1 "$t" "$M"
done
has   C2 'bash bin/x.sh a' 'bin/x.sh a'
has   C3 'bash -n bin/x.sh' 'bash -n bin/x.sh'
eq    C4 "$(printf '(cd /a); cd /b' | timeout 20 python3 -I -S "$PARSER" | jq -r .kind | tr '\n' ' ')" 'enter cmd leave cmd '
eq    C5 "$(printf %s "bash -c 'it'\\''s $M'" | timeout 20 python3 -I -S "$PARSER" | jq -r 'select(.kind=="unparsed").text')" "it's $M"

# --- V variables -------------------------------------------------------------------------
has   V1 "X=gh; \$X pr merge 5" "$M"
has   V2 "C='$M'; \$C" "$M"
eq    V3 "$(field "C='$M'; \"\$C\"" '.words | length' | tr '\n' ' ')" '0 1 '     # quoted: one word, not four
has   V4 "A=(gh pr merge 5); \"\${A[@]}\"" "$M"
has   V5 "export X=gh; \${X} pr merge 5" "$M"
recs "X=gh; read X; \$X pr merge 5"
eq    V6 "$(jq -r 'select(.words[1]=="pr").cmd_flags' "$T/out")" v  # assigned twice: not resolved
recs "X=ls; (X=gh); \$X pr merge 5"
eq    V7 "$(jq -r 'select(.words[1]=="pr").cmd_flags' "$T/out")" v
has   V8 "\$X $M" "$M"                                             # an unset $X leaves the rest
eq    V9 "$(field '"$D"/bin/x.sh' '.cmd + ":" + .cmd_flags')" 'x.sh:'
# A glob or a quoted expansion can be a wrapper: the words after it are a command too.
eq    V10 "$(field 'g[h] pr' '.cmd + ":" + .cmd_flags' | tr '\n' ' ')" 'g[h]:g pr: '
eq    V10b "$(field '"$SUDO" gh pr' '.cmd' | tr '\n' ' ')" '$SUDO gh '
eq    V10c "$(field '"$SHELL" -c "gh pr"' '.cmd' | tr '\n' ' ' | grep -c ' gh ')" 1

# --- B braces ----------------------------------------------------------------------------
all B1 '{gh,pr,merge,5}' "$M"
all B2 'rm /tmp/x{y,/../../z} {a,b{c,d}}' 'rm /tmp/xy /tmp/x/../../z a bc bd'  # soak-ok: text the parser reads; it never runs
all B3 "echo '{a,b}' {a} \"{c,d}\" {}" 'echo {a,b} {a} {c,d} {}'
eq  B4 "$(field 'rm /x/{1..3}' '.flags | join(",")')" ',b'

# --- I interpreters ------------------------------------------------------------------------
eq I1 "$(field "python3 -c 'import os'" '.kind + ":" + .text')" $'interp:-c\nimport os'
eq I2 "$(printf 'python3 - <<%s\nimport os\nE\n' "'E'" | timeout 20 python3 -I -S "$PARSER" | jq -r '.kind + ":" + .text')" $'interp:-\nimport os'
eq I3 "$(field "sudo node -e 'x()'" .kind)" interp
eq I4 "$(field "python3.12 -c x" .kind)" interp

# --- F a file that the same text writes and runs ----------------------------------------------
has   F1 $'cat > /tmp/x.sh <<\'E\'\n'"$M"$'\nE\nbash /tmp/x.sh' "$M"  # soak-ok: text the parser reads; it never runs
has   F2 $'tee x.sh <<\'E\'\n'"$M"$'\nE\nchmod +x x.sh; ./x.sh' "$M"
has   F3 "echo '$M' > x; . ./x" "$M"
has   F4 "echo '$M' > x; cat x | bash" "$M"
has   F5 "echo '$M' > x; bash < x" "$M"
hasnt F6 "echo '$M' > x; cat x" "$M"

# --- R round trip ------------------------------------------------------------------------------
W=$'a\nb\tc "q" \'s\' \\ é 漢 $x `y` {a,b} *'
TEXT="echo $(printf '%q' "$W") ''"
eq R1 "$(field "$TEXT" '.words[1]')" "$W"
eq R1b "$(field "$TEXT" '.words | length')" 3
mapfile -d '' -t NUL < <(printf '%s' "$TEXT" | timeout 20 python3 -I -S "$PARSER" --nul)
eq R1c "${NUL[6]:-}" "$W"
eq R1d "${NUL[0]:-}|${NUL[1]:-}|${NUL[2]:-}|${NUL[3]:-}|${#NUL[@]}" 'cmd|echo||3|14'

# The same word as `printf %q` writes it in the C locale: each byte is one octal escape.
eq R2 "$(field "x \$'\\303\\251 \\346\\274\\242 \\xc3\\xa9 \\u00e9'" '.words[1]')" 'é 漢 é é'
mapfile -d '' -t NUL < <(printf '%s' "x \$'a\\377b'" | timeout 20 python3 -I -S "$PARSER" --nul)
eq R2b "$(printf '%s' "${NUL[6]:-}" | od -An -tx1 | tr -d ' \n')" 61ff62

# --- L the limits come from the settings rows; a bad value is the fallback
lim() { printf '%s' "$2" | env "$1" timeout 20 python3 -I -S "$PARSER" >/dev/null 2>&1; echo $?; }
eq L1 "$(lim IRON_LAW_PARSE_MAX_BRACE=16 'echo {a,b}{a,b}{a,b}{a,b}{a,b}')" 3
eq L2 "$(lim IRON_LAW_PARSE_MAX_BRACE=999999 'echo {a,b}{a,b}{a,b}{a,b}{a,b}')" 0
eq L3 "$(lim IRON_LAW_PARSE_MAX_BRACE=x 'echo {a,b}{a,b}{a,b}{a,b}{a,b}')" 0
eq L4 "$(lim IRON_LAW_PARSE_MAX_RECORDS=1000 "$(printf 'a\n%.0s' $(seq 1 1100))")" 3

# --- U unparsed: exit 3, nothing on stdout -------------------------------------------------------
DEEP=$(printf '$(%.0s' {1..300})
for t in "$M"$'\necho \'' 'echo "a' 'echo $(gh' 'echo `gh' 'echo ${x' '(gh' 'gh)' 'if true; then x' 'x; }' \
         '[[ a' 'case x in a) y' 'a=(b' "echo \$'x" 'cat <(gh' 'fi' 'x >' "$DEEP"; do
  recs "$t"
  [ "$RC" = 3 ] && [ ! -s "$T/out" ] && ok || bad "U1 want rc 3 and no records, got rc $RC '$GOT' :: ${t:0:60}"
  [ -s "$T/err" ] && ! grep -q Traceback "$T/err" && ok || bad "U2 no one-line reason on stderr: $(head -c 200 "$T/err") :: ${t:0:60}"
done

# --- Z real bash ------------------------------------------------------------------------------------
N=0
for f in "$DIR"/bin/lib/*.sh; do
  [ "$N" -lt 60 ] || break
  N=$((N+1))
  timeout 20 python3 -I -S "$PARSER" --nul < "$f" >/dev/null 2>"$T/err" || bad "Z1 refused a valid script ${f#"$DIR"/}: $(head -c 200 "$T/err")"
done
[ "$N" -gt 20 ] && ok || bad "Z1 checked only $N files"

echo "shell-words: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
