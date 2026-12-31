#!/bin/bash
# tests/main-ruleset.bh-11957-test.sh — BH-11957 (F37, F101): GitHub itself
# requires a verdict that our App wrote.
#
# The finding: Mergify accepts any status NAMED harness-verdict or lead-verdict,
# so a builder token could post one on its own PR. A GitHub ruleset on main
# requires `merge-verdict` from one App id, and vs_publish is its one writer.
#
#   C  bin/main-ruleset.sh check: rc 0 active + pinned + no bypass actor, rc 1
#      absent, inactive, unpinned, bypassed or off main, rc 75 unreadable
#   A  apply: refused while no open queued head carries merge-verdict from the
#      App, and when that read fails (0 writes); creates one ruleset by name,
#      updates it the second time; what it writes is what check reads
#   L  plan writes nothing
#   V  vs_publish posts merge-verdict: the case table of the plan
#   W  a head that edits .github/** or .mergify.yml needs a lead or human MERGE
#   E  bin/lead-verdict.sh post (the production caller) ends in merge-verdict
#   R  readiness-report ci.verdict_pinned: pass, fail, unknown, skipped
#
# The fake gh keeps the statuses it is sent and fails on any path no case
# seeded. The fake curl is the jobs worker. 0 network calls.
# Run from anywhere: bash tests/main-ruleset.bh-11957-test.sh
# hub-load: bin/lead-verdict.sh post is the production caller of vs_publish, and it reads the jobs client.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/lpp-stub.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }

SLUG=example-org/cromford
SHA=aaaaaaaa11111111111111111111111111111111
OLD=bbbbbbbb22222222222222222222222222222222
APP=fixture-hub-app; APPID=4242
G="$T/gh"; W="$T/worker"; mkdir -p "$G" "$W" "$T/fakebin" "$T/tmp" "$T/tok"
lpp_install "$T/fakebin" "$T/lpp.json" "$T/lpp-down"
# gone <path...> — scratch_rm checks each path is inside the scratch tree.
gone() { local p; for p in "$@"; do scratch_rm "$p" || exit 1; done; }

# The fake gh: `gh api -i -X <M> <path> [args]` (gh_rest) and `gh api <path>`
# (the readiness report). An answer is $G/r/<M>_<path with / ? & = as _>, line
# 1 the status, then the body. The statuses of a sha live in $G/st/<sha>.
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
G="$G"
EOF
cat >> "$T/fakebin/gh" <<'EOF'
[ "$1" = api ] || { echo "gh $*" >> "$G/unseeded"; exit 1; }
shift; inc=0; m=GET; path=""; st=""; ctx=""; in=""; q=""
while [ $# -gt 0 ]; do
  case "$1" in
    -i) inc=1; shift ;;
    -X) m="$2"; shift 2 ;;
    -H|--jq|-q) [ "$1" = -H ] || q="$2"; shift 2 ;;
    --input) in="$2"; shift 2 ;;
    -f|-F) case "$2" in state=*) st="${2#state=}" ;; context=*) ctx="${2#context=}" ;; esac; shift 2 ;;
    *) path="$1"; shift ;;
  esac
done
printf '%s %s %s %s\n' "$m" "$path" "$ctx" "$st" >> "$G/calls"
send() { # <status> <body>
  if [ "$inc" = 1 ]; then printf 'HTTP/2.0 %s X\r\nContent-Type: application/json\r\n\r\n%s\n' "$1" "$2"
  elif [ -n "$q" ]; then jq -r "$q" <<<"$2"; else printf '%s\n' "$2"; fi
  case "$1" in 2*) exit 0 ;; *) [ "$inc" = 1 ] || echo "gh: error (HTTP $1)" >&2; exit 1 ;; esac
}
f="$G/r/${m}_$(tr '/?&=' '____' <<<"$path")"
[ -z "$in" ] || cp "$in" "$G/sent.json"
if [ -f "$f" ]; then send "$(head -n 1 "$f")" "$(tail -n +2 "$f")"; fi
s="${path%%/status?per_page=100}"; s="${s%%/statuses?per_page=100}"; s="$G/st/${s##*/}"
case "$m $path" in
  "POST "*/statuses/*|"GET "*/commits/*/status?per_page=100|"GET "*/commits/*/statuses?per_page=100)
    mkdir -p "$G/st"; [ -s "$s" ] || echo '[]' > "$s" ;;
esac
case "$m $path" in
  "POST "*/statuses/*)
    if [ -e "$G/limit-once-$ctx" ]; then   # one secondary rate limit, then an answer
      rm "$G/limit-once-$ctx"
      printf 'HTTP/2.0 403 X\r\nRetry-After: 1\r\n\r\n%s\n' '{"message":"You have exceeded a secondary rate limit"}'; exit 1
    fi
    [ ! -e "$G/deny-$ctx" ] || send 403 '{"message":"Resource not accessible"}'
    jq -c --arg c "$ctx" --arg s "$st" '[{context:$c, state:$s, creator:{login:"fixture-hub-app[bot]"}}] + .' "$s" > "$s.n" && mv "$s.n" "$s"
    send 201 '{"id":1}' ;;
  "GET "*/commits/*/status?per_page=100)
    send 200 "$(jq -c 'reduce .[] as $e ([]; if any(.[]; .context == $e.context) then . else . + [$e] end) | {state:"x", total_count:length, statuses:.}' "$s")" ;;
  "GET "*/commits/*/statuses?per_page=100) send 200 "$(cat "$s")" ;;
esac
echo "$m $path" >> "$G/unseeded"
exit 1
EOF
# The jobs worker: the standing verdict of a head is $W/standing (absent = none,
# `down` = 500). POST /api/verdicts makes the posted row the standing one.
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
URL="\${!#}"; M=GET; D=""
while [ \$# -gt 0 ]; do case "\$1" in -X) M="\$2"; shift 2 ;; --data-binary) D="\$2"; shift 2 ;; *) shift ;; esac; done
case "\$M \$URL" in
$(lpp_curl_case M URL D)
  "POST "*/api/verdicts)
    row=\$(jq -c '. + {id:21,created_at:"2026-12-28T10:00:00Z"}' <<<"\$D"); printf '%s' "\$row" > "$W/standing"
    printf '{"verdict":%s}\n201\n' "\$row" ;;
  "GET "*/api/verdicts\?*)
    [ "\$(cat "$W/standing" 2>/dev/null)" != down ] || { printf '{"error":"x"}\n500\n'; exit 0; }
    printf '{"standing":%s}\n200\n' "\$(cat "$W/standing" 2>/dev/null || echo null)" ;;
  *) printf '{"error":"unknown endpoint"}\n404\n' ;;
esac
EOF
chmod +x "$T/fakebin/gh" "$T/fakebin/curl"
printf 'fixture-lead\n' > "$T/tok/lead"; printf 'fixture-human\n' > "$T/tok/human"; chmod 600 "$T/tok"/*

H="$T/h"; mkdir -p "$H/bin/lib/jobs" "$H/logs" "$H/state" "$H/config/github" "$H/env"
for s in bin/lead-verdict.sh bin/main-ruleset.sh bin/readiness-report.sh bin/jobs-client.sh; do
  scratch_install_closure "$s" "$H" >/dev/null || bad "closure install of $s"
done
cp "$DIR/config/github/main-ruleset.json" "$H/config/github/" || bad "no config/github/main-ruleset.json"
# The App: --app-slug answers $G/app (absent = rc 1, as gh-token.sh does).
printf '#!/bin/bash\ncase "$*" in *--app-slug) cat "%s/app" 2>/dev/null || exit 1 ;; *) exit 1 ;; esac\n' "$G" > "$H/bin/gh-token.sh"
chmod +x "$H/bin/gh-token.sh"
export PATH="$T/fakebin:$PATH" HARNESS="$H" HARNESS_SECRET=fixture JOBS_URL=https://jobs.test JOBS_RETRIES=0 \
  JOBS_BOX=mac-lead TMPDIR="$T/tmp" GH_APP_TOKENS=0 GH_ETAG=0 \
  LEAD_VERDICT_TOKEN_FILE="$T/tok/lead" HUMAN_VERDICT_TOKEN_FILE="$T/tok/human"
unset LEAD_VERDICT_CONTEXT GH_TOKEN GH_APP_PROFILE READINESS_GH

# seed <METHOD> <path> <status> <body>
seed() { mkdir -p "$G/r"; printf '%s\n%s\n' "$3" "$4" > "$G/r/$1_$(tr '/?&=' '____' <<<"$2")"; }
reset() {
  gone "$G/r" "$G/st" "$G/calls" "$G/sent.json" "$G/deny-merge-verdict" "$G/deny-lead-verdict" "$W/standing"
  echo "$APP" > "$G/app"; seed GET "apps/$APP" 200 "{\"id\":$APPID,\"slug\":\"$APP\"}"
}
posts() { local n; n=$(grep -cE '^(POST|PUT|PATCH|DELETE) ' "$G/calls" 2>/dev/null); echo "${n:-0}"; }

# ============================================================================
# C. check
# ============================================================================
# RS <jq edit> — a ruleset detail: what apply sends, plus the edit.
RS() { jq -c --argjson i "$APPID" "(.rules[].parameters.required_status_checks[]?.integration_id) = \$i | . + {id:7, source_type:\"Repository\"} | $1" "$H/config/github/main-ruleset.json"; }
LISTP="repos/$SLUG/rulesets?includes_parents=true&per_page=100&page=1"
CK='.rules[].parameters.required_status_checks[]?'
rules() { # rules <jq edit>|none
  if [ "$1" = none ]; then seed GET "$LISTP" 200 '[]'; return; fi
  seed GET "$LISTP" 200 "$(RS "$1" | jq -c '[{id, name, target, enforcement, source_type}]')"
  seed GET "repos/$SLUG/rulesets/7" 200 "$(RS "$1")"
}
chk() { # chk <case> <want rc> <want word>
  local out rc
  out=$(bash "$H/bin/main-ruleset.sh" check 2>&1); rc=$?
  [ "$rc" = "$2" ] && [[ $out == *"$3"* ]] && ok || bad "$1: want rc $2 '$3', got rc $rc '$out'"
  [ "$(posts)" = 0 ] && ok || bad "$1: check wrote: $(cat "$G/calls")"
}
reset; rules '.';                                chk "C1 pinned, active, no bypass" 0 enforced
reset; rules none;                               chk "C2 absent" 1 "no active ruleset"
reset; rules '.enforcement = "evaluate"';        chk "C3 evaluate only" 1 evaluate
reset; rules '.enforcement = "disabled"';        chk "C4 disabled" 1 disabled
reset; rules "$CK.integration_id = null";        chk "C5 no integration id" 1 "not pinned"
reset; rules "$CK.integration_id = 9";           chk "C6 another App" 1 "not pinned"
reset; rules '.bypass_actors = [{"actor_id":5,"actor_type":"RepositoryRole","bypass_mode":"always"}]'; chk "C7 a bypass actor" 1 bypass
reset; rules 'del(.bypass_actors)';              chk "C8 bypass list hidden from this credential" 75 bypass
reset; rules '.conditions.ref_name.include = ["refs/heads/release"]'; chk "C9 not on main" 1 "refs/heads/main"
reset; rules '.conditions.ref_name.exclude = ["refs/heads/main"]';    chk "C10 main excluded" 1 "refs/heads/main"
reset; rules "$CK.context = \"lead-verdict\"";   chk "C11 another context" 1 "no active ruleset"
reset; seed GET "$LISTP" 500 '{}';               chk "C12 list 500" 75 unreadable
reset; seed GET "$LISTP" 404 '{}';               chk "C13 list 404 (repo not visible)" 75 unreadable
reset; seed GET "$LISTP" 200 '{"message":"x"}';  chk "C14 the list is not a list" 75 unreadable
reset; rules '.'; seed GET "repos/$SLUG/rulesets/7" 500 '{}'; chk "C15 detail 500" 75 unreadable
reset; rules '.'; gone "$G/app";                 chk "C16 the App did not answer" 75 unreadable
reset; rules '.'; seed GET "apps/$APP" 200 '{"id":"x"}';      chk "C17 App id is not a number" 75 unreadable
reset; rules '.'; seed GET "apps/$APP" 200 "{\"id\":$APPID,\"slug\":\"other\"}"; chk "C18 another App's answer" 75 unreadable
reset; rules none; gone "$G/app";                chk "C19 absent needs no App read" 1 "no active ruleset"
# The good ruleset is on page 2 of the list.
reset; rules '.'
seed GET "repos/$SLUG/rulesets?includes_parents=true&per_page=100&page=2" 200 "$(RS . | jq -c '[{id, name, target, enforcement, source_type}]')"
seed GET "$LISTP" 200 "$(jq -nc '[range(100) | {id:(. + 1000), name:"tag \(.)", target:"tag", enforcement:"active"}]')"
chk "C20 page 2 of the list is read" 0 enforced
# An admin's shell on the hub has no HARNESS (docs/MERGIFY.md gives the bare command).
unset HARNESS
reset; rules '.';                                chk "C21 no HARNESS in the shell" 0 enforced
export HARNESS="$H"

# ============================================================================
# A. apply    L. plan
# ============================================================================
PULLS="repos/$SLUG/pulls?state=open&base=main&per_page=100&page=1"
queued() { seed GET "$PULLS" 200 "[{\"number\":5,\"labels\":[],\"head\":{\"sha\":\"$OLD\"}},{\"number\":6,\"labels\":[{\"name\":\"merge-queue\"}],\"head\":{\"sha\":\"$SHA\"}}]"; }
carry() { mkdir -p "$G/st"; printf '[{"context":"%s","state":"success","creator":{"login":"%s"}}]' "$2" "$3" > "$G/st/$1"; }
app() { OUT=$(bash "$H/bin/main-ruleset.sh" apply 2>&1); RC=$?; }
refuse() { # refuse <case> <rc>
  app; [ "$RC" = "$2" ] && [ "$(posts)" = 0 ] && ok || bad "$1: want rc $2 and 0 writes, got rc $RC, $(posts) write(s): $OUT"; }
reset; rules none; queued;                                         refuse "A1 the queued head has no merge-verdict" 1
reset; rules none; seed GET "$PULLS" 200 '[]';                     refuse "A2 nothing is queued" 1
reset; rules none; queued; carry "$OLD" merge-verdict "$APP[bot]"; refuse "A3 only a head that is not queued carries it" 1
reset; rules none; queued; carry "$SHA" merge-verdict 'builder[bot]'; refuse "A4 another App wrote it" 1
reset; rules none; queued; carry "$SHA" lead-verdict "$APP[bot]";  refuse "A5 only lead-verdict" 1
reset; rules none; seed GET "$PULLS" 500 '{}';                     refuse "A6 the pull list is unreadable" 75
reset; rules none; queued; seed GET "repos/$SLUG/commits/$SHA/statuses?per_page=100" 500 '{}'; refuse "A7 the statuses are unreadable" 75
reset; rules none; queued; carry "$SHA" merge-verdict "$APP[bot]"; gone "$G/app"; refuse "A8 no App id" 75
reset; seed GET "$LISTP" 500 '{}'; queued; carry "$SHA" merge-verdict "$APP[bot]"; refuse "A9 the ruleset list is unreadable" 75
reset; rules none; queued; carry "$SHA" merge-verdict "$APP[bot]"
seed POST "repos/$SLUG/rulesets" 201 '{"id":7}'; app
grep -q "^POST repos/$SLUG/rulesets " "$G/calls" && [ "$(posts)" = 1 ] && ok || bad "A10 one create: rc $RC $OUT / $(cat "$G/calls" 2>&1)"
jq -e --argjson i "$APPID" '.enforcement == "active" and .target == "branch" and .bypass_actors == []
  and .conditions.ref_name == {include:["refs/heads/main"], exclude:[]}
  and [.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]] == [{context:"merge-verdict", integration_id:$i}]' "$G/sent.json" >/dev/null 2>&1 \
  && ok || bad "A10 body: $(cat "$G/sent.json" 2>&1)"
# Round-trip: GitHub now serves what apply sent; check and a second apply read it.
cp "$G/sent.json" "$T/sent1" 2>/dev/null || echo '{}' > "$T/sent1"
seed GET "$LISTP" 200 "$(jq -c '[{id:7,source_type:"Repository"} + {name,target,enforcement}]' "$T/sent1")"
seed GET "repos/$SLUG/rulesets/7" 200 "$(jq -c '. + {id:7}' "$T/sent1")"
gone "$G/calls"; chk "A11 check reads what apply wrote" 0 enforced
seed PUT "repos/$SLUG/rulesets/7" 200 '{"id":7}'; gone "$G/calls"; app
[ "$RC" = 0 ] && [ "$(posts)" = 1 ] && grep -q "^PUT repos/$SLUG/rulesets/7 " "$G/calls" && ok || bad "A12 the second apply updates the one ruleset: rc $RC $OUT"
seed PUT "repos/$SLUG/rulesets/7" 403 '{"message":"Must have admin rights"}'; app
[ "$RC" = 1 ] && [[ $OUT == *"admin rights"* ]] && ok || bad "A13 a refused write is rc 1 and says why: rc $RC $OUT"
reset; rules none
OUT=$(bash "$H/bin/main-ruleset.sh" plan 2>&1); RC=$?
[ "$RC" = 0 ] && [ "$(posts)" = 0 ] && [[ $OUT == *create* ]] && [[ $OUT == *"$APPID"* ]] && ok || bad "L1 plan: rc $RC, $(posts) writes: $OUT"
bash "$H/bin/main-ruleset.sh" frob >/dev/null 2>&1; [ $? = 2 ] && ok || bad "L2 an unknown verb is rc 2"

# ============================================================================
# V. vs_publish and merge-verdict
# ============================================================================
URL="https://github.com/$SLUG/pull/6"
FILES="repos/$SLUG/pulls/6/files?per_page=100&page=1"
STATP="repos/$SLUG/commits/$SHA/status?per_page=100"
fl() { printf '%s\n' "$@" | jq -Rnc '[inputs | {filename:.}]'; }
# pr <head> <base> <changed_files> <file...> — PR 6 and page 1 of its files.
pr() { local h="$1" b="$2" n="$3"; shift 3
  seed GET "repos/$SLUG/pulls/6" 200 "{\"number\":6,\"state\":\"open\",\"changed_files\":$n,\"head\":{\"sha\":\"$h\"},\"base\":{\"ref\":\"$b\"}}"
  seed GET "$FILES" 200 "$(fl "$@")"; }
had() { mkdir -p "$G/st"; printf '[{"context":"%s","state":"%s","creator":{"login":"x"}}]' "$1" "$2" > "$G/st/$SHA"; }
stands() { printf '{"verdict":"%s","source":"%s","id":9,"created_at":"2026-12-28T09:00:00Z"}' "$1" "$2" > "$W/standing"; }
mv_state() { local s; s=$(jq -r '[.[] | select(.context == "merge-verdict")][0].state // "absent"' "$G/st/$SHA" 2>/dev/null); echo "${s:-absent}"; }
# pub <case> <want merge-verdict state> <context> <state> [url]
PSLUG=""
pub() {
  local c="$1" want="$2" ctx="$3" st="$4" out
  out=$( . "$H/bin/lib/verdict-status.sh"; LEAD_VERDICT_CONTEXT="$ctx" vs_publish "${PSLUG:-$SLUG}" "$SHA" "$st" d "${5-$URL}" 2>"$T/vs.err"; echo "rc=$? st=$GH_REST_STATUS")
  [ "$out" = "rc=0 st=201" ] && ok || bad "$c: vs_publish's rc, stdout and GH_REST_STATUS do not change, got '$out'"
  [ "$(mv_state)" = "$want" ] && ok || bad "$c: want merge-verdict=$want, got $(mv_state) ($(cat "$T/vs.err"))"
}
plain() { pr "$SHA" main 1 bin/x.sh; }
reset; plain;                              pub "V1 lead success alone" success lead-verdict success
reset; plain;                              pub "V2 harness success alone" success harness-verdict success
reset; plain; had harness-verdict success; pub "V3 both success" success lead-verdict success
reset; plain; had harness-verdict failure; pub "V4 lead success, harness failure" failure lead-verdict success
reset; plain; had lead-verdict failure;    pub "V5 harness success, lead failure" failure harness-verdict success
reset; plain; had lead-verdict error;      pub "V6 error is a failure" failure harness-verdict success
reset; plain;                              pub "V7 a BLOCK" failure lead-verdict failure
reset; plain;                              pub "V8 no verdict stands (retract)" pending lead-verdict pending
reset; plain; had harness-verdict failure; pub "V9 a republished success clears its own failure" success harness-verdict success
reset; plain; seed GET "$STATP" 500 '{}';  pub "V10 unreadable statuses" pending lead-verdict success
reset; plain; seed GET "$STATP" 200 '{"total_count":140,"statuses":[{"context":"lead-verdict","state":"success"}]}'
                                           pub "V11 a partial status page" pending lead-verdict success
reset; plain;                              pub "V12 prequeue-verdict is not a verdict" absent prequeue-verdict success
reset; plain; PSLUG=example-org/demo-os;     pub "V13 another repo gets no merge-verdict" absent lead-verdict success; PSLUG=""
reset; plain; : > "$G/deny-merge-verdict"; pub "V14 a refused merge-verdict post" absent lead-verdict success
[ "$(grep -c . "$T/vs.err")" = 1 ] && grep -q 'merge-verdict.*NOT published' "$T/vs.err" && ok || bad "V14 one stderr line: $(cat "$T/vs.err")"
reset; plain; : > "$G/deny-lead-verdict"
( . "$H/bin/lib/verdict-status.sh"; vs_publish "$SLUG" "$SHA" success d "$URL" ) 2>/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(mv_state)" = absent ] && ok || bad "V15 a refused verdict writes no merge-verdict (rc $rc, $(mv_state))"
reset; plain; : > "$G/limit-once-lead-verdict"
                                           pub "V16 a verdict stored by the retry" success lead-verdict success
grep -q 'after one retry' "$T/vs.err" && ok || bad "V16 the retry path did not run: $(cat "$T/vs.err")"

# ============================================================================
# W. a head that changes .github/** or .mergify.yml
# ============================================================================
for f in .github/workflows/ci.yml .github/CODEOWNERS .mergify.yml; do
  reset; pr "$SHA" main 2 bin/x.sh "$f";                    pub "W1 $f, builder success only" pending harness-verdict success
  reset; pr "$SHA" main 2 bin/x.sh "$f"; stands MERGE lead; pub "W2 $f, a lead MERGE stands" success lead-verdict success
done
reset; pr "$SHA" main 1 .mergify.yml; stands MERGE-WITH-NOTES human; pub "W3 a human MERGE stands" success harness-verdict success
reset; pr "$SHA" main 1 .mergify.yml; stands MERGE box;     pub "W4 a box row is not a lead" pending harness-verdict success
reset; pr "$SHA" main 1 .mergify.yml; stands BLOCK lead;    pub "W5 a lead BLOCK stands" pending harness-verdict success
reset; pr "$SHA" main 1 .mergify.yml; echo down > "$W/standing"; pub "W6 the verdict is unreadable" pending harness-verdict success
reset; pr "$SHA" main 2 docs/.github-notes.md docs/.mergify.yml.md; pub "W7 a docs file whose name holds .github" success harness-verdict success
reset; pr "$SHA" main 1 x; seed GET "$FILES" 500 '{}';      pub "W8 unreadable files" pending harness-verdict success
reset; pr "$SHA" main 3 bin/x.sh bin/y.sh;                  pub "W9 the file list is short of changed_files" pending harness-verdict success
reset; pr "$SHA" main 101 x
seed GET "$FILES" 200 "$(jq -nc '[range(100) | {filename:"bin/f\(.)"}]')"
seed GET "repos/$SLUG/pulls/6/files?per_page=100&page=2" 200 "$(fl .github/workflows/ci.yml)"
                                                            pub "W10 the edit is on page 2" pending harness-verdict success
stands MERGE lead;                                          pub "W10b the same with a lead MERGE" success lead-verdict success
reset; pr "$SHA" main 1 x; seed GET "$FILES" 200 '[{"filename":"docs/ci.yml","previous_filename":".github/workflows/ci.yml"}]'
                                                            pub "W11 a rename out of .github" pending harness-verdict success
reset; pr "$OLD" main 1 bin/x.sh;                           pub "W12 the PR's head is another sha: its files are not this sha's" pending harness-verdict success
reset; pr "$SHA" feature 1 bin/x.sh;                        pub "W13 the PR is not based on main: a retarget changes its files" pending harness-verdict success
ASSOC="repos/$SLUG/commits/$SHA/pulls?per_page=100"
one="{\"number\":6,\"state\":\"open\",\"head\":{\"sha\":\"$SHA\"},\"base\":{\"ref\":\"main\"}}"
reset; plain; seed GET "$ASSOC" 200 "[$one]";               pub "W14 no PR url: the number comes from the sha" success harness-verdict success https://example.test/r.md
reset; pr "$SHA" main 1 .mergify.yml; seed GET "$ASSOC" 200 "[$one]"; pub "W15 the same, with an edit" pending harness-verdict success ""
reset; plain; seed GET "$ASSOC" 200 '[]';                   pub "W16 no PR for the sha" pending harness-verdict success ""
reset; plain; seed GET "$ASSOC" 500 '{}';                   pub "W17 the PR number is unreadable" pending harness-verdict success ""
reset; plain; seed GET "$ASSOC" 200 "[$one]";               pub "W18 a url of another repo is not used" success harness-verdict success "https://github.com/other/cromford/pull/99"

# ============================================================================
# E. the production caller
# ============================================================================
reset; pr "$SHA" main 1 .mergify.yml; seed GET "repos/$SLUG/pulls/6/reviews" 200 '[]'
bash "$H/bin/lead-verdict.sh" post "$SLUG" 6 "$SHA" MERGE >/dev/null 2>"$T/cli.err"; RC=$?
[ "$RC" = 0 ] && [ "$(mv_state)" = success ] && ok || bad "E1 a lead MERGE post on a .mergify.yml head: rc $RC, merge-verdict $(mv_state) ($(cat "$T/cli.err"))"
reset; pr "$SHA" main 1 .mergify.yml
bash "$H/bin/lead-verdict.sh" post "$SLUG" 6 "$SHA" BLOCK >/dev/null 2>"$T/cli.err"; RC=$?
[ "$RC" = 0 ] && [ "$(mv_state)" = failure ] && ok || bad "E2 a lead BLOCK post: rc $RC, merge-verdict $(mv_state) ($(cat "$T/cli.err"))"

# ============================================================================
# R. readiness ci.verdict_pinned
# ============================================================================
REPO="$T/repo"; mkdir -p "$REPO"; cp -R "$DIR/tests/fixtures/readiness/b-ready/." "$REPO/"; git -C "$REPO" init -q
git -C "$REPO" remote add origin "https://github.com/$SLUG.git"
rr() { # rr <case> <want status> [env...]
  local c="$1" want="$2" got; shift 2
  env "$@" bash "$H/bin/readiness-report.sh" "$REPO" --no-run --json > "$T/rr.json" 2>"$T/rr.err"
  got=$(jq -r '[.checks[] | select(.id == "ci.verdict_pinned") | .status] | join(",")' "$T/rr.json" 2>/dev/null)
  [ "$got" = "$want" ] && ok || bad "$c: want '$want', got '$got' ($(jq -r '.checks[] | select(.id == "ci.verdict_pinned") | .detail' "$T/rr.json" 2>/dev/null) $(head -c 300 "$T/rr.err"))"
}
UN=$(grep -vE "/rulesets|/apps/|/reviews" "$G/unseeded" 2>/dev/null | sort -u)
[ -z "$UN" ] && ok || bad "a case read a path nobody seeded: $UN"
reset; rules '.';                    rr "R1 pinned" pass
reset; rules none;                   rr "R2 absent" fail
reset; seed GET "$LISTP" 500 '{}';   rr "R3 unreadable is never a pass" unknown
reset; rules 'del(.bypass_actors)';  rr "R4 the bypass list is hidden" unknown
reset; rules '.';                    rr "R5 GitHub is off" skipped READINESS_GH=0
mv "$H/bin/main-ruleset.sh" "$T/mr.away"
reset; rules '.';                    rr "R6 no script on this box" unknown
mv "$T/mr.away" "$H/bin/main-ruleset.sh"
git -C "$REPO" remote set-url origin https://github.com/acme/x.git
reset;                               rr "R7 another repo has no such row" ""

# The config names the context the writer posts.
[ "$( . "$H/bin/lib/verdict-status.sh"; vs_merge_context)" = "$(jq -r "$CK.context" "$H/config/github/main-ruleset.json")" ] \
  && ok || bad "config/github/main-ruleset.json and vs_merge_context name different contexts"

echo "main-ruleset.bh-11957: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
