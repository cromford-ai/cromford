# tests/lib/build-stack-fixture.sh — the fakes the BH-9723 build-stack suites
# share. Sourced, never executed:
#   . "$(dirname "$0")/lib/build-stack-fixture.sh" || exit 1
# Needs T (tests/lib/scratch.sh) and DIR (the repo root) first.
#
# WHAT IT STANDS IN FOR.
#   $BSF_BIN/bsstore the three build_stacks routes of
#                    worker/jobs/src/routes/build-stacks.js over one JSON array
#                    file ($BS_STORE): POST upserts on (lower-cased repo, key),
#                    GET ?repo=&key= and ?repo=&blocker_pr=[&status=], GET
#                    /held-due?now=. $BSF/put.fail and $BSF/get.fail answer rc 1.
#   $BSF_BIN/gh      GitHub. argv is logged to $BSF/gh.log, one line per call.
#                      GET repos/<o>/<r>/pulls/<n>     $BSF/gh/pull_<n>.json;
#                                                      $BSF/gh/pull_<n>.502 = HTTP 502;
#                                                      no file = rc 1, no output
#                      GET repos/<o>/<r>/pulls?…head=<o>:<ref>…  (query or -f)
#                                                      $BSF/gh/head_<ref, / as _>.json, else []
#                      GET repos/<o>/<r>/pulls -f base=<ref>
#                                                      $BSF/gh/base_<ref, / as _>.json, else []
#                      PATCH repos/<o>/<r>/pulls/<n> -f base=…   {} ($BSF/gh/patch.fail = rc 1)
#                      PATCH … -f state=closed, POST …/comments  {}
#                      pr create …                     prints a PR url
#                      anything else                   []
#   bsf_jobs_client <harness>  a fake bin/jobs-client.sh: sourced, it defines
#                    _jobs_req over bsstore and setting_get over
#                    $BSF/settings.tsv; run directly, it loads the REAL
#                    bin/jobs-client.d/bh-9723-*.sh verbs and runs one.
# shellcheck shell=bash
: "${T:?build-stack-fixture.sh needs T (source tests/lib/scratch.sh first)}"
: "${DIR:?build-stack-fixture.sh needs DIR (the repo root)}"
BSF="$T/bsf"; BSF_BIN="$T/bsf-bin"
export BSF BSF_BIN BS_STORE="$T/bsf/bs.json"

bsf_reset() {
  scratch_rm "$BSF"; mkdir -p "$BSF/gh"
  echo '[]' > "$BS_STORE"; : > "$BSF/gh.log"; : > "$BSF/settings.tsv"; : > "$BSF/calls"
}

bsf_install() {
  mkdir -p "$BSF_BIN"
  cat > "$BSF_BIN/bsstore" <<'SH'
#!/bin/bash
S="${BS_STORE:?}"; D="$(dirname "$S")"
[ -f "$S" ] || echo '[]' > "$S"
m="$1"; p="$2"; b="${3:-}"
path="${p%%\?*}"; q=""; case "$p" in *\?*) q="${p#*\?}" ;; esac
qv() { local kv; for kv in ${q//&/ }; do [ "${kv%%=*}" = "$1" ] && { printf '%s' "${kv#*=}" | sed 's/%2[Ff]/\//g; s/%3[Aa]/:/g'; return 0; }; done; return 0; }
case "$m $path" in
  "POST /api/build-stacks")
    [ -f "$D/put.fail" ] && exit 1
    jq -c --argjson b "$b" '($b.repo | ascii_downcase) as $r
      | [.[] | select(.repo != $r or .key != $b.key)] + [{rechecks: 0, hold_deadline_at: null, recheck_at: null, ticket_id: null} + $b + {repo: $r, updated_at: "2026-11-15T00:00:00Z"}]' \
      "$S" > "$S.tmp" && mv "$S.tmp" "$S"
    jq -c --argjson b "$b" '{row: ([.[] | select(.repo == ($b.repo | ascii_downcase) and .key == $b.key)][0])}' "$S" ;;
  "GET /api/build-stacks")
    [ -f "$D/get.fail" ] && exit 1
    jq -c --arg r "$(qv repo | tr 'A-Z' 'a-z')" --arg k "$(qv key)" --arg n "$(qv blocker_pr)" --arg s "$(qv status)" '
      {rows: [.[] | select(.repo == $r)
        | select(($k == "" or .key == $k) and ($n == "" or ((.blocker_pr // 0) | tostring) == $n) and ($s == "" or .status == $s))],
       truncated: false}' "$S" ;;
  "GET /api/build-stacks/held-due")
    [ -f "$D/get.fail" ] && exit 1
    jq -c --arg now "$(qv now)" '{rows: ([.[] | select(.status == "held" and (.recheck_at // "") != "" and .recheck_at <= $now and (.hold_deadline_at // "") > $now)] | sort_by(.recheck_at)), truncated: false}' "$S" ;;
  *) exit 1 ;;
esac
SH
  cat > "$BSF_BIN/gh" <<'SH'
#!/bin/bash
echo "$*" >> "$BSF/gh.log"
G="$BSF/gh"; m=GET p="" inc=0 head="" base="" st="" create=0
[ "${1:-}" = pr ] && [ "${2:-}" = create ] && create=1
while [ "$#" -gt 0 ]; do
  case "$1" in
    -i) inc=1 ;;
    -X) m="$2"; shift ;;
    -f|-F) case "$2" in head=*) head="${2#head=}" ;; base=*) base="${2#base=}" ;; state=*) st="${2#state=}" ;; esac; shift ;;
    repos/*) p="$1" ;;
  esac
  shift
done
if [ "$create" = 1 ]; then echo "https://github.com/o/r/pull/77777"; exit 0; fi
case "$p" in *\?*) q="${p#*\?}"; p="${p%%\?*}"
  for kv in ${q//&/ }; do case "$kv" in head=*) head="${kv#head=}" ;; base=*) base="${kv#base=}" ;; esac; done ;; esac
san() { printf '%s' "${1#*:}" | tr 'A-Z/' 'a-z_'; }
hdr() { [ "$inc" = 1 ] && printf 'HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n'; return 0; }
case "$m $p" in
  "GET repos/"*/pulls/[0-9]*)
    n="${p##*/}"
    if [ -f "$G/pull_$n.502" ]; then printf 'HTTP/2.0 502 Bad Gateway\r\n\r\n{"message":"bad gateway"}\n'; exit 1; fi
    [ -f "$G/pull_$n.json" ] || exit 1
    hdr; cat "$G/pull_$n.json" ;;
  "GET repos/"*/pulls)
    f=""
    [ -n "$head" ] && f="$G/head_$(san "$head").json"
    [ -n "$base" ] && f="$G/base_$(san "$base").json"
    hdr; if [ -n "$f" ] && [ -f "$f" ]; then cat "$f"; else echo '[]'; fi ;;
  "PATCH repos/"*/pulls/[0-9]*)
    case "$st" in closed) hdr; echo '{}' ;; *) [ -f "$G/patch.fail" ] && exit 1; hdr; echo '{}' ;; esac ;;
  "POST repos/"*/comments) hdr; echo '{"id":1}' ;;
  *) hdr; echo '[]' ;;
esac
SH
  chmod +x "$BSF_BIN/bsstore" "$BSF_BIN/gh"
}

bsf_jobs_client() { # bsf_jobs_client <harness dir>
  mkdir -p "$1/bin"
  cat > "$1/bin/jobs-client.sh" <<EOF
#!/bin/bash
_jobs_req() { echo "JOBS \$*" >> "$BSF/calls"; "$BSF_BIN/bsstore" "\$1" "\$2" "\${3:-}"; }
setting_get() { local v; v=\$(awk -F'\t' -v k="\$1" '\$1 == k { v = \$2 } END { print v }' "$BSF/settings.tsv" 2>/dev/null); [ -n "\$v" ] || return 2; printf '%s' "\$v"; }
if [ "\${BASH_SOURCE[0]}" = "\$0" ]; then
  for f in "$DIR"/bin/jobs-client.d/bh-9723-*.sh; do . "\$f"; done
  v="jc_verb_\${1//-/_}"; shift
  command -v "\$v" >/dev/null 2>&1 || exit 2
  "\$v" "\$@"; exit \$?
fi
EOF
  chmod +x "$1/bin/jobs-client.sh"
}

# bsf_setting <key> <value> — an operator settings row.
bsf_setting() { printf '%s\t%s\n' "$1" "$2" >> "$BSF/settings.tsv"; }
# bsf_seed <json object> — one build_stacks row, as the route stores it.
bsf_seed() {
  jq -c --argjson b "$1" '. + [{rechecks: 0, hold_deadline_at: null, recheck_at: null, ticket_id: null, blocker_branch: "", blocker_pr: null}
    + $b + {repo: ($b.repo | ascii_downcase), updated_at: "2026-11-15T00:00:00Z"}]' "$BS_STORE" > "$BS_STORE.tmp" && mv "$BS_STORE.tmp" "$BS_STORE"
}
# bsf_field <repo> <key> <field> — one field of a stored row ("" with no row).
bsf_field() { jq -r --arg r "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" --arg k "$2" --arg f "$3" '[.[] | select(.repo == $r and .key == $k)][0] // {} | .[$f] // "" | tostring' "$BS_STORE"; }
bsf_rows() { jq 'length' "$BS_STORE"; }
# bsf_pr <n> <state> <head ref> [head repo] [merged true|false] [base ref]
bsf_pr() {
  jq -nc --argjson n "$1" --arg s "$2" --arg h "$3" --arg hr "${4:-o/r}" --argjson m "${5:-false}" --arg b "${6:-main}" \
    '{number: $n, state: $s, merged: $m, html_url: "https://github.com/o/r/pull/\($n)", head: {ref: $h, repo: {full_name: $hr}}, base: {ref: $b}}' \
    > "$BSF/gh/pull_$1.json"
}
# bsf_head <ref> <json array> — the PR list GitHub answers for head=<owner>:<ref>.
bsf_head() { printf '%s\n' "$2" > "$BSF/gh/head_$(printf '%s' "$1" | tr 'A-Z/' 'a-z_').json"; }
# bsf_base <ref> <json array> — the open PR list GitHub answers for base=<ref>.
bsf_base() { printf '%s\n' "$2" > "$BSF/gh/base_$(printf '%s' "$1" | tr 'A-Z/' 'a-z_').json"; }
# bsf_gh_n [pattern] — GitHub calls on a repo path (default: any repos/ call).
bsf_gh_n() { grep -c "${1:-repos/}" "$BSF/gh.log" 2>/dev/null || true; }
