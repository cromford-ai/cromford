#!/bin/bash
# tests/queue-risk-globs.bh-10643-test.sh — BH-10643: the source of each
# queue-solo label, the end of a batch-victim label, a fragment-aware shadow
# score, the operator rule's solo paths and the daily QRISK_SHARE line
# (bin/lib/queue-risk.sh).
#
#   G1-G7  qr_score: fragment paths count neither registry nor shared_lib; a
#          bin/lib path counts shared_lib only with 3+ sourcing lanes; a
#          solo_paths hit routes solo; unreadable rows fall back; each seed
#          equals its fallback
#   S1-S8  qr_enqueue_step: the recorded source (scorer, batch-victim, manual,
#          unknown) and the label action per source
#   B1-B10 the batch-victim label ends at the next enqueue; a manual one stays
#   M1-M5  the manual-label warn alert (removes nothing)
#   D1-D8  the daily QRISK_SHARE line and the solo-share alert
#   R1     the console badge parser reads the two new reason tokens
#   E1     B1 through the real mc_enqueue_mergify (bin/lib/mc/queue.sh)
#
# The source of a label rides in the `reasons` text of the queue_risk_scores
# row as two +0 tokens, queue:+0(solo|batch) and solo-source:+0(<source>[ by
# <actor>]). No worker change.
#
# Stubs only: setting_get, gh_rest_var, gh, _jobs_req and the attempt ledger
# answer from files in each case's own scratch dir. With no rows.json the
# _jobs_req stub answers the earlier-row GET from the record POSTs it kept, so
# a read-back reads what the writer wrote. 0 network calls.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/queue-risk-globs.bh-10643-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

QR_LIB="$DIR/bin/lib/queue-risk.sh"
FRAG="$DIR/worker/jobs/schema.d/202611301149-bh-10643-queue-risk-globs.sql"
SLUG=example-org/cromford
# setting_get from $ROWS (`key<TAB>value`): no line is rc 2, __RC1__ is rc 1.
SETTING_STUB='setting_get() { local v; v=$(awk -F"\t" -v k="$1" '"'"'$1 == k { print $2; f = 1 } END { exit !f }'"'"' "$ROWS") || return 2; [ "$v" = __RC1__ ] && return 1; printf "%s" "$v"; }'
ROWS="$T/rows0"; : > "$ROWS"

# lanes <root> <n> <rel> — n top-level lanes in <root>/bin that source bin/lib/<rel>,
# each in a different real shape.
lanes() {
  local root="$1" n="$2" rel="$3" i
  mkdir -p "$root/bin/lib"
  for ((i = 1; i <= n; i++)); do
    case $((i % 3)) in
      1) printf '#!/bin/bash\n. "$H/bin/lib/%s" || exit 1\n' "$rel" ;;
      2) printf '#!/bin/bash\nsource "$(dirname "$0")/lib/%s"\n' "$rel" ;;
      0) printf '#!/bin/bash\n[ -r x ] && . "$H/bin/lib/%s" 2>/dev/null\n' "$rel" ;;
    esac > "$root/bin/lane-$rel-$i.sh"
  done
}
# sc <root> <path>... — qr_score's line, root as HARNESS ("" = no root).
sc() {
  local root="$1"; shift
  printf '%s\n' "$@" > "$T/files"
  ( unset H HARNESS; [ -n "$root" ] && HARNESS="$root"; eval "$SETTING_STUB"; . "$QR_LIB"; qr_score "$T/files" 10 "$#" "$SLUG" 41 ) 2>"$T/sc.err"
}
f1() { cut -f1 <<<"$1"; }
froute() { cut -f3 <<<"$1"; }
freasons() { cut -f4 <<<"$1"; }

# ── G1: fragment paths count neither registry nor shared_lib ────────────────
R="$T/r"; lanes "$R" 3 foo.sh
O=$(sc "$R" catalog/lanes.d/merge-conductor.knobs.d/MC_X.json)
[ "$(f1 "$O")" = 0 ] && [ "$(froute "$O")" = batch ] && ok || bad "G1 a knob-only PR scores 0 and batches: '$O' $(cat "$T/sc.err")"
O=$(sc "$R" catalog/shared-contracts.d/a.tsv config/rb-plan.d/0001.txt bin/lib/foo.d/x.sh)
[ "$(f1 "$O")" = 0 ] && [ "$(froute "$O")" = batch ] && ok || bad "G1 catalog/*.d, config/*.d and bin/*.d fragments score 0: '$O'"
O=$(sc "$R" bin/merge-conductor.d/bh-1-x.sh config/rb-plan.d/0001.txt)
[ "$(f1 "$O")" = 0 ] && ok || bad "G1 a bin/merge-conductor.d fragment + config/rb-plan.d scores 0: '$O'"
# a fragment ahead of a real registry path does not hide it
O=$(sc "$R" catalog/x.d/a.tsv cron/x.cron)
[ "$(f1 "$O")" = 25 ] && grep -q 'registry:+25(cron/x.cron)' <<<"$O" && ok || bad "G1 cron/x.cron still counts registry behind a fragment: '$O'"

# ── G2: near misses still count registry ────────────────────────────────────
O=$(sc "$R" catalog/foo.tsv)
grep -q 'registry:+25(catalog/foo.tsv)' <<<"$O" && ok || bad "G2 catalog/foo.tsv is registry:+25: '$O'"
O=$(sc "$R" catalog/lanes.json)
grep -q 'registry:+25(catalog/lanes.json)' <<<"$O" && ok || bad "G2 catalog/lanes.json (not a .d/ path) is registry: '$O'"
O=$(sc "$R" catalog/d/x)
grep -q 'registry:+25(catalog/d/x)' <<<"$O" && ok || bad "G2 catalog/d/x (no .d) is registry: '$O'"

# ── G3: shared_lib needs 3 sourcing lanes ───────────────────────────────────
O=$(sc "$R" bin/lib/foo.sh)
[ "$(f1 "$O")" = 30 ] && grep -q 'shared_lib:+30(bin/lib/foo.sh)' <<<"$O" && ok || bad "G3 a lib 3 lanes source is shared_lib:+30: '$O'"
R2="$T/r2"; lanes "$R2" 2 foo.sh
O=$(sc "$R2" bin/lib/foo.sh)
[ "$(f1 "$O")" = 0 ] && ok || bad "G3 a lib 2 lanes source is not shared_lib: '$O'"
lanes "$T/r3" 2 foo.sh; printf '#!/bin/bash\n# . "$H/bin/lib/foo.sh" is not sourced here\n' > "$T/r3/bin/lane-c.sh"
O=$(sc "$T/r3" bin/lib/foo.sh)
[ "$(f1 "$O")" = 0 ] && ok || bad "G3 a third lane that names the lib only in a comment does not count: '$O'"
R4="$T/r4"; lanes "$R4" 3 foobar.sh; lanes "$R4" 3 foo.sh.bak
O=$(sc "$R4" bin/lib/foo.sh)
[ "$(f1 "$O")" = 0 ] && ok || bad "G3 lanes that source lib/foobar.sh or lib/foo.sh.bak do not count for lib/foo.sh: '$O'"
R5="$T/r5"; lanes "$R5" 2 foo.sh; printf '. "$H/bin/lib/foo.sh"\n' > "$R5/bin/lib/other.sh"
O=$(sc "$R5" bin/lib/foo.sh)
[ "$(f1 "$O")" = 0 ] && ok || bad "G3 a bin/lib file that sources the lib is not a lane: '$O'"
# the guarded-source idioms count: a for-list of paths, and a path variable
R6="$T/r6"; lanes "$R6" 1 foo.sh
printf '#!/bin/bash\nfor _P in "$H/bin/lib/foo.sh" "/root/harness/bin/lib/foo.sh"; do [ -r "$_P" ] && { . "$_P"; break; }; done\n' > "$R6/bin/lane-g6a.sh"
printf '#!/bin/bash\nLIB="$(dirname "$0")/lib/foo.sh"\n. "$LIB" || exit 1\n' > "$R6/bin/lane-g6b.sh"
O=$(sc "$R6" bin/lib/foo.sh)
[ "$(f1 "$O")" = 30 ] && ok || bad "G3 the for-list and LIB= idioms count as sourcing lanes: '$O'"
# near miss: those idioms in a comment, or naming lib/foo.sh.bak, do not count
R7="$T/r7"; lanes "$R7" 1 foo.sh
printf '#!/bin/bash\n# for _P in "$H/bin/lib/foo.sh"; do . "$_P"; done\n' > "$R7/bin/lane-g7a.sh"
printf '#!/bin/bash\nLIB="$H/bin/lib/foo.sh.bak"\n' > "$R7/bin/lane-g7b.sh"
O=$(sc "$R7" bin/lib/foo.sh)
[ "$(f1 "$O")" = 0 ] && ok || bad "G3 a commented idiom or another lib name does not count: '$O'"
# the first qualifying lib is the evidence, a lib with no lanes is skipped
O=$(sc "$R" bin/lib/new.sh bin/lib/foo.sh)
grep -q 'shared_lib:+30(bin/lib/foo.sh)' <<<"$O" && ok || bad "G3 a new lib (0 lanes) is skipped, the shared one counts: '$O'"
# the row moves it
ROWS="$T/rows-g3"; printf 'queue_risk.shared_lib_min_lanes\t2\n' > "$ROWS"
O=$(sc "$R2" bin/lib/foo.sh)
[ "$(f1 "$O")" = 30 ] && ok || bad "G3 queue_risk.shared_lib_min_lanes=2 makes a 2-lane lib count: '$O'"
ROWS="$T/rows0"

# ── G4: an empty root keeps today's rule (any bin/lib path counts) ──────────
O=$(sc "" bin/lib/foo.sh)
[ "$(f1 "$O")" = 30 ] && ok || bad "G4 with no root a bin/lib path still counts shared_lib: '$O'"

# ── G5: a solo_paths hit routes solo whatever the score ────────────────────
O=$(sc "$R" .github/workflows/x.yml)
[ "$(f1 "$O")" = 40 ] && [ "$(froute "$O")" = solo ] && grep -q 'solo_paths:+0(.github/workflows/x.yml)' <<<"$O" && ok \
  || bad "G5 a .github/ PR scores 40 and still routes solo with reason solo_paths: '$O'"
O=$(sc "$R" bin/lib/mc/queue.sh)
[ "$(froute "$O")" = solo ] && grep -q 'solo_paths:+0(bin/lib/mc/queue.sh)' <<<"$O" && ok || bad "G5 bin/lib/mc/queue.sh routes solo: '$O'"
for p in docs/github.md github/x bin/merge-conductor-x.sh; do
  O=$(sc "$R" "$p")
  [ "$(froute "$O")" = batch ] && ! grep -q solo_paths <<<"$O" && ok || bad "G5 $p is not a solo path: '$O'"
done
ROWS="$T/rows-g5"; printf 'queue_risk.globs.solo_paths\tdocs/*\n' > "$ROWS"
O=$(sc "$R" docs/a.md)
[ "$(froute "$O")" = solo ] && ok || bad "G5 the solo_paths row drives it: '$O'"
O=$(sc "$R" .github/workflows/x.yml)
[ "$(froute "$O")" = batch ] && ok || bad "G5 with the row set to docs/* a .github PR is back to batch: '$O'"
ROWS="$T/rows0"

# ── G6: each new row unreadable → fallback + rows-unreadable; seeds = fallbacks
ROWS="$T/rows-g6"
printf 'queue_risk.globs.fragment\t__RC1__\n' > "$ROWS"
O=$(sc "$R" catalog/lanes.d/merge-conductor.knobs.d/MC_X.json)
[ "$(f1 "$O")" = 0 ] && grep -q rows-unreadable <<<"$O" && ok || bad "G6 globs.fragment rc 1 uses the fallback: '$O'"
printf 'queue_risk.globs.solo_paths\t__RC1__\n' > "$ROWS"
O=$(sc "$R" .github/workflows/x.yml)
[ "$(froute "$O")" = solo ] && grep -q rows-unreadable <<<"$O" && ok || bad "G6 globs.solo_paths rc 1 uses the fallback: '$O'"
for v in __RC1__ abc; do
  printf 'queue_risk.shared_lib_min_lanes\t%s\n' "$v" > "$ROWS"
  O=$(sc "$R" bin/lib/foo.sh); O2=$(sc "$R2" bin/lib/foo.sh)
  [ "$(f1 "$O")" = 30 ] && [ "$(f1 "$O2")" = 0 ] && grep -q rows-unreadable <<<"$O" && ok || bad "G6 shared_lib_min_lanes '$v' uses the fallback 3: '$O' / '$O2'"
done
ROWS="$T/rows0"
ROWS="$T/rows-g6b"
for v in __RC1__ abc 0 201; do
  printf 'queue_risk.share_read_limit\t%s\n' "$v" > "$ROWS"
  O=$(sc "$R" catalog/foo.tsv)
  grep -q rows-unreadable <<<"$O" && ok || bad "G6 share_read_limit '$v' is unreadable and falls back: '$O'"
done
for v in __RC1__ abc 0 201; do
  printf 'queue_risk.source_read_limit\t%s\n' "$v" > "$ROWS"
  O=$(sc "$R" catalog/foo.tsv)
  grep -q rows-unreadable <<<"$O" && ok || bad "G6 source_read_limit '$v' is unreadable and falls back: '$O'"
done
ROWS="$T/rows0"
O=$(sc "$R" catalog/foo.tsv)
grep -q rows-unreadable <<<"$O" && bad "G6 no rows at all (rc 2) is not unreadable: '$O'" || ok

# ── G7: each seed equals its fallback; the fragment seeds no mode row ──────
if [ -r "$FRAG" ]; then
  SEEDS=$(grep -o "('queue_risk\.[a-z_.]*','[^']*'" "$FRAG" | sed "s/^('//; s/','/\t/; s/'$//")
  [ "$(grep -c . <<<"$SEEDS")" = 7 ] && ok || bad "G7 the fragment seeds 7 rows: $SEEDS"
  grep -q '^queue_risk\.mode' <<<"$SEEDS" && bad "G7 the fragment seeds no queue_risk.mode row (the mode stays shadow)" || ok
  grep -qF "'.github/* .mergify.yml config/mergify/* bin/merge-conductor.sh bin/merge-conductor.d/* config/merge-conductor.d/* bin/lib/mc/* bin/lib/merge-conductor-lib.sh bin/lib/queue-risk.sh bin/mergify-template.sh'" "$FRAG" \
    && ok || bad "G7 the solo_paths seed is the plan's exact value"
  DRIFT=$( ( . "$QR_LIB"
    while IFS=$'\t' read -r k v; do
      case "$k" in
        queue_risk.globs.*) d="QR_GLOBS_DEFAULT_${k#queue_risk.globs.}" ;;
        queue_risk.shared_lib_min_lanes) d=QR_SHARED_LIB_MIN_LANES_DEFAULT ;;
        queue_risk.solo_share_max) d=QR_SOLO_SHARE_MAX_DEFAULT ;;
        queue_risk.solo_share_hours) d=QR_SOLO_SHARE_HOURS_DEFAULT ;;
        queue_risk.share_read_limit) d=QR_SHARE_READ_LIMIT_DEFAULT ;;
        queue_risk.source_read_limit) d=QR_SOURCE_READ_LIMIT_DEFAULT ;;
        *) echo "unknown seed $k"; continue ;;
      esac
      [ "${!d-__unset}" = "$v" ] || echo "$k seed '$v' != $d '${!d-__unset}'"
    done <<<"$SEEDS" ) )
  [ -z "$DRIFT" ] && ok || bad "G7 each seed equals the lib's fallback: $DRIFT"
else
  bad "G7 the schema fragment $FRAG does not exist"
fi

# ============================================================================
# qr_enqueue_step on stubs. Each case has its own dir $F:
#   labels files rows.json|rows-fail events.json|events-fail share.json|share-fail
#   files-fail del-fail att (the attempt ledger) settings — inputs
#   calls jobs posts alerts log — what the step did
# ============================================================================
HA=aaaaaaaaaaaa1111111111111111111111111111
HB=bbbbbbbbbbbb2222222222222222222222222222
HROOT="$T/h"; mkdir -p "$HROOT/config/mergify/repos" "$HROOT/bin"
printf 'slug=%s\nsolo_label=queue-solo\n' "$SLUG" > "$HROOT/config/mergify/repos/cromford.conf"
lanes "$HROOT" 3 foo.sh
NOW0=1795867200   # 2026-11-28T12:00:00Z
fx() { F="$T/case-$1"; mkdir -p "$F"; printf 'docs/a.md\n' > "$F/files"; : > "$F/att"; : > "$F/settings"; }
set_row() { printf '%s\t%s\n' "$1" "$2" >> "$F/settings"; }
step() { local num="$1" head="$2"; (
  export HARNESS="$HROOT" MERGES="${MERGES-1}" QR_NOW="${QR_NOW:-$NOW0}"
  ROWS="$F/settings"; eval "$SETTING_STUB"
  gh_rest_var() {
    local _v="$1"; printf 'gh_rest %s\n' "${*:2}" >> "$F/calls"
    case "$3" in
      repos/*/pulls/*)
        printf -v "$_v" '%s' "$(jq -nc --arg l "$(cat "$F/labels" 2>/dev/null)" --argjson n "$(grep -c . "$F/files")" \
          '{title:"BH-1: a change", head:{ref:"ticket/bh-1"}, additions:10, deletions:0, changed_files:$n,
            labels:(if $l == "" then [] else ($l | split(",") | map({name:.})) end)}')"; return 0 ;;
      repos/*/issues/*/events*)
        [ -f "$F/events-fail" ] && { printf -v "$_v" ''; return 75; }
        printf -v "$_v" '%s' "$(cat "$F/events.json" 2>/dev/null || echo '[]')"; return 0 ;;
    esac
    printf -v "$_v" ''; return 75
  }
  mc_pr_files() { [ -f "$F/files-fail" ] && return 1; cat "$F/files"; }
  gh() { printf 'gh %s\n' "$*" >> "$F/calls"
    case "$*" in *"-X DELETE"*) [ -f "$F/del-fail" ] && { echo "HTTP 500: boom" >&2; return 1; } ;; esac
    return 0; }
  _jobs_req() { printf '%s %s %s\n' "$1" "$2" "${3:-}" >> "$F/jobs"
    case "$1 $2" in
      "GET /api/queue-risk?repo="*) [ -f "$F/rows-fail" ] && return 1
        if [ -f "$F/rows.json" ]; then cat "$F/rows.json"
        else jq -sc --argjson p "$(sed 's/.*&pr=\([0-9]*\).*/\1/' <<<"$2")" '{rows: (map(select(.pr == $p)) | reverse), truncated: false}' "$F/posts" 2>/dev/null \
          || echo '{"rows":[],"truncated":false}'; fi ;;
      "GET /api/queue-risk?limit="*) [ -f "$F/share-fail" ] && return 1
        cat "$F/share.json" 2>/dev/null || echo '{"rows":[],"truncated":false}' ;;
      "POST /api/queue-risk") printf '%s\n' "$3" >> "$F/posts"; echo '{"ok":true}' ;;
      *) return 1 ;;
    esac; }
  mc_attempt_count() { awk -v k="$1" -v key="$2" '$1 == k && $2 == key { c++ } END { print c + 0 }' "$F/att"; }
  mc_attempt_has() { grep -qxF -- "$1" "$F/att"; }
  mc_attempt_put() { printf '%s\n' "$1" >> "$F/att"; }
  mc_alert() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$F/alerts"; }
  mc_log() { printf '%s\n' "$*" >> "$F/log"; }
  . "$QR_LIB"; qr_enqueue_step "$SLUG" "$num" "$head"
) 2>>"$F/err"; }
# rec <field> — a body field of the newest record POST.
rec() { tail -1 "$F/posts" 2>/dev/null | jq -r ".$1 // \"null\"" 2>/dev/null; }
# tok <name> — the (text) of the newest record's <name>:+0(text) reason token.
tok() { tail -1 "$F/posts" 2>/dev/null | jq -r --arg n "$1" \
  '(.reasons // "") | [match("(^|,)" + $n + ":\\+0\\(([^)]*)\\)").captures[1].string][0] // "null"' 2>/dev/null; }
# cnt <pattern> <file> — the count of matching lines; 0 for a missing file.
cnt() { local n; n=$(grep -c -- "$1" "$2" 2>/dev/null); echo "${n:-0}"; }
ndel() { cnt '-X DELETE' "$F/calls"; }
nalert() { cnt . "$F/alerts"; }
nget() { cnt "^GET $1" "$F/jobs"; }
# earlier <head> <queue> <source> — a rows.json with one earlier row, its
# reasons in the shape the writer posts.
earlier() { jq -nc --arg h "$1" --arg r "registry:+25(catalog/x.tsv),queue:+0($2),solo-source:+0($3)" \
  '{rows:[{repo:"example-org/cromford", pr:1, head_sha:$h, route:"batch", reasons:$r}], truncated:false}' > "$F/rows.json"; }
EV_SOME='[{"event":"labeled","label":{"name":"merge-queue"},"actor":{"login":"other-user"}},{"event":"labeled","label":{"name":"queue-solo"},"actor":{"login":"old-user"}},{"event":"labeled","label":{"name":"queue-solo"},"actor":{"login":"some-user"}}]'

# ── S1: QR_KEEP_SOLO=1 → batch-victim, kept, no earlier-row read ────────────
fx s1; echo queue-solo > "$F/labels"
QR_KEEP_SOLO=1 step 4001 "$HA"; RC=$?
[ "$RC" = 0 ] && ok || bad "S1 rc 0 (rc $RC): $(cat "$F/err")"
[ "$(tok queue)" = solo ] && [ "$(tok solo-source)" = batch-victim ] && ok || bad "S1 record queue:+0(solo) solo-source:+0(batch-victim): $(cat "$F/posts" 2>/dev/null)"
[ "$(ndel)" = 0 ] && ok || bad "S1 the batch-victim requeue keeps the label: $(cat "$F/calls")"
[ "$(nget '/api/queue-risk?repo=')" = 0 ] && ok || bad "S1 no earlier-row read on the batch-victim requeue: $(cat "$F/jobs")"
S1_REASONS=$(rec reasons)

# ── S2: enforce, route solo, the scorer adds the label → scorer ─────────────
fx s2; set_row queue_risk.mode enforce; printf 'bin/lib/foo.sh\ncatalog/bar.tsv\n' > "$F/files"
step 4002 "$HA"
grep -q 'labels\[\]=queue-solo' "$F/calls" && ok || bad "S2 the scorer adds queue-solo: $(cat "$F/calls")"
[ "$(tok queue)" = solo ] && [ "$(tok solo-source)" = scorer ] && ok || bad "S2 record queue:+0(solo) solo-source:+0(scorer): $(cat "$F/posts" 2>/dev/null)"
[ "$(nget '/api/queue-risk?repo=')" = 0 ] && ok || bad "S2 a PR without the label costs no earlier-row read: $(cat "$F/jobs")"
grep -q '^shared_lib:+30(bin/lib/foo.sh),registry:+25(catalog/bar.tsv)' <<<"$(rec reasons)" && ok || bad "S2 the score reasons stay first and unchanged: $(rec reasons)"

# ── S3: shadow, label on, the earlier row (S2's own record) says scorer ────
# S2's POST is the row: copy it as this case's earlier row, read back by pr.
fx s3; echo queue-solo > "$F/labels"; sed 's/"pr":4002/"pr":4003/' "$T/case-s2/posts" > "$F/posts"
step 4003 "$HB"
[ "$(tok solo-source)" = scorer ] && [ "$(tok queue)" = solo ] && ok || bad "S3 an earlier scorer row reads back as scorer: $(cat "$F/posts")"
[ "$(ndel)" = 0 ] && [ "$(nalert)" = 0 ] && ok || bad "S3 shadow removes no scorer label and sends no alert: $(cat "$F/calls")"
grep -q 'GET /api/queue-risk?repo=example-org%2Fcromford&pr=4003&limit=20' "$F/jobs" && ok || bad "S3 the earlier-row read: $(cat "$F/jobs")"
# The queue_risk.source_read_limit row drives that read's limit (BH-10643 knob).
fx s3k; echo queue-solo > "$F/labels"; sed 's/"pr":4002/"pr":4013/' "$T/case-s2/posts" > "$F/posts"; set_row queue_risk.source_read_limit 7
step 4013 "$HB"
grep -q 'GET /api/queue-risk?repo=example-org%2Fcromford&pr=4013&limit=7 ' "$F/jobs" && [ "$(tok solo-source)" = scorer ] && ok \
  || bad "S3 source_read_limit=7 sets the earlier-row read limit: $(cat "$F/jobs")"

# ── S4: shadow, rows answer empty, events name the actor → manual ───────────
fx s4; echo queue-solo > "$F/labels"; echo '{"rows":[]}' > "$F/rows.json"; echo "$EV_SOME" > "$F/events.json"
step 4004 "$HA"
[ "$(tok solo-source)" = "manual by some-user" ] && [ "$(tok queue)" = solo ] && ok \
  || bad "S4 record solo-source:+0(manual by some-user) (the newest queue-solo labeled event): $(cat "$F/posts")"
[ "$(ndel)" = 0 ] && ok || bad "S4 a manual label is not removed: $(cat "$F/calls")"
grep -q 'repos/example-org/cromford/issues/4004/events?per_page=100' "$F/calls" && ok || bad "S4 one events read: $(cat "$F/calls")"
# near miss: only another label's event → actor unknown
fx s4b; echo queue-solo > "$F/labels"; echo '[{"event":"labeled","label":{"name":"merge-queue"},"actor":{"login":"other-user"}}]' > "$F/events.json"
step 4014 "$HA"
[ "$(tok solo-source)" = "manual by unknown" ] && ok || bad "S4 a labeled event for another label is not the actor: $(cat "$F/posts")"
fx s4c; echo queue-solo > "$F/labels"; touch "$F/events-fail"
step 4024 "$HA"
[ "$(tok solo-source)" = "manual by unknown" ] && ok || bad "S4 a failed events read is manual by unknown: $(cat "$F/posts")"
# an actor login that is not a GitHub login shape is not recorded
fx s4d; echo queue-solo > "$F/labels"; echo '[{"event":"labeled","label":{"name":"queue-solo"},"actor":{"login":"x),evil:+99(y"}}]' > "$F/events.json"
step 4034 "$HA"
[ "$(tok solo-source)" = "manual by unknown" ] && ! grep -q evil <<<"$(rec reasons)" && ok || bad "S4 a bad actor login is unknown: $(rec reasons)"
# a bot actor keeps its [bot] suffix
fx s4e; echo queue-solo > "$F/labels"; echo '[{"event":"labeled","label":{"name":"queue-solo"},"actor":{"login":"some-app[bot]"}}]' > "$F/events.json"
step 4044 "$HA"
[ "$(tok solo-source)" = "manual by some-app[bot]" ] && ok || bad "S4 a bot actor: $(rec reasons)"

# ── S5: enforce, batch route, manual label → NOT removed ────────────────────
fx s5; set_row queue_risk.mode enforce; echo queue-solo > "$F/labels"; echo "$EV_SOME" > "$F/events.json"
step 4005 "$HA"
[ "$(ndel)" = 0 ] && ok || bad "S5 enforce's stale-label removal skips a manual label: $(cat "$F/calls")"
[ "$(tok solo-source)" = "manual by some-user" ] && [ "$(rec route)" = batch ] && [ "$(tok queue)" = solo ] && ok || bad "S5 record manual, route batch, queue solo: $(cat "$F/posts")"
# ... but an unknown one still is (the BH-5430 Q7 behaviour)
fx s5b; set_row queue_risk.mode enforce; echo queue-solo > "$F/labels"; touch "$F/rows-fail"
step 4015 "$HA"
[ "$(ndel)" = 1 ] && [ "$(tok solo-source)" = unknown ] && [ "$(tok queue)" = batch ] && ok || bad "S5 enforce still removes an unknown stale label: $(cat "$F/calls") $(cat "$F/posts")"

# ── S6: the batch-victim end with DELETE answering 500 ──────────────────────
fx s6; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4006 $HA" > "$F/att"; touch "$F/del-fail"
step 4006 "$HB"
[ "$(ndel)" = 1 ] && ok || bad "S6 one DELETE: $(cat "$F/calls")"
[ "$(grep -c 'could not be removed' "$F/log")" = 1 ] && ! grep -q QRISK_BV_END "$F/log" && ok || bad "S6 one failure line and no QRISK_BV_END: $(cat "$F/log")"
[ "$(tok queue)" = solo ] && [ "$(tok solo-source)" = batch-victim ] && ok || bad "S6 the record says the label is still on (queue:+0(solo)): $(cat "$F/posts")"

# ── S7: mode off → nothing at all ───────────────────────────────────────────
fx s7; set_row queue_risk.mode off; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4007 $HA" > "$F/att"
step 4007 "$HB"
[ ! -s "$F/calls" ] && [ ! -s "$F/jobs" ] && [ "$(nalert)" = 0 ] && ok || bad "S7 mode off: no read, no DELETE, no record: $(cat "$F/calls" "$F/jobs" 2>/dev/null)"
grep -q QRISK_SHARE "$F/log" 2>/dev/null && bad "S7 mode off writes no QRISK_SHARE line" || ok

# ── S8: PQ_SOLO_HEAD (BH-10645's solo try) equal to the head → kept ────────
fx s8; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4008 $HA" > "$F/att"
PQ_SOLO_HEAD="$HA" step 4008 "$HA"
[ "$(ndel)" = 0 ] && [ "$(tok solo-source)" = batch-victim ] && [ "$(tok queue)" = solo ] && ok || bad "S8 PQ_SOLO_HEAD = head keeps the label as batch-victim: $(cat "$F/calls")"
fx s8b; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4018 $HA" > "$F/att"
PQ_SOLO_HEAD="$HA" step 4018 "$HB"
[ "$(ndel)" = 1 ] && grep -q "QRISK_BV_END $SLUG#4018@${HB:0:12} (new head)" "$F/log" && ok || bad "S8 PQ_SOLO_HEAD of another head does not keep it: $(cat "$F/calls") $(cat "$F/log")"

# ── B1: ledger line on an older head, a new head → the label ends ──────────
fx b1; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4101 $HA" > "$F/att"
step 4101 "$HB"
grep -q -- "-X DELETE repos/$SLUG/issues/4101/labels/queue-solo" "$F/calls" && ok || bad "B1 DELETE queue-solo on a new head: $(cat "$F/calls")"
grep -q "QRISK_BV_END $SLUG#4101@${HB:0:12} (new head)" "$F/log" && ok || bad "B1 QRISK_BV_END ... (new head): $(cat "$F/log")"
[ "$(tok queue)" = batch ] && [ "$(tok solo-source)" = batch-victim ] && ok || bad "B1 record queue:+0(batch) solo-source:+0(batch-victim): $(cat "$F/posts")"
[ "$(nalert)" = 0 ] && ok || bad "B1 no manual alert for a batch-victim label: $(cat "$F/alerts")"

# ── B2: same head, no KEEP → its one solo try is spent ─────────────────────
fx b2; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4102 $HA" > "$F/att"
step 4102 "$HA"
[ "$(ndel)" = 1 ] && grep -q "QRISK_BV_END $SLUG#4102@${HA:0:12} (solo try spent)" "$F/log" && ok || bad "B2 same head: DELETE, solo try spent: $(cat "$F/log")"

# ── B3: no ledger line, the earlier row (S1's own record) says batch-victim ─
fx b3; echo queue-solo > "$F/labels"
jq -nc --arg r "$S1_REASONS" --arg h "$HA" '{rows:[{pr:4103, head_sha:$h, route:"batch", reasons:$r}], truncated:false}' > "$F/rows.json"
step 4103 "$HB"
[ "$(ndel)" = 1 ] && [ "$(tok solo-source)" = batch-victim ] && [ "$(tok queue)" = batch ] && ok || bad "B3 an earlier batch-victim row ends the label: $(cat "$F/calls") / S1 wrote '$S1_REASONS'"

# ── B4: the earlier-row read fails, no ledger → unknown, shadow keeps it ────
fx b4; echo queue-solo > "$F/labels"; touch "$F/rows-fail"
step 4104 "$HB"
[ "$(ndel)" = 0 ] && [ "$(tok solo-source)" = unknown ] && [ "$(tok queue)" = solo ] && [ "$(nalert)" = 0 ] && ok \
  || bad "B4 a failed read is unknown: no DELETE, no alert: $(cat "$F/calls") $(cat "$F/posts")"

# ── B5: the label came back after the end (newest row queue batch) → manual ─
fx b5; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4105 $HA" > "$F/att"; echo "$EV_SOME" > "$F/events.json"
earlier "$HB" batch batch-victim
step 4105 "$HB"
[ "$(ndel)" = 0 ] && [ "$(tok solo-source)" = "manual by some-user" ] && ok \
  || bad "B5 a label added after the batch-victim end is manual, not removed again: $(cat "$F/calls") $(cat "$F/posts")"

# ── B6: enforce, batch route, batch-victim → exactly one DELETE ────────────
fx b6; set_row queue_risk.mode enforce; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4106 $HA" > "$F/att"
step 4106 "$HB"
[ "$(ndel)" = 1 ] && grep -q QRISK_BV_END "$F/log" && [ "$(tok queue)" = batch ] && ok || bad "B6 enforce ends it with one DELETE: $(cat "$F/calls")"

# ── B7: batch victim on HA, label ended, a manual label on HB, enqueue HC ──
# The ledger mark on HA never expires. The newest tagged row (HB, manual) is
# newer than it, so the label is manual and stays (review of 526fb9fe).
HC=cccccccccccc3333333333333333333333333333
fx b7; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4107 $HA" > "$F/att"; echo "$EV_SOME" > "$F/events.json"
jq -nc --arg hb "$HB" --arg ha "$HA" '{rows:[
  {repo:"example-org/cromford", pr:4107, head_sha:$hb, route:"batch", reasons:"queue:+0(solo),solo-source:+0(manual by some-user)"},
  {repo:"example-org/cromford", pr:4107, head_sha:$ha, route:"batch", reasons:"queue:+0(batch),solo-source:+0(batch-victim)"}], truncated:false}' > "$F/rows.json"
step 4107 "$HC"
[ "$(ndel)" = 0 ] && [ "$(tok solo-source)" = "manual by some-user" ] && [ "$(tok queue)" = solo ] && ! grep -q QRISK_BV_END "$F/log" && ok \
  || bad "B7 an old batch-victim mark does not remove a later manual label: $(cat "$F/calls") $(cat "$F/posts") $(cat "$F/log")"
# near miss: the mark names the newest tagged row's head → it is the batch victim
fx b7b; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4117 $HB" > "$F/att"
earlier "$HB" solo "manual by some-user"
step 4117 "$HC"
[ "$(ndel)" = 1 ] && grep -q "QRISK_BV_END $SLUG#4117@${HC:0:12} (new head)" "$F/log" && ok \
  || bad "B7 a mark on the newest tagged row's head still ends the label: $(cat "$F/calls") $(cat "$F/log")"

# ── B8: the read fails, a mark on an OLDER head → unknown, no DELETE ───────
fx b8; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4108 $HA" > "$F/att"; touch "$F/rows-fail"
step 4108 "$HC"
[ "$(ndel)" = 0 ] && [ "$(tok solo-source)" = unknown ] && [ "$(tok queue)" = solo ] && [ "$(nalert)" = 0 ] && ok \
  || bad "B8 a failed read with an older-head mark: no DELETE in shadow: $(cat "$F/calls") $(cat "$F/posts")"

# ── B9: the read fails, a mark on THIS head → the solo try is spent ────────
fx b9; echo queue-solo > "$F/labels"; echo "batchvictim $SLUG#4109 $HA" > "$F/att"; touch "$F/rows-fail"
step 4109 "$HA"
[ "$(ndel)" = 1 ] && grep -q "QRISK_BV_END $SLUG#4109@${HA:0:12} (solo try spent)" "$F/log" && ok \
  || bad "B9 a failed read with a this-head mark ends the label: $(cat "$F/calls") $(cat "$F/log")"

# ── B10: a look-alike token inside the score text does not set the source ──
fx b10; echo queue-solo > "$F/labels"; echo "$EV_SOME" > "$F/events.json"
jq -nc --arg h "$HA" '{rows:[{repo:"example-org/cromford", pr:4110, head_sha:$h, route:"batch",
  reasons:"registry:+25(catalog/x,queue:+0(solo),solo-source:+0(batch-victim).tsv),queue:+0(solo),solo-source:+0(manual by some-user)"}], truncated:false}' > "$F/rows.json"
step 4110 "$HB"
[ "$(ndel)" = 0 ] && [ "$(tok solo-source)" = "manual by some-user" ] && ok \
  || bad "B10 the LAST token wins, a path cannot spoof batch-victim: $(cat "$F/calls") $(cat "$F/posts")"

# ── M1-M5: the manual-label alert ───────────────────────────────────────────
fx m1; echo queue-solo > "$F/labels"; echo "$EV_SOME" > "$F/events.json"
step 4201 "$HA"
[ "$(nalert)" = 1 ] && grep -q "^$SLUG#4201	QRISK_MANUAL_SOLO	.*$SLUG#4201.*some-user.*Nothing was removed" "$F/alerts" && ok \
  || bad "M1 one QRISK_MANUAL_SOLO alert naming the PR and the actor: $(cat "$F/alerts" 2>/dev/null)"
[ "$(ndel)" = 0 ] && ok || bad "M1 the alert removes nothing: $(cat "$F/calls")"
step 4201 "$HB"
[ "$(nalert)" = 1 ] && ok || bad "M2 a second enqueue sends no second alert: $(cat "$F/alerts")"
fx m3; echo queue-solo > "$F/labels"; echo "$EV_SOME" > "$F/events.json"; printf '.github/x.yml\n' > "$F/files"
step 4203 "$HA"
[ "$(nalert)" = 0 ] && [ "$(tok solo-source)" = "manual by some-user" ] && ok || bad "M3 a manual label on a solo path sends no alert: $(cat "$F/alerts" 2>/dev/null)"
fx m4; echo queue-solo > "$F/labels"; echo "$EV_SOME" > "$F/events.json"
MERGES=0 step 4204 "$HA"
[ "$(nalert)" = 0 ] && grep -q "WOULD alert QRISK_MANUAL_SOLO $SLUG#4204" "$F/log" && ok || bad "M4 MERGES=0 logs WOULD alert and sends none: $(cat "$F/log")"
fx m5; echo queue-solo > "$F/labels"; echo "$EV_SOME" > "$F/events.json"; touch "$F/files-fail"
step 4205 "$HA"
[ "$(nalert)" = 0 ] && [ "$(tok solo-source)" = "manual by some-user" ] && ok || bad "M5 an unreadable file list sends no alert: $(cat "$F/alerts" 2>/dev/null) $(cat "$F/posts")"
# scorer and batch-victim sources never alert (S3, B1 above: 0 alerts there)

# ── D1-D8: the daily QRISK_SHARE line and the solo-share alert ──────────────
# share <bv> <manual> <scorer> <unknown> <batch> <would_solo> [truncated] [old] [untagged]
#   — a GET /api/queue-risk answer: tagged rows 1 h old (would_solo of them
#   route solo), then <old> tagged solo rows 30 h old and <untagged> rows with
#   no queue token. Reasons in the shape the writer posts.
share() {
  local bv="$1" ma="$2" sc="$3" un="$4" ba="$5" ws="$6" tr="${7:-false}" old="${8:-0}" ut="${9:-0}" i n=0
  {
    for ((i = 0; i < bv; i++)); do echo 'solo batch-victim'; done
    for ((i = 0; i < ma; i++)); do echo 'solo manual by some-user'; done
    for ((i = 0; i < sc; i++)); do echo 'solo scorer'; done
    for ((i = 0; i < un; i++)); do echo 'solo unknown'; done
    for ((i = 0; i < ba; i++)); do echo 'batch none'; done
  } | while read -r q s; do
    n=$((n + 1)); r=batch; [ "$n" -le "$ws" ] && r=solo
    jq -nc --arg q "$q" --arg s "$s" --arg r "$r" --arg t "$(date -u -d "@$((NOW0 - 3600))" +%FT%TZ)" \
      '{route:$r, updated_at:$t, reasons:("size:+15(400 lines),queue:+0(" + $q + "),solo-source:+0(" + $s + ")")}'
  done > "$F/share.rows"
  for ((i = 0; i < old; i++)); do
    jq -nc --arg t "$(date -u -d "@$((NOW0 - 30 * 3600))" +%FT%TZ)" '{route:"solo", updated_at:$t, reasons:"queue:+0(solo),solo-source:+0(manual by x)"}'
  done >> "$F/share.rows"
  for ((i = 0; i < ut; i++)); do
    jq -nc --arg t "$(date -u -d "@$((NOW0 - 3600))" +%FT%TZ)" '{route:"solo", updated_at:$t, reasons:"shared_lib:+30(bin/lib/x.sh)"}'
  done >> "$F/share.rows"
  jq -sc --argjson tr "$tr" '{rows:., truncated:$tr, as_of:"x"}' "$F/share.rows" > "$F/share.json"
}
fx d1; share 30 11 0 0 59 60
step 4301 "$HA"
[ "$(grep -c '^QRISK_SHARE ' "$F/log")" = 1 ] && grep -qx 'QRISK_SHARE solo=41 batch=59 scorer=0 batch_victim=30 manual=11 unknown=0 would_solo=60 untagged=0 window=24h truncated=0' "$F/log" && ok \
  || bad "D1 one QRISK_SHARE line with the 3 sources: $(grep QRISK_SHARE "$F/log")"
grep -q '^GET /api/queue-risk?limit=200 ' "$F/jobs" && ok || bad "D1 the share read asks the share_read_limit row: $(cat "$F/jobs")"
# D2: 41% → exactly one alert
[ "$(grep -c 'QRISK_SOLO_SHARE' "$F/alerts" 2>/dev/null)" = 1 ] && grep -q '^queue-risk	QRISK_SOLO_SHARE	41% of 100 enqueues in 24h went to the solo queue (max 40%): scorer=0 batch_victim=30 manual=11 unknown=0' "$F/alerts" && ok \
  || bad "D2 41% sends one QRISK_SOLO_SHARE alert: $(cat "$F/alerts" 2>/dev/null)"
# D6: a second enqueue the same day → no second line, no second alert, no read
step 4302 "$HA"
[ "$(grep -c '^QRISK_SHARE ' "$F/log")" = 1 ] && [ "$(grep -c QRISK_SOLO_SHARE "$F/alerts")" = 1 ] && [ "$(nget '/api/queue-risk?limit=')" = 1 ] && ok \
  || bad "D6 one line, one alert and one read a day: $(cat "$F/log")"
# the next UTC day reads again
QR_NOW=$((NOW0 + 86400)) step 4303 "$HA"
[ "$(grep -c '^QRISK_SHARE ' "$F/log")" = 2 ] && [ "$(nget '/api/queue-risk?limit=')" = 2 ] && ok || bad "D6 the next UTC day reads again: $(cat "$F/log")"
fx d3; share 30 9 0 0 61 50
step 4304 "$HA"
grep -q '^QRISK_SHARE solo=39 ' "$F/log" && [ "$(nalert)" = 0 ] && ok || bad "D3 39%: the line, no alert: $(cat "$F/log") $(cat "$F/alerts" 2>/dev/null)"
fx d4; share 30 5 3 2 60 50
step 4305 "$HA"
grep -q '^QRISK_SHARE solo=40 batch=60 scorer=3 batch_victim=30 manual=5 unknown=2 ' "$F/log" && [ "$(nalert)" = 0 ] && ok || bad "D4 exactly 40%: no alert (strictly above): $(cat "$F/log") $(cat "$F/alerts" 2>/dev/null)"
fx d4b; share 0 0 0 0 0 0
step 4306 "$HA"
grep -q '^QRISK_SHARE solo=0 batch=0 ' "$F/log" && [ "$(nalert)" = 0 ] && ok || bad "D4 0 tagged rows: the line, no alert: $(cat "$F/log")"
# D5: a failed read → no line, no day mark, ask again; one failure line a day
fx d5; touch "$F/share-fail"
step 4307 "$HA"; step 4308 "$HA"
! grep -q '^QRISK_SHARE ' "$F/log" && ! grep -q '^qrshare ' "$F/att" && [ "$(nget '/api/queue-risk?limit=')" = 2 ] && ok \
  || bad "D5 a failed read: no line, no mark, the next enqueue reads again: $(cat "$F/log") / $(cat "$F/att")"
[ "$(grep -c 'queue-risk share could not be read' "$F/log")" = 1 ] && ok || bad "D5 one failure line that day: $(cat "$F/log")"
rm -f "$F/share-fail"; share 5 0 0 0 5 1
step 4309 "$HA"
grep -q '^QRISK_SHARE solo=5 ' "$F/log" && [ "$(nalert)" = 1 ] && ok || bad "D5 after the outage the line and the alert come: $(cat "$F/log")"
# an answer that is not a rows list is a failed read too
fx d5b; echo '{"error":"overloaded"}' > "$F/share.json"
step 4312 "$HA"
! grep -q '^QRISK_SHARE ' "$F/log" && grep -q 'queue-risk share could not be read' "$F/log" && ok || bad "D5 a non-rows answer is a failed read: $(cat "$F/log")"
# D7: truncated and the oldest row still inside the window → truncated=1
fx d7; share 30 11 0 0 59 0 true
step 4313 "$HA"
grep -q '^QRISK_SHARE solo=41 .* truncated=1$' "$F/log" && ok || bad "D7 truncated with the oldest row in the window: $(cat "$F/log")"
fx d7b; share 30 11 0 0 59 0 true 2
step 4314 "$HA"
grep -q '^QRISK_SHARE solo=41 .* truncated=0$' "$F/log" && ok || bad "D7 truncated but the window is covered: truncated=0: $(cat "$F/log")"
# D8: rows older than the window and untagged rows are not counted
fx d8; share 3 0 0 0 7 0 false 50 40
step 4315 "$HA"
grep -qx 'QRISK_SHARE solo=3 batch=7 scorer=0 batch_victim=3 manual=0 unknown=0 would_solo=0 untagged=40 window=24h truncated=0' "$F/log" && [ "$(nalert)" = 0 ] && ok \
  || bad "D8 old and untagged rows are not counted: $(grep QRISK_SHARE "$F/log") $(cat "$F/alerts" 2>/dev/null)"
# The rows drive it: solo_share_max 60, solo_share_hours 48, share_read_limit 50; rc 1 falls back
fx k1; share 30 11 0 0 59 0 false 5; set_row queue_risk.solo_share_max 60; set_row queue_risk.solo_share_hours 48; set_row queue_risk.share_read_limit 50
step 4310 "$HA"
grep -q '^QRISK_SHARE solo=46 .*window=48h' "$F/log" && grep -q '^GET /api/queue-risk?limit=50 ' "$F/jobs" && [ "$(nalert)" = 0 ] && ok \
  || bad "K1 solo_share_max=60 / solo_share_hours=48 / share_read_limit=50 rows: $(cat "$F/log") $(cat "$F/jobs") $(cat "$F/alerts" 2>/dev/null)"
fx k1b; share 30 11 0 0 59 0; set_row queue_risk.solo_share_max __RC1__; set_row queue_risk.solo_share_hours __RC1__; set_row queue_risk.share_read_limit __RC1__
step 4311 "$HA"
grep -q 'window=24h' "$F/log" && grep -q '^GET /api/queue-risk?limit=200 ' "$F/jobs" && [ "$(nalert)" = 1 ] && ok || bad "K1 rc 1 share rows fall back to 40% / 24h / 200: $(cat "$F/log")"

# ============================================================================
# R1: the console badge parser reads the tokens S1 wrote, weight 0
# ============================================================================
if command -v node >/dev/null 2>&1; then
  R1=$(QR_REASONS="$S1_REASONS" node --input-type=module -e "
    import { reasonLines } from '$DIR/console-ui/src/lib/queue-risk.js';
    const l = reasonLines(process.env.QR_REASONS);
    const q = l.find((x) => x.signal === 'queue'), s = l.find((x) => x.signal === 'solo source');
    console.log(q && s && q.weight === 0 && s.weight === 0 ? 'ok ' + q.path + ' ' + s.path : 'bad ' + JSON.stringify(l));
  " 2>&1)
  [ "$R1" = "ok solo batch-victim" ] && ok || bad "R1 reasonLines parses queue and solo-source with weight 0: $R1 (reasons '$S1_REASONS')"
else
  echo "R1 skipped: node not on PATH"
fi

# ============================================================================
# E1: B1 through the real mc_enqueue_mergify, the production call site
# ============================================================================
E="$T/e"; mkdir -p "$E/h/bin" "$E/h/logs" "$E/h/state/merge-conductor" "$E/h/config/mergify/repos" "$E/tmp" "$E/fakebin" "$E/g"
cp "$DIR/tests/lib/rest-emit.sh" "$E/fakebin/restpr"; chmod +x "$E/fakebin/restpr"
ghfake_install "$E/fakebin/gh" --log "${E}/g/calls" --then-rc 0
ghfake_route "$E/fakebin/gh" '*"-X GET repos/"*"/pulls/"*"/files"*' --restpr --with --raw --with 200 --with '[{"filename":"docs/a.md","additions":1,"deletions":0}]'
ghfake_route "$E/fakebin/gh" '*"-X GET repos/"*"/pulls/"[0-9]*' --restpr --with --raw --with 200 --with '{"title":"BH-1: a change","head":{"ref":"ticket/bh-1","sha":"x"},"additions":5,"deletions":0,"changed_files":1,"labels":[{"name":"queue-solo"}]}'
ghfake_route "$E/fakebin/gh" '*"-X POST repos/"*"/statuses/"*' --restpr --with --raw --with 201 --with '{"id":1}'
ghfake_route "$E/fakebin/gh" '*' --rc 0
grep -vE '^(queue_mode|scope_default_capacity|solo_label)=' "$DIR/config/mergify/repos/cromford.conf" > "$E/h/config/mergify/repos/cromford.conf"
echo 'solo_label=queue-solo' >> "$E/h/config/mergify/repos/cromford.conf"
ROWS="$E/rows"; printf 'queue_risk.mode\tshadow\n' > "$ROWS"
printf 'batchvictim %s#4401 %s\n' "$SLUG" "$HA" > "$E/att"
( export PATH="$E/fakebin:$PATH" HARNESS="$E/h" TMPDIR="$E/tmp" GH_APP_TOKENS=0 QR_NOW="$NOW0"
  . "$DIR/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
  mc_mergify_command() { return 0; }
  mc_queue_state() { printf 'queued'; }
  mc_mergify_witness() { return 0; }
  eval "$SETTING_STUB"
  mc_attempt_count() { awk -v k="$1" -v key="$2" '$1 == k && $2 == key { c++ } END { print c + 0 }' "$E/att"; }
  _jobs_req() { printf '%s %s %s\n' "$1" "$2" "${3:-}" >> "$E/jobs"; case "$1" in GET) echo '{"rows":[]}' ;; esac; return 0; }
  MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 mc_enqueue_mergify "$SLUG" "https://github.com/$SLUG/pull/4401" "$HB"
) >/dev/null 2>"$E/err"
DL=$(grep -n -- "-X DELETE repos/$SLUG/issues/4401/labels/queue-solo" "$E/g/calls" | head -1 | cut -d: -f1)
M=$(grep -n -- 'labels\[\]=merge-queue' "$E/g/calls" | head -1 | cut -d: -f1)
[ -n "$DL" ] && [ -n "$M" ] && [ "$DL" -lt "$M" ] && ok || bad "E1 the real mc_enqueue_mergify ends the batch-victim label before merge-queue (DELETE ${DL:-none}, merge-queue ${M:-none}): $(cat "$E/g/calls" 2>/dev/null) $(cat "$E/err")"
grep -q "QRISK_BV_END $SLUG#4401@${HB:0:12} (new head)" "$E/h/logs/merge-conductor.log" 2>/dev/null && ok || bad "E1 QRISK_BV_END in the conductor log: $(grep QRISK "$E/h/logs/merge-conductor.log" 2>/dev/null)"
J=$(sed -n 's|^POST /api/queue-risk ||p' "$E/jobs" 2>/dev/null | tail -1)
grep -qE '(^|,)queue:\+0\(batch\),solo-source:\+0\(batch-victim\)$' <<<"$(jq -r .reasons <<<"$J" 2>/dev/null)" && ok || bad "E1 the record reasons end with the two tokens: $J"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
