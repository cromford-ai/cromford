#!/bin/bash
# tests/lead-authority.bh-3683-test.sh — BH-3683: the hub lead-review lane is the
# verdict authority. Since BH-5035 lead_authority_mode is lane only: a protected
# path is reported (rc 0, LA_PROTECTED_HIT=1) and the lane MERGE publishes; the
# authority row is not read; a stored `human` mode row is refused (rc 2, the
# status is withheld until a --source human verdict). Driven against a
# scratch harness carrying the real bin/lib/lead-authority.sh, bin/lead-verdict.sh
# and the conductor lib, with only these stubbed:
#   * gh   — GitHub REST: pulls/<n> answers $G/head (then $G/head-after-files
#            once a files page was read), pulls/<n>/files answers $G/files.json
#            ($G/files500 = 500, $G/filesfull = every page full), statuses POST
#            answers 201; every call logged to $G/calls;
#   * curl — the jobs worker: settings rows from $W/set/<key> ($W/set503 = an
#            outage), POST /api/verdicts, GET /api/verdicts (standing = $W/standing);
#            every call logged to $W/log, bodies to $W/posted, lead headers to $W/hdr;
#            GET /api/lead-protected-paths answered by tests/lib/lpp-stub.sh
#            (rows in $LPPF, seeded with the cromford globs; $DOWNF = 500);
#   * $H/bin/lane-alert.sh — records its argv in $T/alerts.
#   G  glob semantics, la_globs (the DB rows), _la_key
#   D  la_decide: scope, files, rename, unreadable, authority row not read, sources, rows unreadable
#   P  bin/lead-verdict.sh post: a lane MERGE on a protected PR publishes; a refused
#      mode row withholds (exit 5); human publishes
#   V  bin/lead-verdict.sh authority + usage
#   C  mc_enqueue_mergify obeys the same rule
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/lead-authority.bh-3683-test.sh
# TEST-CHANGE BH-4140: globs come from the DB, not the TSV
# TEST-CHANGE BH-5035: no mode row (lane) in reset; rc 1 cases now pin rc 0 with the hit, and a stored human mode row pins the rc 2 hold
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/lpp-stub.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

IN=example-org/cromford
OUT=example-org/demo-os
HEAD=aaaaaaaa11111111111111111111111111111111
HEAD2=bbbbbbbb22222222222222222222222222222222
G="$T/gh"; W="$T/worker"; mkdir -p "$G" "$W/set" "$T/fakebin" "$T/tmp" "$T/tok"
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr"; chmod +x "$T/fakebin/restpr"
LPPF="$T/lpp.json"; DOWNF="$T/lpp-down"
lpp_install "$T/fakebin" "$LPPF" "$DOWNF"
# The cromford lead_protected_paths rows: every cromford glob of catalog/lead-protected-paths.seed.tsv,
# as listed in the fixture below (suite F of lead-authority-db.bh-4148 pins the two equal).
BH_GLOBS_F="$DIR/tests/fixtures/lead-protected-paths.bh-4148.txt"
seed() { set -f; lpp_set "$LPPF" "$IN" $(cat "$BH_GLOBS_F"); set +f; }

cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$G/calls"
case "\$*" in
  *"api -i -X GET repos/"*"/pulls/"[0-9]*"/files"*)
    : > "$G/filesread"
    [ -e "$G/files500" ] && { restpr --raw 500 '{"message":"boom"}'; exit 0; }
    if [ -e "$G/filesfull" ]; then
      restpr --raw 200 "\$(jq -nc '[range(100) | {filename:"docs/f\(.).md"}]')"
    else
      case "\$*" in
        *"&page=1"*) restpr --raw 200 "\$(cat "$G/files.json" 2>/dev/null || echo '[]')" ;;
        *) restpr --raw 200 '[]' ;;
      esac
    fi ;;
  *"api -i -X GET repos/"*"/pulls/"[0-9]*)
    if [ -e "$G/filesread" ] && [ -f "$G/head-after-files" ]; then restpr OPEN "\$(cat "$G/head-after-files")"
    else restpr OPEN "\$(cat "$G/head")"; fi ;;
  *"api -i -X POST repos/"*"/statuses/"*) restpr --raw 201 '{"id":1}' ;;
  *"api -X POST repos/"*"/labels"*) exit 0 ;;
  *) echo "" ;;
esac
exit 0
EOF
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
m=GET; body=""; url=""; prev=""; hdrs=""
for a in "\$@"; do
  case "\$prev" in
    -X) m="\$a" ;;
    --data-binary) body="\$a" ;;
    -H) case "\$a" in @*) hdrs="\$hdrs\$(cat "\${a#@}")"\$'\n' ;; *) hdrs="\$hdrs\$a"\$'\n' ;; esac ;;
  esac
  case "\$a" in http*) url="\$a" ;; esac
  prev="\$a"
done
case "\$body" in @*) body=\$(cat "\${body#@}") ;; esac
p="\${url#https://jobs.test}"
printf '%s %s\n' "\$m" "\$p" >> "$W/log"
code=200; out='{}'
case "\$m \$p" in
$(lpp_curl_case m url body)
  "GET /api/settings/"*)
    k="\${p#/api/settings/}"
    if [ -e "$W/set503" ]; then code=503; out='{"error":"down"}'
    elif [ -f "$W/set/\$k" ]; then out=\$(jq -nc --arg k "\$k" --arg v "\$(cat "$W/set/\$k")" '{setting:{key:\$k,value:\$v}}')
    else code=404; out='{"error":"no such setting"}'; fi ;;
  "POST /api/verdicts")
    printf '%s\n' "\$body" >> "$W/posted"; printf '%s' "\$hdrs" > "$W/hdr"
    code=201; out=\$(jq -c '{verdict:(. + {id:21,created_at:"2026-09-30T10:00:00Z"})}' <<<"\$body") ;;
  "GET /api/verdicts?"*)
    out=\$(jq -nc --argjson s "\$(cat "$W/standing" 2>/dev/null || echo null)" '{rows:[], standing:\$s, truncated:false}') ;;
  *) code=404; out='{"error":"unknown endpoint","worker":"harness-jobs"}' ;;
esac
printf '%s\n%s' "\$out" "\$code"
EOF
chmod +x "$T/fakebin/gh" "$T/fakebin/curl"
printf 'lead-test-token\n' > "$T/tok/lead"; chmod 600 "$T/tok/lead"

H="$T/h"; mkdir -p "$H/bin/lib/jobs" "$H/logs" "$H/state"
cp "$DIR/bin/lead-verdict.sh" "$DIR/bin/jobs-client.sh" "$H/bin/"
cp "$DIR"/bin/lib/jobs/*.sh "$H/bin/lib/jobs/"
for f in verdict-status gh-rest gh-app-auth env-path lead-reviews verdicts hub-box lane-gate lead-authority; do
  [ -f "$DIR/bin/lib/$f.sh" ] && cp "$DIR/bin/lib/$f.sh" "$H/bin/lib/"
done
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s"\nexit 0\n' "$T/alerts" > "$H/bin/lane-alert.sh"
chmod +x "$H/bin/lane-alert.sh"

# TEST-CHANGE BH-10595: a --source human post is refused without the human
# verdict token, so P2's human post carries a 0600 fixture token file (it read
# the box's ~/.config default before, and posted with only the lead token).
printf 'human-fixture-token\n' > "$T/tok/human"; chmod 600 "$T/tok/human"
export PATH="$T/fakebin:$PATH" HARNESS="$H" HARNESS_SECRET=s JOBS_URL=https://jobs.test JOBS_RETRIES=0 \
  JOBS_BOX=box-hub TMPDIR="$T/tmp" LEAD_VERDICT_TOKEN_FILE="$T/tok/lead" GH_APP_TOKENS=0 \
  HUMAN_VERDICT_TOKEN_FILE="$T/tok/human"
unset LEAD_VERDICT_CONTEXT GH_TOKEN

reset() {
  rm -f "$G"/* "$W"/log "$W"/posted "$W"/hdr "$W"/standing "$W"/set503 "$W"/set/* "$T/alerts"
  scratch_rm "$H/state/lead-authority"
  rm -f "$LPPF" "$LPPF.raw" "$LPPF.log" "$DOWNF"; seed
  echo "$HEAD" > "$G/head"; echo '[{"filename":"README.md"}]' > "$G/files.json"
}
files() { printf '%s\n' "$@" | jq -Rsc 'split("\n") | map(select(length > 0)) | map({filename:.})' > "$G/files.json"; }
ghlog() { cat "$G/calls" 2>/dev/null; }
statuses() { ghlog | grep -c -- '-X POST repos/.*/statuses/'; }
filescalls() { ghlog | grep -c -- '/files?'; }
setgets() { cat "$W/log" 2>/dev/null | grep -c '^GET /api/settings/'; }
nalerts() { [ -f "$T/alerts" ] && grep -c . "$T/alerts" || echo 0; }
# lib <shell code> — the lib loaded the way a post loads it, in a subshell.
lib() { ( . "$H/bin/jobs-client.sh" >/dev/null 2>&1; . "$H/bin/lib/verdicts.sh" 2>/dev/null
          . "$H/bin/lib/verdict-status.sh" 2>/dev/null; eval "$1" ) 2>"$T/lib.err"; }
decide() { lib "la_decide $1 $2 $HEAD $3; echo \"rc=\$? reason=\${LA_REASON:-}\""; }
cli() { bash "$H/bin/lead-verdict.sh" "$@" 2>"$T/cli.err"; }

[ -f "$DIR/bin/lib/lead-authority.sh" ] && ok || bad "bin/lib/lead-authority.sh does not exist"
# TEST-CHANGE BH-4140: globs come from the DB, not the TSV. The TSV check is now
# a check on the fixture the rows are seeded from (seed() reads it).
[ -s "$BH_GLOBS_F" ] && ok || bad "$BH_GLOBS_F is missing or empty: seed() would serve no rows"

# ============================================================================
# G. globs
# ============================================================================
reset
R=$(lib '_la_match config/mergify/repos/cromford.conf "config/mergify/**" && echo y1
         _la_match catalog/switches.d/audit-off.json "catalog/switches.d/*-off.json" && echo y2
         _la_match catalog/switches.d/blocked-resolver-disabled.json "catalog/switches.d/*-off.json" && echo n3
         _la_match docs/.mergify.yml.md .mergify.yml && echo n4
         _la_match .mergify.yml .mergify.yml && echo y5')
[ "$(tr '\n' ' ' <<<"$R")" = "y1 y2 y5 " ] && ok || bad "G1 glob semantics (want 'y1 y2 y5 ', got '$(tr '\n' ' ' <<<"$R")')"
# G2: la_globs is the DB rows and nothing else (the settings row that used to
# add globs no longer governs: tests/lead-authority-db.bh-4148-test.sh D6).
reset
R=$(lib "la_globs $IN"); RC=$?
WANT=$(cat "$BH_GLOBS_F")
[ "$RC" = 0 ] && [ "$R" = "$WANT" ] && grep -qx '.mergify.yml' <<<"$R" && ok || bad "G2 la_globs = the DB rows (rc $RC): $R"
# G4 (2026-10-01): the paths that ENFORCE this file (the conductor's publish
# path), CI, and the agent secret-read guard (BH-3689) are protected too.
reset
R=$(lib "la_globs $IN")
[ "$R" = "$WANT" ] && ok || bad "G4 la_globs = the fixture's lead_protected_paths rows: $R"
for g in 'bin/lib/mc/\*\*' 'bin/merge-conductor.sh' '.github/workflows/\*\*' 'bin/secret-read-guard.py' \
         'bin/secret-read-guard-install.sh' 'rules/settings.json'; do
  grep -qx "$g" <<<"$R" && ok || bad "G4 the DB rows must protect $g: $R"
done
R=$(lib '_la_match bin/lib/mc/queue.sh "bin/lib/mc/**" && echo y1
         _la_match .github/workflows/harness-ci.yml ".github/workflows/**" && echo y2
         _la_match bin/merge-conductor-backstop.sh bin/merge-conductor.sh && echo n3')
[ "$(tr '\n' ' ' <<<"$R")" = "y1 y2 " ] && ok || bad "G4 conductor/CI paths match (want 'y1 y2 ', got '$(tr '\n' ' ' <<<"$R")')"
R=$(lib '_la_key example-org/Cromford'); RC=$?
[ "$RC" = 0 ] && [ "$R" = example-org.cromford ] && ok || bad "G3 _la_key lowercases and dots the slug (rc $RC, '$R')"
lib "_la_key example-org/$(printf 'x%.0s' {1..40})" >/dev/null; RC=$?
[ "$RC" = 2 ] && ok || bad "G3 a slug whose extras key would pass 64 chars is rc 2 (rc $RC)"

# ============================================================================
# D. la_decide
# ============================================================================
reset; files .mergify.yml
R=$(decide "$OUT" 41 lead)
[ "${R%% *}" = rc=0 ] && [ "$(filescalls)" = 0 ] && [ "$(setgets)" = 0 ] && ok \
  || bad "D1 an out-of-scope repo is rc 0 with no files read and no settings read ($R, files $(filescalls), settings $(setgets))"
reset
R=$(decide "$IN" 7 lead)
[ "${R%% *}" = rc=0 ] && [ "$(filescalls)" -ge 1 ] && ok || bad "D2 in scope, README only, no row = rc 0 ($R, err $(cat "$T/lib.err"))"
reset; files README.md .mergify.yml
R=$(decide "$IN" 7 lead)
[ "${R%% *}" = rc=0 ] && grep -qF 'touches protected paths: .mergify.yml; cleared to merge on the lead verdict (lead_authority_mode=lane)' <<<"$R" && ok \
  || bad "D3 .mergify.yml in the files = rc 0 naming it, cleared on the lane verdict ($R)"
reset; echo '[{"filename":"bin/x.sh","previous_filename":"bin/lead-verdict.sh","status":"renamed"}]' > "$G/files.json"
R=$(decide "$IN" 7 lead)
[ "${R%% *}" = rc=0 ] && grep -q 'touches protected paths: .*bin/lead-verdict.sh' <<<"$R" && ok || bad "D4 a rename out of a protected path is protected ($R)"
reset; echo '[{"filename":"bin/lib/verdicts.sh","status":"removed"}]' > "$G/files.json"
R=$(decide "$IN" 7 lead)
[ "${R%% *}" = rc=0 ] && grep -q 'touches protected paths: bin/lib/verdicts.sh' <<<"$R" && ok || bad "D4 a deleted protected file is protected ($R)"
reset; touch "$G/files500"
R=$(decide "$IN" 7 lead)
[ "${R%% *}" = rc=2 ] && ok || bad "D5 a files page answering 500 = rc 2 ($R)"
reset; touch "$G/filesfull"
R=$(decide "$IN" 7 lead)
[ "${R%% *}" = rc=2 ] && [ "$(filescalls)" = 30 ] && ok || bad "D5 a full 30th page = rc 2 after 30 reads ($R, files $(filescalls))"
reset; echo "$HEAD2" > "$G/head-after-files"
R=$(decide "$IN" 7 lead)
[ "${R%% *}" = rc=2 ] && grep -q 'head moved' <<<"$R" && ok || bad "D5 a head that moved during the file read = rc 2 ($R)"
# BH-5035: la_decide never reads the authority row, whatever it holds.
authgets() { cat "$W/log" 2>/dev/null | grep -c '^GET /api/settings/lead_authority\.example-org\.cromford$'; }
for v in human:precision human junk HUMAN lane; do
  reset; printf '%s' "$v" > "$W/set/lead_authority.example-org.cromford"
  R=$(decide "$IN" 7 lead)
  [ "$R" = 'rc=0 reason=no protected path' ] && [ "$(authgets)" = 0 ] && ok \
    || bad "D6 authority row $v = rc 0 on an unprotected PR, row not read ($R, $(authgets) reads)"
done
reset; printf human > "$W/set/lead_authority_mode"
R=$(decide "$IN" 7 lead)
[ "${R%% *}" = rc=2 ] && grep -q "reads 'human', a value BH-5035 retired" <<<"$R" && ok || bad "D6 a stored human mode row = rc 2, the retired reason ($R)"
reset; touch "$W/set503"
R=$(decide "$IN" 7 lead)
[ "${R%% *}" = rc=2 ] && ok || bad "D6 a settings outage = rc 2 ($R)"
reset; files .mergify.yml
R=$(decide "$IN" 7 human)
[ "${R%% *}" = rc=0 ] && [ "$(filescalls)" = 0 ] && [ "$(setgets)" = 0 ] && ok || bad "D7 source=human = rc 0 with no read ($R)"
reset; files .mergify.yml
jq -nc --arg h "$HEAD" '{verdict:"MERGE",source:"human",id:5,created_at:"x",head_sha:$h}' > "$W/standing"
R=$(decide "$IN" 7 conductor)
[ "${R%% *}" = rc=0 ] && ok || bad "D8 conductor with a standing human MERGE = rc 0 on a protected PR ($R)"
jq -nc --arg h "$HEAD" '{verdict:"MERGE",source:"lead",id:6,created_at:"x",head_sha:$h}' > "$W/standing"
R=$(decide "$IN" 7 conductor)
[ "${R%% *}" = rc=0 ] && grep -q 'cleared to merge on the lead verdict' <<<"$R" && ok || bad "D8 conductor with a standing lead MERGE = rc 0 with the lane hit ($R)"
reset; touch "$DOWNF"
R=$(decide "$OUT" 41 lead)
[ "${R%% *}" = rc=2 ] && grep -q 'the protected paths of example-org/demo-os could not be read' <<<"$R" && ok \
  || bad "D9 worker 500 on the route, no cache = rc 2 for an out-of-scope repo too ($R)"
rm -f "$DOWNF"

# ============================================================================
# P. bin/lead-verdict.sh post
# ============================================================================
reset; files README.md .mergify.yml
cli post "$IN" 7 "$HEAD" MERGE --source lead --note "lead-review:9" >/dev/null; RC=$?
[ "$RC" = 0 ] && ok || bad "P1 a lane MERGE on a protected PR exits 0 (rc $RC, err $(cat "$T/cli.err"))"
[ "$(jq -r .note "$W/posted" 2>/dev/null)" = 'lead-review:9 authority:lane-protected' ] && ok \
  || bad "P1 the row is recorded with the lane token: $(cat "$W/posted" 2>/dev/null)"
[ "$(statuses)" = 1 ] && ghlog | grep -- '/statuses/' | grep -q -- '-f state=success' && ok || bad "P1 one success status on a protected PR: $(ghlog | grep statuses)"
reset; files README.md .mergify.yml; printf human > "$W/set/lead_authority_mode"
cli post "$IN" 7 "$HEAD" MERGE --source lead --note "lead-review:9" >/dev/null; RC=$?
[ "$RC" = 5 ] && [ "$(statuses)" = 0 ] && [ "$(jq -r .note "$W/posted" 2>/dev/null)" = 'lead-review:9 authority:human-required' ] && ok \
  || bad "P1 a stored human mode row withholds: exit 5, no status, advice row (rc $RC, $(cat "$W/posted" 2>/dev/null))"
grep -q 'BH-5035 retired' "$T/cli.err" && grep -q -- '--source human' "$T/cli.err" && ok || bad "P1 stderr names the refused row and --source human: $(cat "$T/cli.err")"
grep -q 'x-lead-verdict-client: 4' "$W/hdr" 2>/dev/null && ok || bad "P5 the lead post sends x-lead-verdict-client: 4"
reset; files README.md .mergify.yml
cli post "$IN" 7 "$HEAD" MERGE --source human >/dev/null; RC=$?
L=$(ghlog | grep -- "-X POST repos/$IN/statuses/$HEAD")
[ "$RC" = 0 ] && grep -q -- '-f state=success' <<<"$L" && grep -q -- '-f context=lead-verdict' <<<"$L" && ok \
  || bad "P2 a human MERGE on a protected PR publishes success (rc $RC, $L, err $(cat "$T/cli.err"))"
reset; files .mergify.yml
cli post "$IN" 7 "$HEAD" BLOCK --source lead >/dev/null; RC=$?
[ "$RC" = 0 ] && ghlog | grep -- '/statuses/' | grep -q -- '-f state=failure' && ok || bad "P3 a lane BLOCK on a protected PR still publishes failure (rc $RC)"
reset
cli post "$IN" 7 "$HEAD" MERGE --source lead >/dev/null; RC=$?
[ "$RC" = 0 ] && ghlog | grep -- '/statuses/' | grep -q -- '-f state=success' && ok || bad "P4 a lane MERGE on an unprotected in-scope PR publishes (rc $RC, err $(cat "$T/cli.err"))"
[ "$(jq -r '.note // ""' "$W/posted" 2>/dev/null)" = '' ] && ok || bad "P4 no authority token on a published row"
reset; files .mergify.yml; touch "$G/files500"
cli post "$IN" 7 "$HEAD" MERGE --source lead >/dev/null; RC=$?
[ "$RC" = 5 ] && [ "$(statuses)" = 0 ] && ok || bad "P6 an undecidable authority withholds too (rc $RC, statuses $(statuses))"

# ============================================================================
# V. the authority verb and usage
# ============================================================================
reset
OUTV=$(cli authority "$IN"); RC=$?
[ "$RC" = 0 ] && grep -q 'in scope: yes' <<<"$OUTV" && grep -q '^globs (lead_protected_paths, from db): ' <<<"$OUTV" \
  && grep -qx '  \.mergify\.yml' <<<"$OUTV" && grep -qF 'authority: lane (no row; not read by la_decide since BH-5035)' <<<"$OUTV" \
  && ok || bad "V1 authority prints scope, globs and the row (rc $RC): $OUTV $(cat "$T/cli.err")"
files .mergify.yml
OUTV=$(cli authority "$IN" 7 "$HEAD")
grep -q 'a lead MERGE publishes (touches protected paths: .mergify.yml' <<<"$OUTV" && ok || bad "V1 with pr+sha it prints the decision: $OUTV"
OUTV=$(cli authority "$OUT")
grep -q "in scope: no (no live lead_protected_paths rows; the lane is the authority)" <<<"$OUTV" && ok || bad "V1 an out-of-scope repo says so: $OUTV"
[ "$(statuses)" = 0 ] && [ ! -f "$W/posted" ] && ok || bad "V1 the authority verb writes nothing"
cli >/dev/null; grep -q '5 (post)' "$T/cli.err" && ok || bad "V1 usage prints the exit-5 line: $(cat "$T/cli.err")"

# ============================================================================
# C. mc_enqueue_mergify
# ============================================================================
enq() { (
  . "$H/bin/jobs-client.sh" >/dev/null 2>&1
  . "$DIR/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
  mc_mergify_command() { printf '%s\n' "$3" >> "$G/asked"; return 0; }
  mc_queue_state() { printf 'queued'; }
  mc_mergify_witness() { return 1; }
  MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 mc_enqueue_mergify "$IN" "https://github.com/$IN/pull/7" "$HEAD"
) 2>"$T/enq.err"; }
reset; files .mergify.yml
jq -nc --arg h "$HEAD" '{verdict:"MERGE",source:"lead",id:6,created_at:"x",head_sha:$h}' > "$W/standing"
OUTC=$(enq); RC=$?
# BH-5035: under lane (the only mode) a protected PR with a standing lead MERGE
# gets the conductor's success status and asks nobody.
ghlog | grep -- "/statuses/$HEAD" | grep -q -- '-f state=success' && ok \
  || bad "C1 a lane MERGE on a protected PR gets the conductor's status (rc $RC, out $OUTC): $(ghlog | grep statuses)"
! ls "$H/state/lead-authority/"human-needed-* >/dev/null 2>&1 && [ "$(nalerts)" = 0 ] && ok \
  || bad "C1 no human-needed marker and no beat under lane: $(cat "$T/alerts" 2>/dev/null)"
reset; files .mergify.yml; printf human > "$W/set/lead_authority_mode"
jq -nc --arg h "$HEAD" '{verdict:"MERGE",source:"lead",id:6,created_at:"x",head_sha:$h}' > "$W/standing"
OUTC=$(enq); RC=$?
[ "$RC" = 3 ] && [ "$(statuses)" = 0 ] && ! grep -q -- "/labels" <<<"$(ghlog)" && [ ! -s "$G/asked" ] \
  && grep -q 'BH-5035 retired' <<<"$OUTC" && ok \
  || bad "C1 a stored human mode row holds: rc 3, no status, no label, no ask, the retired reason (rc $RC, out $OUTC)"
enq >/dev/null
[ "$(statuses)" = 0 ] && ! grep -q -- "/labels" <<<"$(ghlog)" && ok || bad "C4 a second enqueue on the same head still holds: $(ghlog | grep -E 'statuses|labels')"
reset; files .mergify.yml
jq -nc --arg h "$HEAD" '{verdict:"MERGE",source:"human",id:5,created_at:"x",head_sha:$h}' > "$W/standing"
enq >/dev/null
ghlog | grep -- "/statuses/$HEAD" | grep -q -- '-f state=success' && [ "$(nalerts)" = 0 ] && ok \
  || bad "C2 a standing human MERGE lets the conductor publish success: $(ghlog | grep statuses)"
reset; touch "$G/files500"
OUTC=$(enq); RC=$?
[ "$RC" = 3 ] && [ "$(statuses)" = 0 ] && ! grep -q -- '/labels' <<<"$(ghlog)" && grep -q 'lead authority could not be decided' <<<"$OUTC" && ok \
  || bad "C3 an undecidable authority = rc 3, no label, no status (rc $RC, out $OUTC)"
reset
# TEST-CHANGE BH-8935: no PR is cleared for the queue with no verdict row of
# any kind, so the C5 PR carries the builder's record APPROVE (the shape every
# harness-built PR has). The assert is unchanged.
mkdir -p "$H/builds/bh3683-c5-BH-7-1"
printf 'PR_CREATED https://github.com/%s/pull/7\n' "$IN" > "$H/builds/bh3683-c5-BH-7-1/RESULT"
printf 'TIER: 2\nVERDICT: APPROVE\n' > "$H/builds/bh3683-c5-BH-7-1/review.md"
OUTC=$(enq)
ghlog | grep -- "/statuses/$HEAD" | grep -q -- '-f state=success' && ok || bad "C5 an unprotected in-scope PR still gets the conductor's status: $OUTC"

echo "lead-authority: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
