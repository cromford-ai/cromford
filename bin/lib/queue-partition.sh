#!/bin/bash
# bin/lib/queue-partition.sh — IMPACT PARTITIONING IN THE MERGE QUEUE (BH-4979).
# Sourced, never executed.
#
#   qp_impact <changed-file> [map]     the PR's lane: `lane=scoped` + one scope
#                                      per line, or `lane=serial reason=<why>`
#   qp_partition <dir>                 `<pr>\t<partition>` over <dir>/<pr>.impact
#   qp_scopes_json <impact-file>       the Mergify scopes payload
#   qp_upload <slug> <sha> <json> [n]  PUT the scopes for a commit, once per head
#   qp_enqueue_step <slug> <n> <head>  mc_enqueue_mergify's block: rc 0 go on,
#                                      rc 3 hold unlabelled (stdout = why);
#                                      logs PARTITION, and for a scoped PR
#                                      PARTITION-SCOPES <slug>#<n>@<head12> <names>
#   qp_lanes                           the settings row queue_partition.lanes:
#                                      `on` or `off` (BH-10987)
#
# WHY. Every PR the conductor enqueued got the same label and joined one serial
# stream of batches of 8, so one red PR failed and bisected PRs it could not
# have affected (2026-10-06: #4958 took #4959-#4962 down with it, 25+ min).
#
# THE CHOICE: MERGIFY PARALLEL MODE + MANUAL SCOPES, COMPUTED HERE. The ticket
# names Mergify "partition rules"; Mergify removed them on 2025-10-31 and the
# successor is `merge_queue.mode: parallel` with `scopes.source.manual`, where
# each commit is told its scopes by a PUT. A scope is an impact suite: PRs that
# share one are batched together in order, PRs with disjoint scopes run in their
# own lanes on fresh main, and `all_scopes: true` is a barrier — the serial lane.
# Static file-glob scopes in .mergify.yml cannot say this (the impact map is
# generated and never committed, BH-1175, and a glob cannot name "a file the map
# cannot place"), and the conductor alone cannot give a PR its own lane (its only
# lever is the merge-queue label). So the conductor computes and Mergify runs.
#
# THE IMPACT SET is the suites `bin/test-impact.sh select --why` maps the changed
# files to, MINUS the always-suites: every selection carries those, so counting
# them would put every PR in one partition. A suite also picked for another
# reason stays. A PR whose selection is only always-suites (docs) gets the one
# synthetic scope `_inert`, so no PR is ever scopeless.
#
# THE SERIAL LANE takes, with the reason on the header line:
#   files-unavailable      the file list is empty or unreadable (never "no impact")
#   too-many-files (N > QP_MAX_FILES, default 25)
#   fix-main-red           QP_LABELS holds it
#   train                  train_is_train on QP_TITLE / QP_HEAD_REF
#   risk-tier high         a loaded risk_tier (#4973) said so
#   serial path (<p>)      a path matches queue_partition.serial_re (settings
#                          row; QP_SERIAL_RE_DEFAULT is only the fallback)
#   serial_re invalid      the row is not an ERE grep accepts
#   full: …                test-impact.sh would run the corpus (infra change,
#                          unknown reach — a file main's map cannot place),
#                          except a tests/lib/ helper the batch select can
#                          place (_qp_infra_narrow, knob QP_INFRA_NARROW)
#   lane red (<l> <p>% of <n>)  BH-10987: one of its scopes is a red lane
#                          (bin/lib/queue-lane-red.sh), effective parallel only
#
# THE LIVE MODE (BH-8978). qp_enqueue_step takes the queue mode from the root's
# .mergify.yml, the file Mergify runs (_qp_live_mode): `merge_queue.mode:
# parallel` is parallel, any other merge_queue: block is serial. So a row of
# `on` with a serial live file (the flip PR not merged yet) never holds, and a
# parallel live file with the row `off` still holds a scopeless PR.
# THE LANES SWITCH (BH-10987) is the fallback when that file has no
# merge_queue: key (or is missing): a queue_mode=parallel conf is parallel only
# when the settings row queue_partition.lanes is `on` (qp_lanes). With the row
# off, missing or unreadable, the conf counts as serial. bin/mergify-sync.sh
# reads the same row for the render, and renders lanes on only with a usable
# MERGIFY_CI_KEY (qp_key_why), so a hub with no key never flips the file.
#
# The map is built from $HARNESS, the conductor's own checkout of main, so a file
# a PR adds is unknown to it and goes serial. That over-serialises, which is safe.
# The root is ${HARNESS:-${H:-}} and nothing else (D43): empty is serial.
[ -n "${_QP_LOADED:-}" ] && return 0
_QP_LOADED=1

# The paths #4973 lists as high tier, until its lib ships. Fallback only: the
# settings row queue_partition.serial_re is read first. BH-10987: config/mergify/
# is narrowed to the two files that change this repo's own render (the
# template and cromford.conf); another repo's conf cannot change it.
QP_SERIAL_RE_DEFAULT='^\.mergify\.yml$|^\.github/|^config/mergify/(template\.yml|repos/cromford\.conf)$|^worker/jobs/schema\.sql$|(^|/)migrations?/|^bin/lib/jobs/|^bin/merge-|^bin/lead-|^bin/lib/verdicts\.sh$|^bin/lib/mc/|^bin/test-impact|^bin/ci-plan\.sh$'
# BH-10987: a knob. Fallback 25 (catalog/lanes.d/merge-conductor.knobs.d/
# QP_MAX_FILES.json, settings row lane.merge-conductor.qp_max_files). A
# non-integer or a value under 1 reads as 25.
QP_MAX_FILES="${QP_MAX_FILES:-25}"
case "$QP_MAX_FILES" in ''|*[!0-9]*) QP_MAX_FILES=25 ;; esac
[ "$QP_MAX_FILES" -ge 1 ] 2>/dev/null || QP_MAX_FILES=25

_qp_root() { printf '%s' "${HARNESS:-${H:-}}"; }
_qp_log() { command -v mc_log >/dev/null 2>&1 && mc_log "$*"; return 0; }

# _qp_hold_once <slug> <num> <head12> <reason> — BH-11805: rc 0 = write the
# `not labelled` hold line, rc 1 = the same (PR, head, reason) line was written
# today. The key `qphold <slug>#<num> <head12> <cksum of reason> <YYYYMMDD>` is
# checked and appended in $MC_ATTEMPTS in one critical section under the
# mc-attempts lock (the qlr_alert_once pattern). Fail-open toward the line: no
# $MC_ATTEMPTS, no lock lib, a lock or append that fails, or a bad day is rc 0.
_qp_hold_once() {
  local key="$1#$2 $3" ck day now own
  [ -n "${MC_ATTEMPTS:-}" ] || return 0
  command -v std_lock_fd >/dev/null 2>&1 \
    || { [ -r "${BASH_SOURCE[0]%/*}/std/lock.sh" ] && . "${BASH_SOURCE[0]%/*}/std/lock.sh"; }
  command -v std_lock_fd >/dev/null 2>&1 || return 0
  if command -v mc_now >/dev/null 2>&1; then now=$(mc_now); else now=$(date -u +%s); fi
  day=$(date -u -d "@$now" +%Y%m%d 2>/dev/null)
  [[ "$day" =~ ^[0-9]{8}$ ]] || return 0
  ck=$(printf '%s' "$4" | cksum | cut -d' ' -f1)
  { own=$( ( std_lock_fd 9 mc-attempts || exit $?
    grep -qxF "qphold $key $ck $day" "$MC_ATTEMPTS" 2>/dev/null && { printf dup; exit 0; }
    echo "qphold $key $ck $day" >> "$MC_ATTEMPTS" || exit 1
    printf new
  ) 9>>"$MC_ATTEMPTS.lock" ); } 2>/dev/null
  [ "$own" = dup ] && return 1
  return 0
}
# _qp_hold_log <slug> <num> <head> <reason> — the hold line, once per key a day.
_qp_hold_log() {
  _qp_hold_once "$1" "$2" "${3:0:12}" "$4" || return 0
  _qp_log "PARTITION $1#$2: scopes not uploaded on ${3:0:12} ($4); the queue is parallel, not labelled"
}

# _qp_infra_narrow_on — the knob QP_INFRA_NARROW (catalog/lanes.d/
# merge-conductor.knobs.d/QP_INFRA_NARROW.json, settings row
# lane.merge-conductor.qp_infra_narrow). Fallback 1 (on). `0` or `off` is off;
# any other value is on, as a bad QP_MAX_FILES reads as its default.
_qp_infra_narrow_on() {
  case "${QP_INFRA_NARROW:-1}" in 0|off) return 1 ;; esac
  return 0
}

# _qp_infra_narrow <changed> <root> <map> <full-reason> — THE HELPER LANE.
# A plain select calls every tests/lib/ path `full: infra change`. The batch
# select (TI_BATCH_SELECT=1, BH-6371) places a helper through its closure. For
# the lane only, ask it. rc 0 prints its `--why` rows plus one
# `<helper>\tarea\t<helper>` row per changed tests/lib/ path, and logs
# PARTITION-NARROW. rc 1 = keep the plain serial answer, when the knob is off,
# the reason is not a tests/lib/ infra change, a path is .github/ or
# .mergify.yml, a path has a rules escalate or infra row
# (bin/lib/ci-batch-escalate.sh: the global helpers and the selection
# config), the rules lib cannot be sourced, or the batch select fails, is
# empty or answers full.
_qp_infra_narrow() {
  local changed="$1" root="$2" map="$3" full="$4" rows p n
  _qp_infra_narrow_on || return 1
  [[ $full == "full: infra change (tests/lib/"* ]] || return 1
  grep -qE '^\.github/|^\.mergify\.yml$' "$changed" && return 1
  # shellcheck source=bin/lib/ci-batch-escalate.sh
  ( [ -r "$root/bin/lib/ci-batch-escalate.sh" ] && . "$root/bin/lib/ci-batch-escalate.sh" 2>/dev/null \
      && command -v cbe_reason >/dev/null && command -v cbe_infra >/dev/null || exit 1
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      cbe_reason "$p" >/dev/null && exit 1
      cbe_infra "$p" && exit 1
    done < "$changed"
    exit 0 ) || return 1
  rows=$(TI_BATCH_SELECT=1 bash "$root/bin/test-impact.sh" select --why --changed "$changed" --root "$root" ${map:+--map "$map"} 2>/dev/null) || return 1
  [ -n "$rows" ] || return 1
  awk -F'\t' '$2 == "full" { f = 1 } END { exit(f ? 0 : 1) }' <<<"$rows" && return 1
  n=$(awk -F'\t' '$2 != "always" && $1 != "" { print $1 }' <<<"$rows" | LC_ALL=C sort -u | grep -c .)
  printf '%s\n' "$rows"
  awk '/^tests\/lib\// { print $0 "\tarea\t" $0 }' "$changed"
  _qp_log "PARTITION-NARROW $(grep -m1 '^tests/lib/' "$changed") suites=$n" >&2
  return 0
}

qp_impact() {
  local changed="${1:-}" map="${2:-${QP_MAP:-}}" root n re v rc hit ti rows full suites nrows
  if [ -z "$changed" ] || [ ! -r "$changed" ] || ! grep -q . "$changed" 2>/dev/null; then
    echo 'lane=serial reason=files-unavailable'; return 0
  fi
  n=$(grep -c . "$changed")
  [ "$n" -gt "$QP_MAX_FILES" ] && { echo "lane=serial reason=too-many-files ($n > $QP_MAX_FILES)"; return 0; }
  case ",${QP_LABELS:-}," in *,fix-main-red,*) echo 'lane=serial reason=fix-main-red'; return 0 ;; esac
  command -v train_is_train >/dev/null 2>&1 \
    || { [ -r "${BASH_SOURCE[0]%/*}/train-shape.sh" ] && . "${BASH_SOURCE[0]%/*}/train-shape.sh"; }
  if ! command -v train_is_train >/dev/null 2>&1; then
    echo 'lane=serial reason=train recogniser unavailable'; return 0
  fi
  train_is_train "${QP_TITLE:-}" "${QP_HEAD_REF:-}" && { echo 'lane=serial reason=train'; return 0; }
  # risk_tier is used only when a caller has already loaded it: risk-tier.sh
  # (#4973) is not on main, and this lib never sources a file main lacks.
  # Without it, QP_SERIAL_RE_DEFAULT below carries #4973's high-tier paths.
  if command -v risk_tier >/dev/null 2>&1 && [ "$(risk_tier "$changed" 2>/dev/null)" = high ]; then
    echo 'lane=serial reason=risk-tier high'; return 0
  fi
  re="$QP_SERIAL_RE_DEFAULT"
  if command -v setting_get >/dev/null 2>&1; then
    v=$(setting_get queue_partition.serial_re 2>/dev/null) && [ -n "$v" ] && re="$v"
  fi
  rc=0; hit=$(grep -E -m1 -e "$re" "$changed" 2>/dev/null) || rc=$?
  case "$rc" in
    0) echo "lane=serial reason=serial path ($hit)"; return 0 ;;
    1) ;;
    *) echo 'lane=serial reason=serial_re invalid'; return 0 ;;
  esac
  root=$(_qp_root)
  [ -n "$root" ] || { echo 'lane=serial reason=no harness root'; return 0; }
  ti="$root/bin/test-impact.sh"
  [ -r "$ti" ] || { echo "lane=serial reason=no test-impact at $ti"; return 0; }
  rc=0
  rows=$(bash "$ti" select --why --changed "$changed" --root "$root" ${map:+--map "$map"} 2>/dev/null) || rc=$?
  [ "$rc" = 0 ] && [ -n "$rows" ] || { echo "lane=serial reason=test-impact failed (rc $rc)"; return 0; }
  full=$(awk -F'\t' '$2 == "full" { print $3; exit }' <<<"$rows")
  if [ -n "$full" ]; then
    nrows=$(_qp_infra_narrow "$changed" "$root" "$map" "$full") || { echo "lane=serial reason=$full"; return 0; }
    rows=$nrows
  fi
  if [ "$(_qp_scope_mode)" = direct ]; then _qp_direct_scopes "$changed" "$root" "$rows"; return 0; fi
  suites=$(awk -F'\t' '$2 != "always" && $1 != "" { print $1 }' <<<"$rows" | LC_ALL=C sort -u)
  echo 'lane=scoped'
  printf '%s\n' "${suites:-_inert}"
}

# QP_SCOPE_MODE (knob: catalog/lanes.d/merge-conductor.knobs.d/QP_SCOPE_MODE.json,
# settings row lane.merge-conductor.qp_scope_mode): `direct` (unset or empty is the
# fallback) or `impact`. Any other value reads as `impact`, the old and safe
# behaviour. Read per call.
_qp_scope_mode() {
  case "${QP_SCOPE_MODE:-direct}" in direct) printf direct ;; *) printf impact ;; esac
}

# _qp_area_registry <root> — `<dir-or-file>\t<key>` rows. A rendered file and its
# fragment folder map to ONE key (the render path). Sources: catalog/splits.d/*.tsv
# (<render> <fragdir> ...), the `rendered <dir>/` rows of catalog/list-files.tsv,
# and a tests/ list-file row (a suite and its own fragment dir). A git-ignored
# render (`ignored <dir>/`) is never edited in a PR, so it is not unified.
_qp_area_registry() {
  local r="$1"
  cat "$r"/catalog/splits.d/*.tsv 2>/dev/null | awk -F'\t' '/^#/ || NF < 2 { next } { print $2 "\t" $1 }'
  awk -F'\t' '/^#/ || NF < 3 || $1 ~ /[*\[]/ { next }
    $2 ~ /^rendered / { d = $2; sub(/^rendered /, "", d); print d "\t" $1; next }
    $1 ~ /^tests\// && $2 ~ /^[^ ]+\/$/ { print $2 "\t" $1 }' "$r/catalog/list-files.tsv" 2>/dev/null
  return 0
}

# _qp_areas <changed> <root> — one AREA key per changed path, sorted, unique: the
# render path for a file in the registry, else the innermost `*.d` folder that
# holds it, else the path itself. docs/, *.md and .harness/specs/ give the one
# key `_docs` ONLY when the PR touches nothing else; beside other paths they add
# no key. prompts/ and rules/topics/ keep their own key.
_qp_areas() {
  { _qp_area_registry "$2"; printf '@@\n'; cat "$1"; } | awk -F'\t' '
    $0 == "@@" { go = 1; next }
    !go { dir[++n] = $1; key[n] = $2; next }
    $0 == "" { next }
    { p = $0; k = ""
      for (i = 1; i <= n; i++) if (p == key[i] || index(p, dir[i]) == 1) { k = key[i]; break }
      if (k == "") { q = p; base = 0; pos = 0
        while ((j = index(q, ".d/")) > 0) { pos = base + j; base += j + 2; q = substr(q, j + 3) }
        k = pos ? substr(p, 1, pos + 1) : p }
      # A docs path (docs/, *.md, .harness/specs/) is a lane key only for a PR that
      # touches nothing else: nearly every PR carries a plan file or a note, so a
      # shared _docs key would put them all in one partition (BH-11464 review). A
      # prompt or a rules topic changes behaviour and keeps its own key.
      if (k !~ /^prompts\// && k !~ /^rules\/topics\// && (k ~ /^docs\// || k ~ /\.md$/ || k ~ /^\.harness\/specs\//)) { docs = 1; next }
      real = 1; print k }
    END { if (docs && !real) print "_docs" }' | LC_ALL=C sort -u
}

# _qp_direct_scopes <changed> <root> <why-rows> — QP_SCOPE_MODE=direct: the area
# keys of the changed files plus the suites that reach a changed file directly:
# --why kinds self, named, reads, and regression or learned rows that name a path
# A row whose path is a tests/lib/ helper also counts, whatever its kind: the
# suites that load a changed helper are its direct reach (_qp_infra_narrow, BH-11461).
# (a `*` row is every PR; a learned row is the recorded proof that a suite went
# red for this path, BH-6459). `source` and `closure` rows are left out: a
# `source` row also covers a suite that copies a whole directory, and the row
# does not say which, so direct and transitive cannot be told apart. The batch
# still runs the full selection; only the lane grouping is coarse.
_qp_direct_scopes() {
  local areas suites
  areas=$(_qp_areas "$1" "$2")
  suites=$(awk -F'\t' '$1 != "" && ($2 == "self" || $2 == "named" || $2 == "reads" || (($2 == "regression" || $2 == "learned") && $3 != "*") || $3 ~ /^tests\/lib\//) { print $1 }' <<<"$3" | LC_ALL=C sort -u)
  [ -n "${QP_META_FILE:-}" ] && printf 'areas=%s suites=%s\n' "$(grep -c . <<<"$areas")" "$(grep -c . <<<"$suites")" > "$QP_META_FILE"
  echo 'lane=scoped'
  printf '%s\n%s\n' "$areas" "$suites" | grep . | LC_ALL=C sort -u
}

# qp_partition <dir> — one `<pr>.impact` per queued PR. Serial PRs print
# `serial`; scoped PRs are union-find components over shared scopes (transitive:
# A∩B and B∩C is one partition), id `p<lowest PR in it>`. Sorted by PR.
# mawk-safe: no gawk-only features, no recursion.
qp_partition() {
  local d="${1:-}" f files=()
  [ -d "$d" ] || return 1
  for f in "$d"/*.impact; do [ -f "$f" ] && files+=("$f"); done
  [ "${#files[@]}" -gt 0 ] || return 0
  awk '
    function find(x) { while (par[x] != x) { par[x] = par[par[x]]; x = par[x] } return x }
    function join(a, b) { a = find(a); b = find(b); if (a == b) return
                          if (a + 0 < b + 0) par[b] = a; else par[a] = b }
    FNR == 1 { pr = FILENAME; sub(/^.*\//, "", pr); sub(/\.impact$/, "", pr)
               prs[pr] = 1; par[pr] = pr
               if ($0 !~ /^lane=scoped/) serial[pr] = 1
               next }
    serial[pr] || $0 == "" { next }
    { if ($0 in owner) join(pr, owner[$0]); else owner[$0] = pr }
    END { for (p in prs) print p "\t" (serial[p] ? "serial" : "p" find(p)) }
  ' "${files[@]}" | LC_ALL=C sort -t "$(printf '\t')" -k1,1n
}

# qp_scopes_json <impact-file> — {"scopes":[…],"all_scopes":false}, or the
# serial barrier {"scopes":[],"all_scopes":true}. A scope name is the suite path
# with everything outside [A-Za-z0-9._-] turned into `_`, at most 100 chars.
qp_scopes_json() {
  local f="${1:-}" s names=()
  if [ "$(head -1 "$f" 2>/dev/null)" != lane=scoped ]; then
    jq -nc '{scopes: [], all_scopes: true}'; return
  fi
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    names+=("$(_qp_scope_name "$s")")
  done < <(tail -n +2 "$f")
  jq -nc '{scopes: $ARGS.positional, all_scopes: false}' --args "${names[@]}"
}

# qp_key_why [key] — is the key (default $MERGIFY_CI_KEY) usable? rc 0 and no
# output when it is; rc 1 and `MERGIFY_CI_KEY not set` or `MERGIFY_CI_KEY is
# malformed` when not. It never prints the key. bin/mergify-sync.sh uses it too.
qp_key_why() {
  local k
  if [ "$#" -gt 0 ]; then k="$1"; else k="${MERGIFY_CI_KEY:-}"; fi
  case "$k" in
    '') printf 'MERGIFY_CI_KEY not set'; return 1 ;;
    *[!A-Za-z0-9._~+/=-]*) printf 'MERGIFY_CI_KEY is malformed'; return 1 ;;
  esac
  return 0
}

# _qp_live_mode <root> — merge_queue.mode of <root>/.mergify.yml: prints
# `parallel` when the top-level merge_queue: block has `mode: parallel` (quoted
# or not; a comment line does not count), `serial` for any other merge_queue:
# block, and nothing for no file, an unreadable file or no merge_queue: key.
_qp_live_mode() {
  local f="${1:-}/.mergify.yml"
  [ -n "${1:-}" ] && [ -r "$f" ] || return 0
  awk '
    /^merge_queue:[[:space:]]*(#.*)?$/ { seen = 1; inb = 1; next }
    /^[^[:space:]#]/ { inb = 0; next }
    inb && /^[[:space:]]+mode:[[:space:]]*("parallel"|\047parallel\047|parallel)[[:space:]]*(#.*)?$/ { par = 1 }
    END { if (seen) print (par ? "parallel" : "serial") }' "$f" 2>/dev/null
  return 0
}

# _qp_scope_name <raw> — the sanitised scope name. Over 100 chars the name is 91
# chars, `_` and 8 hex of the raw name's sha256, so two long paths with the same
# prefix never collapse into one scope by truncation (BH direct lanes, D8).
_qp_scope_name() {
  local raw="$1" t
  t=$(printf '%s' "$raw" | tr -c 'A-Za-z0-9._-' '_')
  if [ "${#t}" -le 100 ]; then printf '%s' "$t"; return 0; fi
  printf '%s_%s' "${t:0:91}" "$(printf '%s' "$raw" | sha256sum | cut -c1-8)"
}

# qp_upload <slug> <sha> <json> [pr-number] — PUT the scopes for one commit.
#   rc 0 a 2xx (or the ledger already holds this head + payload: no call);
#   rc 1 anything else; rc 2 no usable MERGIFY_CI_KEY, nothing sent.
#   QP_UPLOAD_WHY carries the reason. The key rides `--config -` on stdin, never
#   argv. The ledger ($MC_STATE_DIR/queue-partition/<slug_>_<n>, `<head>\t<sha256>`)
#   is written only after a 2xx: losing it costs one repeat PUT, which Mergify
#   treats as a replace.
qp_upload() {
  local slug="$1" sha="$2" json="$3" num="${4:-}" led="" sum code
  QP_UPLOAD_WHY=""
  QP_UPLOAD_WHY=$(qp_key_why) || return 2
  sum=$(printf '%s' "$json" | sha256sum 2>/dev/null | cut -d' ' -f1)
  if [ -n "$num" ] && [ -n "${MC_STATE_DIR:-}" ]; then
    led="$MC_STATE_DIR/queue-partition/${slug//\//_}_$num"
    if [ -n "$sum" ] && [ "$(cat "$led" 2>/dev/null)" = "$sha"$'\t'"$sum" ]; then
      QP_UPLOAD_WHY="already uploaded"; return 0
    fi
  fi
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$MERGIFY_CI_KEY" \
    | curl -sS -o /dev/null -w '%{http_code}' --max-time 20 -X PUT \
        -H 'Content-Type: application/json' --data-binary "$json" --config - \
        "${MERGIFY_API_URL:-https://api.mergify.com/v1}/repos/$slug/commits/$sha/scopes" 2>/dev/null)
  case "$code" in
    2[0-9][0-9]) ;;
    *) QP_UPLOAD_WHY="HTTP ${code:-000}"; return 1 ;;
  esac
  if [ -n "$led" ] && [ -n "$sum" ]; then
    mkdir -p "${led%/*}" 2>/dev/null && printf '%s\t%s\n' "$sha" "$sum" > "$led" 2>/dev/null
  fi
  QP_UPLOAD_WHY="HTTP $code"
  return 0
}

# qp_mode — the settings row queue_partition.mode: off|shadow|enforce. No row,
# no jobs client or an outage is shadow (log, upload nothing); an unknown value
# is off, with one log line.
qp_mode() {
  local v rc=0
  command -v setting_get >/dev/null 2>&1 || { printf shadow; return 0; }
  v=$(setting_get queue_partition.mode 2>/dev/null) || rc=$?
  [ "$rc" = 0 ] || { printf shadow; return 0; }
  case "$v" in
    off|shadow|enforce) printf '%s' "$v" ;;
    *) _qp_log "queue_partition.mode '$v' is not off|shadow|enforce — partitioning is off"; printf off ;;
  esac
}

# qp_lanes — the settings row queue_partition.lanes: prints `on` or `off`.
# No row (rc 2), no jobs client or an outage (rc 1) is off; an unknown value is
# off, with one log line. Off is the safe side: the queue stays serial.
qp_lanes() {
  local v rc=0
  command -v setting_get >/dev/null 2>&1 || { printf off; return 0; }
  v=$(setting_get queue_partition.lanes 2>/dev/null) || rc=$?
  [ "$rc" = 0 ] || { printf off; return 0; }
  case "$v" in
    on|off) printf '%s' "$v" ;;
    *) _qp_log "queue_partition.lanes '$v' is not on|off — the lanes are off"; printf off ;;
  esac
}

# qp_enqueue_step <slug> <num> <head> — mc_enqueue_mergify's partition block.
# Runs only for a repo whose config/mergify/repos/<repo>.conf names this slug
# AND carries a queue_mode= line: the impact map is the harness's own tree, so
# only the harness repo opts in (project-5's conf has no queue_mode).
#   rc 0  go on to the label;  rc 3  hold, NOT labelled, stdout the reason.
# EFFECTIVE MODE (BH-8978): the root's .mergify.yml decides when it has a
# merge_queue: key (_qp_live_mode). Without one, the BH-10987 rule: a
# queue_mode=parallel conf counts as parallel only when qp_lanes is `on`;
# otherwise every branch below is the serial one.
# FAIL-CLOSED: on an effective parallel queue, a PR whose scopes were not
# uploaded (failed PUT, no key, mode shadow or off) is held, so a scopeless PR
# can never enter a parallel queue whatever the mode row says. On a serial conf
# the queue does not read scopes, so a failed upload is one log line. A hold
# also writes one `... the queue is parallel, not labelled` log line, which
# bin/queue-scopes-evidence.sh reads as failed: one per (PR, head, reason) per
# UTC day (_qp_hold_once, BH-11805). The hold itself (rc 3 and the reason on
# stdout) happens on every call.
qp_enqueue_step() {
  local slug="$1" num="$2" head="$3" root conf qmode live mode pj files imp lane k reason json hit meta urc=0
  root=$(_qp_root); [ -n "$root" ] || return 0
  conf="$root/config/mergify/repos/${slug#*/}.conf"
  [ -r "$conf" ] && grep -qx "slug=$slug" "$conf" 2>/dev/null || return 0
  qmode=$(sed -n 's/^queue_mode=\([a-z]*\)[[:space:]]*$/\1/p' "$conf" | tail -1)
  [ -n "$qmode" ] || return 0
  live=$(_qp_live_mode "$root")
  if [ -n "$live" ]; then
    qmode=$live
  elif [ "$qmode" = parallel ] && [ "$(qp_lanes)" != on ]; then
    qmode=serial
  fi
  mode=$(qp_mode)
  if [ "$mode" = off ]; then
    if [ "$qmode" = parallel ]; then
      _qp_hold_log "$slug" "$num" "$head" "partition mode off"
      printf 'queue scopes could not be uploaded on %s (partition mode off on a parallel queue) — not labelled' "${head:0:12}"; return 3
    fi
    return 0
  fi
  files=$(mktemp "${TMPDIR:-/tmp}/qp-files.XXXXXX") || files=""
  imp=$(mktemp "${TMPDIR:-/tmp}/qp-impact.XXXXXX") || imp=""
  if [ -z "$files" ] || [ -z "$imp" ]; then
    rm -f "$files" "$imp"
    if [ "$qmode" = parallel ]; then
      _qp_hold_log "$slug" "$num" "$head" "no temp file"
      printf 'queue scopes could not be uploaded on %s (no temp file) — not labelled' "${head:0:12}"; return 3
    fi
    return 0
  fi
  # The PR's title, head ref and labels (train, fix-main-red). An unreadable PR
  # leaves the file list empty, so the answer is serial, never "no impact".
  pj=""
  if command -v gh_rest_var >/dev/null 2>&1 && gh_rest_var pj GET "repos/$slug/pulls/$num" 2>/dev/null && [ -n "$pj" ]; then
    command -v mc_pr_files >/dev/null 2>&1 && mc_pr_files "$slug" "$num" "" "$head" > "$files" 2>/dev/null
  fi
  ( QP_META_FILE="$imp.meta"
    QP_TITLE=$(jq -r '.title // ""' <<<"${pj:-}" 2>/dev/null)
    QP_HEAD_REF=$(jq -r '.head.ref // ""' <<<"${pj:-}" 2>/dev/null)
    QP_LABELS=$(jq -r '[.labels[]?.name] | join(",")' <<<"${pj:-}" 2>/dev/null)
    qp_impact "$files" ) > "$imp"
  # BH-10987: on an effective parallel queue, a scoped PR whose scope is a red
  # lane goes to the serial lane (all_scopes), with one alert per lane per day.
  if [ "$qmode" = parallel ] && [ "$(head -1 "$imp")" = lane=scoped ]; then
    command -v qlr_hit >/dev/null 2>&1 \
      || { [ -r "${BASH_SOURCE[0]%/*}/queue-lane-red.sh" ] && . "${BASH_SOURCE[0]%/*}/queue-lane-red.sh"; }
    if command -v qlr_hit >/dev/null 2>&1; then
      hit=$(qlr_hit "$slug" "$imp" 2>/dev/null)
      if [ -n "$hit" ]; then
        printf 'lane=serial reason=lane red (%s)\n' "$hit" > "$imp"
        qlr_alert_once "$slug" "$hit" 2>/dev/null || true
      fi
    fi
  fi
  lane=$(head -1 "$imp"); reason=""
  case "$lane" in
    lane=scoped) k=$(tail -n +2 "$imp" | grep -c .); reason="$k impact suite(s)"; lane=scoped
      meta=$(cat "$imp.meta" 2>/dev/null)
      case "$meta" in areas=*\ suites=*) reason="direct: ${meta#areas=} suite(s)"; reason="${reason/ suites=/ area(s), }" ;; esac ;;
    *) k=0; reason="${lane#lane=serial reason=}"; lane=serial ;;
  esac
  _qp_log "PARTITION $slug#$num@${head:0:12} lane=$lane scopes=$k reason=$reason"
  json=$(qp_scopes_json "$imp")
  # BH-9424: the scope names on their own line, read back from the payload so
  # the log and the upload never differ. bin/queue-lanes-report.sh counts
  # distinct lanes from it. A serial PR has none (its payload is the barrier).
  [ "$lane" = scoped ] && _qp_log "PARTITION-SCOPES $slug#$num@${head:0:12} $(jq -r '.scopes | join(",")' <<<"$json" 2>/dev/null)"
  rm -f "$files" "$imp" "$imp.meta"
  if [ "$mode" = enforce ]; then
    qp_upload "$slug" "$head" "$json" "$num" || urc=$?
  else
    urc=2; QP_UPLOAD_WHY="partition mode shadow"
  fi
  # urc 0 is enforce only. The line is the hub's record of a real upload:
  # bin/queue-scopes-evidence.sh (probe queue-scopes-uploads) reads it.
  if [ "$urc" = 0 ]; then
    _qp_log "PARTITION $slug#$num: scopes uploaded on ${head:0:12} ($QP_UPLOAD_WHY)"
    return 0
  fi
  if [ "$qmode" = parallel ]; then
    _qp_hold_log "$slug" "$num" "$head" "$QP_UPLOAD_WHY"
    printf 'queue scopes could not be uploaded on %s (%s) — not labelled' "${head:0:12}" "$QP_UPLOAD_WHY"
    return 3
  fi
  [ "$mode" = enforce ] && _qp_log "PARTITION $slug#$num: scopes not uploaded on ${head:0:12} ($QP_UPLOAD_WHY); the queue is serial, enqueue proceeds"
  return 0
}
