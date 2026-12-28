#!/bin/bash
# gh-identity: app-token
# bin/lib/flaky-e2e.sh — the Playwright TEST level of the flake ledger
# (BH-10652). bin/flaky-detect.sh and bin/lib/flaky.sh keep a ledger per
# workflow and head; this lib adds one row per Playwright test id, quarantines
# a test after E2E_FLAKE_SHAS distinct flaky shas, files ONE board ticket per
# test, and writes the active list to a repo variable the project's E2E
# workflow reads (project-3 TK-977 reads E2E_QUARANTINE).
#
# Sourced, never executed: no `set -e`, no `exit`, nothing at source time.
# The root is ${HARNESS:-${H:-}}; with no root every entry point returns 1.
#
# CONFIG IS ROWS (settings), never code:
#   flaky_e2e.projects                  space list of fleet projects; no row = none
#   flaky_e2e.<p>.workflow              the E2E workflow path (.github/workflows/e2e.yml)
#   flaky_e2e.<p>.artifact_prefix       artifact name prefix (e2e-result-shard-)
#   flaky_e2e.<p>.record_file           file inside each artifact zip (record.json)
#   flaky_e2e.<p>.main_branch           branch for "failed on main" and Production QA
#   flaky_e2e.<p>.variable              repo variable the active list goes to
#   flaky_e2e.<p>.protected             space list of path globs never quarantined;
#                                       unreadable, absent or empty = every test protected
#   flaky_e2e.<p>.spec_root             the repo-relative spec dir (e2e/). A record file
#                                       is matched only as a path under it (fe_spec_paths);
#                                       a file not under it, or no row = protected and
#                                       "spec changed" for evidence (b) (fail closed)
#   flaky_e2e.<p>.prodqa_workflow       Production QA workflow; no row = no QA filing
#   flaky_e2e.<p>.prodqa_artifact_prefix  optional; no row = the artifact_prefix row
# A missing path row skips that project with one log line.
#
# KNOBS (lane knobs, catalog/lanes.d/<lane>.knobs.d/<ENV>.json):
#   flaky-tier:   E2E_FLAKE_SHAS (3), E2E_QUARANTINE_MAX (5; 0 = kill switch),
#                 E2E_FLAKE_WINDOW_DAYS (7), E2E_PRODQA_MAX_NEW (5)
#   flaky-detect: E2E_FLAKE_MAX_RUNS (400), E2E_FLAKE_MAX_COMPARES (50)
#
# LEDGER ROWS. ci_flakes: workflow `playwright:<spec file>`, test `pw:<test id>`,
# kind flake. The spec file rides in the workflow column because ci_flakes has
# no file column and the protected check needs the file. bin/pipeline-health.sh
# and flaky_known_set (bin/lib/flaky.sh) skip these rows.
#
# EVIDENCE of a flake for (test id, sha):
#   (a) it failed and passed on that sha: in one record (a retry passed, or the
#       status is `flaky`), across two records, or it failed and a completed run
#       of the same workflow on that sha concluded success;
#   (b) it failed on a push run of the main branch, the newest earlier green main
#       push run is at sha P, and compare P...sha changed no file named the
#       test's spec file (under 300 files; 300+, a failed read or no green run =
#       not counted).
# Failed-only pairs wait in state/flaky-e2e/<p>.partial (a cache: losing it
# costs evidence that a later run would have paired, never a wrong row).
# state/flaky-e2e/<p>.seen holds `<run id>:<attempt>` already read.
#
# One tick of fe_tier (inside bin/flaky-tier.sh's lock): rows, evidence,
# candidates (protected, kill switch, cap), the ticket FIRST then the row,
# release on a closed ticket, projection. fe_prodqa files one ticket per red
# Production QA page. Under FE_DRY=1 every write prints `would: ...`.

_fe_root() { printf '%s' "${HARNESS:-${H:-}}"; }

# _fe_say <text> — the lane's `say` when it has one (bin/flaky-tier.sh), else
# stderr plus FE_LOG.
_fe_say() {
  if declare -F say >/dev/null 2>&1; then say "$*"; return 0; fi
  printf '  %s\n' "$*" >&2
  [ -n "${FE_LOG:-}" ] && printf '  %s\n' "$*" >> "$FE_LOG"
  return 0
}

# _fe_do <what> <cmd...> — the one gate every write goes through.
_fe_do() {
  local what="$1"; shift
  if [ "${FE_DRY:-0}" = 1 ]; then _fe_say "would: $what"; return 0; fi
  "$@"
}

# _fe_alert <lane-alert opts...> <text> — one alert on the flaky-tier lane.
_fe_alert() {
  local root text="${!#}"
  root=$(_fe_root); [ -n "$root" ] || return 1
  _fe_do "alert ${*:1:$#-1}: $text" "$root/bin/lane-alert.sh" "${@:1:$#-1}" flaky-tier "$text"
}

# _fe_int NAME DEFAULT [zero-ok] — a positive integer (or 0 with zero-ok),
# else the default, said out loud.
_fe_int() {
  local v="${!1:-}"
  if [ -z "$v" ]; then v="$2"
  elif [[ "$v" =~ ^[1-9][0-9]*$ ]]; then :
  elif [ "$v" = 0 ] && [ "${3:-}" = zero-ok ]; then :
  else _fe_say "$1='$v' is not a valid count; using $2"; v="$2"; fi
  printf -v "$1" '%s' "$v"
}

# fe_conf <project> <name> — the settings row flaky_e2e.<project>.<name>.
# rc 0 + value; rc 2 no row; rc 1 unreadable (no client, worker down).
fe_conf() {
  command -v setting_get >/dev/null 2>&1 || return 1
  setting_get "flaky_e2e.$1.$2"
}

# fe_projects — the project list (row flaky_e2e.projects), one name per word,
# each [a-z0-9-]. rc as fe_conf.
fe_projects() {
  local v rc=0 p out=""
  command -v setting_get >/dev/null 2>&1 || return 1
  v=$(setting_get flaky_e2e.projects) || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  for p in $v; do [[ "$p" =~ ^[a-z0-9-]+$ ]] && out="$out${out:+ }$p"; done
  printf '%s' "$out"
}

# fe_listed <project> — rc 0 when the project is in flaky_e2e.projects.
fe_listed() {
  local ps p
  ps=$(fe_projects 2>/dev/null) || return 1
  for p in $ps; do [ "$p" = "${1:-}" ] && return 0; done
  return 1
}

# fe_slug <project> — owner/repo from fleet.conf (the fleet-conf `repo` column).
fe_slug() {
  local root s
  root=$(_fe_root); [ -n "$root" ] || return 1
  s=$("$root/bin/fleet-conf.sh" "${1:-}" repo 2>/dev/null) || return 1
  [[ "$s" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  printf '%s' "$s"
}

# fe_spec_paths <file> <spec root> — every repo-relative reading of a record's
# file, one per line. The record's path shape is not known (repo-relative,
# `./`-prefixed, absolute on the runner, or relative to testDir), so: strip
# each leading `./`; the file itself when it starts with the root; and the
# suffix from EACH `/<root>` in it (an absolute runner path). rc 1 with no
# output when no reading is under the root (a testDir-relative path, or an
# empty root): the caller fails closed.
fe_spec_paths() {
  local f="${1:-}" root="${2:-}" rest n=0
  [ -n "$root" ] && [ -n "$f" ] || return 1
  root="${root#./}"; root="${root%/}/"
  while [[ "$f" == ./* ]]; do f="${f#./}"; done
  if [[ "$f" == "$root"* ]]; then printf '%s\n' "$f"; n=1; fi
  rest="$f"
  while [[ "$rest" == *"/$root"* ]]; do
    rest="${rest#*"/$root"}"; printf '%s%s\n' "$root" "$rest"; n=1
  done
  [ "$n" = 1 ]
}

# fe_protected <file> <glob list> <spec root> — rc 0 (and the matching glob,
# `no protected row` or `not under spec root`) when the file must never be
# quarantined. An empty glob list protects every file. A file with no reading
# under the spec root (fe_spec_paths) is protected; else it is protected when
# ANY reading matches a glob. A glob is a bash pattern; `*` crosses `/`, so
# `e2e/roles/**` is every file under e2e/roles/ and `e2e/rolesx/a.spec.ts` is not.
fe_protected() {
  local g c cands
  local -a gl=()
  read -r -a gl <<<"${2:-}"
  [ "${#gl[@]}" -gt 0 ] || { printf 'no protected row'; return 0; }
  cands=$(fe_spec_paths "${1:-}" "${3:-}") || { printf 'not under spec root %s' "${3:-(no row)}"; return 0; }
  while IFS= read -r c; do
    for g in "${gl[@]}"; do
      # shellcheck disable=SC2053 # $g is a glob on purpose
      [[ "$c" == $g ]] && { printf '%s' "$g"; return 0; }
    done
  done <<<"$cands"
  return 1
}

# fe_parse_record <file> — one record.json as TSV:
#   <test id> TAB <spec file> TAB <failed 0|1> TAB <passed 0|1>
# Shapes: `.tests`, `.results` or an array root; the id is .id // .testId //
# "<file> > <title>"; the file is .file // .location.file // the id before the
# first " > ". failed: a status failed/timedOut/interrupted/unexpected/flaky,
# or a failed attempt; passed: a status passed/expected/flaky, or a passed
# attempt. No id = dropped. Not JSON, or no list = rc 1 and no output.
fe_parse_record() {
  # shellcheck disable=SC2016 # jq program
  jq -r '
    def s: (. // "") | tostring | ascii_downcase;
    def clean: tostring | gsub("[\t\r\n]"; " ") | gsub("^ +| +$"; "");
    (if type == "array" then .
     elif type == "object" and ((.tests // null) | type) == "array" then .tests
     elif type == "object" and ((.results // null) | type) == "array" then .results
     else error("no test list") end)
    | .[] | select(type == "object")
    | (.file // .location.file // null) as $f0
    | (.title // .name // null) as $ti
    | (.id // .testId // (if $f0 != null and $ti != null then "\($f0) > \($ti)" else null end)) as $id0
    | select($id0 != null and ($id0 | tostring) != "")
    | ($id0 | clean) as $id
    | (($f0 // ($id | split(" > ")[0])) | clean) as $file
    | ((.status // .outcome) | s) as $top
    | [((.attempts // .results // []) | if type == "array" then .[] else empty end)
       | select(type == "object") | ((.status // .outcome) | s)] as $att
    | (if (["failed","timedout","interrupted","unexpected","flaky"] | index($top)) != null
          or ($att | any(. == "failed" or . == "timedout" or . == "interrupted")) then 1 else 0 end) as $fl
    | (if (["passed","expected","flaky"] | index($top)) != null
          or ($att | any(. == "passed" or . == "expected")) then 1 else 0 end) as $ps
    | [$id, $file, ($fl | tostring), ($ps | tostring)] | @tsv' "${1:-}" 2>/dev/null
}

_fe_h16() { printf '%s' "${1:-}" | sha256sum | cut -c1-16; }

# _fe_run_records <slug> <run id> <artifact prefix> <record file> <out> — every
# artifact of the run whose name starts with the prefix, downloaded, its record
# file parsed into <out>. rc 0 parsed; 3 the run has no such artifact; 1 a list,
# download or parse failure (the caller reads the run again next tick).
_fe_run_records() {
  local slug="$1" id="$2" pre="$3" rec="$4" out="$5" arts aid name n=0 prc
  [[ "$id" =~ ^[0-9]+$ ]] || return 1
  arts=$(gh api -X GET "repos/$slug/actions/runs/$id/artifacts" -f per_page=100 \
    -q '.artifacts[]? | select((.expired // false) | not) | [(.id | tostring), (.name // "")] | @tsv' 2>/dev/null) || return 1
  : > "$out"
  while IFS=$'\t' read -r aid name; do
    [[ "$aid" =~ ^[0-9]+$ ]] || continue
    case "$name" in "$pre"*) ;; *) continue ;; esac
    gh api "repos/$slug/actions/artifacts/$aid/zip" > "$out.zip" 2>/dev/null || return 1
    prc=0
    python3 -I - "$out.zip" "$rec" > "$out.json" 2>/dev/null <<'PY' || prc=$?
import os, sys, zipfile
path, want = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(path) as z:
    names = sorted(n for n in z.namelist() if os.path.basename(n) == want)
    if not names:
        sys.exit(3)
    sys.stdout.buffer.write(z.read(names[0]))
PY
    # exit 3: this zip holds no record file; skip it (no record at all = rc 3)
    [ "$prc" = 3 ] && continue
    [ "$prc" = 0 ] || return 1
    fe_parse_record "$out.json" >> "$out" || return 1
    n=$((n+1))
  done <<<"$arts"
  rm -f "$out.zip" "$out.json"
  [ "$n" -gt 0 ] || return 3
  return 0
}

# _fe_wfbase <path> — the workflow file name for the runs route, or rc 1.
_fe_wfbase() {
  local b="${1##*/}"
  [[ "$b" =~ ^[A-Za-z0-9_.-]+\.ya?ml$ ]] || return 1
  printf '%s' "$b"
}

# fe_detect <project> <slug> <since YYYY-MM-DD> [dry 0|1] — the reader. Writes
# ci_flakes rows (none under dry) and one log line. A project not in
# flaky_e2e.projects returns 0 at once.
fe_detect() {
  local p="${1:-}" slug="${2:-}" since="${3:-}" dry="${4:-0}" root wf base pre rec mainb
  root=$(_fe_root); [ -n "$root" ] || return 1
  fe_listed "$p" || return 0
  [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
  wf=$(fe_conf "$p" workflow) && pre=$(fe_conf "$p" artifact_prefix) && rec=$(fe_conf "$p" record_file) \
    && mainb=$(fe_conf "$p" main_branch) && base=$(_fe_wfbase "$wf") || {
    _fe_say "flaky-e2e $slug: a row flaky_e2e.$p.{workflow,artifact_prefix,record_file,main_branch} is missing, unreadable or not a workflow file; skipped"
    return 0; }
  # no spec_root row: evidence (b) counts nothing (every spec reads as changed)
  local sroot; sroot=$(fe_conf "$p" spec_root 2>/dev/null) || sroot=""
  # catalog/lanes.d/flaky-detect.knobs.d/E2E_FLAKE_MAX_RUNS.json, E2E_FLAKE_MAX_COMPARES.json
  local E2E_FLAKE_MAX_RUNS="${E2E_FLAKE_MAX_RUNS:-400}" E2E_FLAKE_MAX_COMPARES="${E2E_FLAKE_MAX_COMPARES:-50}"
  _fe_int E2E_FLAKE_MAX_RUNS 400; _fe_int E2E_FLAKE_MAX_COMPARES 50
  local sdir="$root/state/flaky-e2e" W page=1 maxp nseen P n listfail=0
  local seen="$sdir/$p.seen" part="$sdir/$p.partial"
  W=$(mktemp -d "${TMPDIR:-/tmp}/flaky-e2e.XXXXXX") || return 1
  touch "$W/seen0"; [ -r "$seen" ] && cp "$seen" "$W/seen0"
  nseen=$(wc -l < "$W/seen0")
  maxp=$(( (E2E_FLAKE_MAX_RUNS + nseen) / 100 + 1 ))

  # 1. the runs of the E2E workflow in the window, newest first.
  : > "$W/runs"
  while [ "$page" -le "$maxp" ]; do
    P=$(gh api -X GET "repos/$slug/actions/workflows/$base/runs" -f per_page=100 -f page="$page" -f "created=>=$since" \
      -q '.workflow_runs[]? | [(.id | tostring), ((.run_attempt // 1) | tostring), (.head_sha // ""), (.head_branch // ""), (.event // ""), (.status // ""), (.conclusion // ""), (.created_at // "")] | @tsv' 2>/dev/null) \
      || { listfail=1; break; }
    [ -n "$P" ] || break
    printf '%s\n' "$P" >> "$W/runs"
    n=$(printf '%s\n' "$P" | wc -l)
    [ "$n" -lt 100 ] && break
    page=$((page+1))
  done
  if [ "$listfail" = 1 ] && [ ! -s "$W/runs" ]; then
    _fe_say "flaky-e2e $slug: the runs listing of $base failed; nothing read"
    rm -rf "$W"; return 0
  fi
  # the green main push runs, for evidence (b): one page, newest first.
  gh api -X GET "repos/$slug/actions/workflows/$base/runs" -f per_page=100 -f branch="$mainb" -f event=push -f status=success \
    -q '.workflow_runs[]? | select(.conclusion == "success") | [(.head_sha // ""), (.created_at // "")] | @tsv' > "$W/green-main" 2>/dev/null || : > "$W/green-main"

  # 2. read the unseen completed runs, at most E2E_FLAKE_MAX_RUNS.
  local id att sha br ev st co cr key reads=0 failed_reads=0 capped=0 listed rrc
  listed=$(awk -F'\t' '$6 == "completed"' "$W/runs" | wc -l)
  : > "$W/obs"; : > "$W/seen-add"
  while IFS=$'\t' read -r id att sha br ev st co cr; do
    [ "$st" = completed ] && [ -n "$sha" ] || continue
    key="$id:$att"
    grep -qxF -- "$key" "$W/seen0" && continue
    case "$co" in success|failure|timed_out) ;; *) printf '%s\n' "$key" >> "$W/seen-add"; continue ;; esac
    if [ "$reads" -ge "$E2E_FLAKE_MAX_RUNS" ]; then capped=$((capped+1)); continue; fi
    reads=$((reads+1)); rrc=0
    _fe_run_records "$slug" "$id" "$pre" "$rec" "$W/rec" || rrc=$?
    case "$rrc" in
      0) awk -F'\t' -v OFS='\t' -v s="$sha" -v d="${cr:0:10}" -v c="$cr" -v m="$([ "$br" = "$mainb" ] && [ "$ev" = push ] && echo 1 || echo 0)" \
           '$1 != "" { print s, $1, $2, $3, $4, d, c, m }' "$W/rec" >> "$W/obs"
         printf '%s\n' "$key" >> "$W/seen-add" ;;
      3) printf '%s\n' "$key" >> "$W/seen-add" ;;
      *) failed_reads=$((failed_reads+1)) ;;
    esac
  done < "$W/runs"
  rm -f "$W/rec"

  # 3. pair the evidence. A sha with a green completed run passed every test.
  # only push, pull_request and merge_group runs: a workflow_dispatch run may run a subset of specs
  awk -F'\t' '$6 == "completed" && $7 == "success" && ($5 == "push" || $5 == "pull_request" || $5 == "merge_group") { print $3 }' "$W/runs" | sort -u > "$W/green-sha"
  [ -r "$part" ] && awk -F'\t' -v OFS='\t' -v s="$since" 'NF >= 6 && $4 >= s { print $1, $2, $3, "1", "0", $4, $5, $6 }' "$part" >> "$W/obs"
  # out: flake <sha> <test> <file> <day>   |   fail <sha> <test> <file> <day> <created> <main>
  awk -F'\t' -v OFS='\t' 'FILENAME == ARGV[1] { g[$1] = 1; next }
    { k = $1 SUBSEP $2
      if (!(k in file)) { file[k] = $3; ord[++n] = k }
      if ($4 == 1) { f[k] = 1; if ($6 > day[k]) day[k] = $6; if (cr[k] == "" || $7 < cr[k]) cr[k] = $7; if ($8 == 1) m[k] = 1 }
      if ($5 == 1) p[k] = 1 }
    END { for (i = 1; i <= n; i++) { k = ord[i]; if (!(k in f)) continue
            split(k, a, SUBSEP)
            if ((k in p) || (a[1] in g)) print "flake", a[1], a[2], file[k], day[k]
            else print "fail", a[1], a[2], file[k], day[k], cr[k], (k in m) ? 1 : 0 } }' "$W/green-sha" "$W/obs" > "$W/pairs"

  # 4. evidence (b) for a failed-only pair on a main push run.
  local compares=0 bcapped=0 kind t file day c mflag prev files cnt sp
  : > "$W/rows"; : > "$W/part-new"
  while IFS=$'\t' read -r kind sha t file day c mflag; do
    if [ "$kind" = flake ]; then printf '%s\t%s\t%s\t%s\n' "$sha" "$t" "$file" "$day" >> "$W/rows"; continue; fi
    if [ "$mflag" = 1 ]; then
      prev=$(awk -F'\t' -v c="$c" -v s="$sha" '$1 != s && $1 != "" && $2 < c { print $1; exit }' "$W/green-main")
      if [ -z "$prev" ]; then mflag=0
      elif [ "$compares" -ge "$E2E_FLAKE_MAX_COMPARES" ]; then bcapped=$((bcapped+1))
      elif [[ "$prev" =~ ^[0-9a-f]{7,64}$ ]] && [[ "$sha" =~ ^[0-9a-f]{7,64}$ ]]; then
        compares=$((compares+1))
        if files=$(gh api "repos/$slug/compare/$prev...$sha" -q '(.files // [] | length | tostring), (.files[]?.filename)' 2>/dev/null); then
          cnt=$(head -n 1 <<<"$files")
          mflag=0
          # a file with no reading under the spec root counts as changed (fail closed)
          if [[ "$cnt" =~ ^[0-9]+$ ]] && [ "$cnt" -lt 300 ] && sp=$(fe_spec_paths "$file" "$sroot") \
             && ! grep -qxF -f <(printf '%s\n' "$sp") <<<"$(tail -n +2 <<<"$files")"; then
            printf '%s\t%s\t%s\t%s\n' "$sha" "$t" "$file" "$day" >> "$W/rows"; continue
          fi
        fi
      else mflag=0
      fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$sha" "$t" "$file" "$day" "$c" "$mflag" >> "$W/part-new"
  done < "$W/pairs"

  # 5. write the rows, then the caches.
  local wrote=0 werr=0
  while IFS=$'\t' read -r sha t file day; do
    [ -n "$t" ] || continue
    if [ "${#t}" -gt 500 ] || [ "${#file}" -gt 500 ]; then _fe_say "flaky-e2e $slug: test id over 500 characters skipped"; continue; fi
    if [ "$dry" = 1 ]; then wrote=$((wrote+1)); continue; fi
    if command -v metric_flake >/dev/null 2>&1 && metric_flake "$slug" "playwright:$file" "pw:$t" "$sha" "$day" flake; then
      wrote=$((wrote+1))
    else werr=$((werr+1)); fi
  done < "$W/rows"
  if [ "$dry" != 1 ]; then
    mkdir -p "$sdir" 2>/dev/null
    # seen: keep the keys still listed in the window, plus this tick's.
    { awk -F'\t' '{ print $1 ":" $2 }' "$W/runs" | grep -xF -f "$W/seen0" 2>/dev/null; cat "$W/seen-add"; } | sort -u > "$W/seen1"
    [ "$werr" = 0 ] && cp "$W/seen1" "$seen.tmp" && mv "$seen.tmp" "$seen"
    # a failed row write keeps the old partial too: the run is read again next tick
    [ "$werr" = 0 ] && cp "$W/part-new" "$part.tmp" && mv "$part.tmp" "$part"
  fi
  local line
  line="flaky-e2e $slug runs=$reads/$listed capped=$capped failed_reads=$failed_reads flake_shas=$wrote write_errors=$werr compares=$compares compares_capped=$bcapped$([ "$dry" = 1 ] && echo ' dry=1')"
  _fe_say "$line"
  rm -rf "$W"
  return 0
}

# fe_generation <slug> <test> — 1 + the activations of (repo, test) in
# flaky_quarantine_changes (an audit row whose after_active is 1 and whose
# before_active was 0 or no row). rc 1 when the audit read fails.
fe_generation() {
  local q resp n
  command -v _jobs_req >/dev/null 2>&1 || return 1
  q=$(jq -nr --arg r "${1:-}" --arg t "${2:-}" '"repo=\($r | @uri)&test=\($t | @uri)&limit=200"') || return 1
  resp=$(_jobs_req GET "/api/metrics/flakes/quarantine/changes?$q") || return 1
  n=$(printf '%s' "$resp" | jq -er '(.changes | if type == "array" then . else error("no changes") end)
    | [.[] | select((.after_active == 1 or .after_active == true)
                    and (.before_active == null or .before_active == 0 or .before_active == false))] | length' 2>/dev/null) || return 1
  printf '%s' "$((n + 1))"
}

_fe_tracker_load() {
  local root
  command -v tracker_context >/dev/null 2>&1 && return 0
  root=$(_fe_root); [ -n "$root" ] || return 1
  # shellcheck source=bin/lib/tracker.sh
  . "$root/bin/lib/tracker.sh"
}

# fe_ticket_state <project> <ticket id> — open | closed (the tracker's rule:
# done, closed, cancelled, canceled, archived = closed). rc 1 on a failed read.
fe_ticket_state() {
  (
    _fe_tracker_load || exit 1
    tracker_context "${1:-}" flaky-e2e 2>/dev/null || exit 1
    out=$(tracker_read "${2:-}" 2>/dev/null) || exit 1
    printf '%s' "$out" | jq -er '.state | select(. == "open" or . == "closed")' 2>/dev/null
  )
}

# fe_file_ticket <project> <idem key> <titlefile> <bodyfile> — the ONE board
# filer (flaky tests and Production QA pages). The title carries `[<idem>]`; a
# ticket on the board whose title holds it is reused, else a new one is created
# with Idempotency-Key: <idem> and X-Origin: harness_triage. Prints
# `<id> TAB <key> TAB new|reused`. rc 3 when the project's tracker is not a
# board; rc 1 on any failure (one line on FE_ERR, when set). Under FE_DRY=1 it
# sends nothing and prints `dry TAB DRY TAB new`.
fe_file_ticket() {
  local p="${1:-}" idem="${2:-}" tf="${3:-}" bf="${4:-}"
  [[ "$idem" =~ ^[a-z0-9-]{1,64}$ ]] && [ -r "$tf" ] && [ -r "$bf" ] || return 1
  if [ "${FE_DRY:-0}" = 1 ]; then
    _fe_say "would: ticket $idem: $(head -n 1 "$tf")"
    printf 'dry\tDRY\tnew\n'; return 0
  fi
  local out rc=0
  out=$(
    _fe_tracker_load || { echo "bin/lib/tracker.sh missing" >&2; exit 1; }
    tracker_context "$p" flaky-e2e 2>/dev/null || { echo "tracker context missing: ${TRK_CTX_MISSING:-?}" >&2; exit 1; }
    [ "${TRK_ADAPTER:-}" = board ] || { echo "the tracker of $p is ${TRK_ADAPTER:-?}, not board" >&2; exit 3; }
    hits=$(tracker_search "$idem" 2>/dev/null) || { echo "board search failed" >&2; exit 1; }
    hit=$(printf '%s' "$hits" | jq -r --arg m "[$idem]" \
      '[.[] | select((.title // "") | contains($m)) | select((.key // "") != "")][0] // empty | "\(.id)\t\(.key)"' 2>/dev/null)
    if [ -n "$hit" ]; then printf '%s\treused\n' "$hit"; exit 0; fi
    created=$(TRK_CREATE_IDEM="$idem" TRK_BOARD_ORIGIN=harness_triage tracker_create "$tf" "$bf" 2>/dev/null) \
      || { echo "board create failed" >&2; exit 1; }
    printf '%s' "$created" | jq -er 'select((.id | type) == "string" and (.key | type) == "string") | "\(.id)\t\(.key)\tnew"' 2>/dev/null \
      || { echo "board create answered no id and key" >&2; exit 1; }
  ) 2> "${FE_ERR:-/dev/null}" || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  printf '%s\n' "$out"
}

# _fe_admin_token — GH_ADMIN_TOKEN, else env/github-admin.env (as flaky-tier step 6).
_fe_admin_token() {
  local root envd
  [ -n "${GH_ADMIN_TOKEN:-}" ] && { printf '%s' "$GH_ADMIN_TOKEN"; return 0; }
  root=$(_fe_root); [ -n "$root" ] || return 1
  envd="$root/env"; command -v harness_env_dir >/dev/null 2>&1 && envd=$(harness_env_dir "$root")
  sed -n 's/^\(export \)\{0,1\}GH_ADMIN_TOKEN=//p' "$envd/github-admin.env" 2>/dev/null | tr -d "\"'" | head -n 1
}

# _fe_project_var <slug> <name> <json value> — GET, then POST (404) or PATCH
# (differs), with the admin token. Sets FE_PROJ updated|same|failed and FE_WHY.
_fe_project_var() {
  local slug="$1" name="$2" want="$3" adm V rc=0 cur m p
  local -a a=()
  FE_WHY=""
  adm=$(_fe_admin_token)
  [ -n "$adm" ] || { FE_PROJ=failed; FE_WHY="no admin token"; return 1; }
  command -v gh_rest_var >/dev/null 2>&1 && command -v gh_rest >/dev/null 2>&1 \
    || { FE_PROJ=failed; FE_WHY="gh_rest helpers missing"; return 1; }
  V="repos/$slug/actions/variables"
  GH_ETAG=0 GH_TOKEN="$adm" gh_rest_var cur GET "$V/$name" || rc=$?
  if [ "$rc" = 0 ] && [ "$(printf '%s' "$cur" | jq -r '.value // empty' 2>/dev/null)" = "$want" ]; then FE_PROJ=same; return 0; fi
  if [ "$rc" != 0 ] && [ "$rc" != 44 ]; then FE_PROJ=failed; FE_WHY="variable read HTTP ${GH_REST_STATUS:-?}"; return 1; fi
  if [ "$rc" = 44 ]; then m=POST; p="$V"; a=(-f "name=$name"); else m=PATCH; p="$V/$name"; fi
  if GH_ETAG=0 GH_TOKEN="$adm" _fe_do "variable $name=$want ($m)" gh_rest "$m" "$p" ${a[@]+"${a[@]}"} -f "value=$want" > /dev/null; then
    FE_PROJ=updated; _fe_say "$name=$want"; return 0
  fi
  FE_PROJ=failed; FE_WHY="variable $m HTTP ${GH_REST_STATUS:-?}"; return 1
}

# fe_tier <project> <slug> — one tick of the quarantine for one project (see
# the header). FE_NOW is the clock (bin/flaky-tier.sh passes its NOW).
fe_tier() {
  local p="${1:-}" slug="${2:-}" now="${FE_NOW:-$(date -u +%s)}" W var prot protrc=0 sroot since ev=ok
  # catalog/lanes.d/flaky-tier.knobs.d/E2E_FLAKE_SHAS.json, E2E_QUARANTINE_MAX.json, E2E_FLAKE_WINDOW_DAYS.json
  local E2E_FLAKE_SHAS="${E2E_FLAKE_SHAS:-3}" E2E_QUARANTINE_MAX="${E2E_QUARANTINE_MAX:-5}" E2E_FLAKE_WINDOW_DAYS="${E2E_FLAKE_WINDOW_DAYS:-7}"
  _fe_int E2E_FLAKE_SHAS 3; _fe_int E2E_QUARANTINE_MAX 5 zero-ok; _fe_int E2E_FLAKE_WINDOW_DAYS 7
  local MAX="$E2E_QUARANTINE_MAX" cand=0 quar=0 filed=0 protn=0 held=0 rel=0
  FE_PROJ=skipped; FE_WHY=""
  W=$(mktemp -d "${TMPDIR:-/tmp}/flaky-e2e-tier.XXXXXX") || return 1
  local FE_ERR="$W/err"

  # 1. rows
  if ! metric_flake_quarantine_rows "$slug" > "$W/rows" 2>/dev/null; then
    _fe_say "flaky-e2e $slug: quarantine rows unreadable; nothing quarantined, released or projected"
    _fe_alert --id "flaky-e2e-rows-unreadable:$slug" --severity warn \
      "flaky-e2e $slug: quarantine rows unreadable (worker down or route missing); no Playwright quarantine change this tick"
    _fe_tick "$slug" 0 0 0 0 0 0; rm -rf "$W"; return 0
  fi
  _fe_alert --resolve --id "flaky-e2e-rows-unreadable:$slug" "flaky-e2e $slug: quarantine rows readable again"
  var=$(fe_conf "$p" variable 2>/dev/null) || var=""
  prot=$(fe_conf "$p" protected 2>/dev/null) || protrc=$?
  # no spec_root row = every file reads "not under spec root" = protected
  sroot=$(fe_conf "$p" spec_root 2>/dev/null) || sroot=""

  # 2. evidence: distinct (test, sha) flake pairs at the Playwright level. A
  # test with an INACTIVE row counts only shas from a day after that row's day.
  since=$(date -u -d "@$((now - E2E_FLAKE_WINDOW_DAYS * 86400))" +%F)
  if metric_flakes_list 2000 "$slug" "$since" > "$W/ev" 2>/dev/null; then
    [ "$(wc -l < "$W/ev")" -ge 2000 ] && _fe_say "flaky-e2e $slug: evidence capped at 2000 rows; counts are a lower bound"
  else
    ev=unread; : > "$W/ev"
    _fe_say "flaky-e2e $slug: flake evidence unreadable; no new quarantine (release and projection still run)"
  fi
  awk -F'\t' -v OFS='\t' 'FILENAME == ARGV[1] {
      if ($2 == "0") { d = substr($4, 1, 10); cut[$1] = (d ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) ? d : "X" }
      next }
    $6 == "flake" && $3 ~ /^playwright:/ && $4 ~ /^pw:./ {
      if (($4 in cut) && (cut[$4] == "X" || !($1 > cut[$4]))) next
      if (!(($4, $5) in seen)) { seen[$4, $5] = 1; print $4, $5, $1, substr($3, 12) } }' "$W/rows" "$W/ev" > "$W/heads"
  # <test> <count> <file> <first day>
  awk -F'\t' -v OFS='\t' '{ n[$1]++; f[$1] = $4; if (!($1 in d) || $3 < d[$1]) d[$1] = $3 }
    END { for (t in n) print t, n[t], f[t], d[t] }' "$W/heads" | LC_ALL=C sort -t$'\t' -k2,2nr -k1,1 > "$W/counts"
  awk -F'\t' '$2 == "1" && $1 ~ /^pw:/ { print $1 }' "$W/rows" > "$W/active"
  local nactive slots t n file first why gen h16 idem tk tid tkey how reason qown="" qorc
  nactive=$(wc -l < "$W/active"); slots=$((MAX - nactive)); [ "$slots" -lt 0 ] && slots=0

  # 3-4. candidates: protected, kill switch, cap; the ticket FIRST, then the row.
  if [ "$ev" = ok ]; then
    while IFS=$'\t' read -r t n file first; do
      [ -n "$t" ] && [ "$n" -ge "$E2E_FLAKE_SHAS" ] || continue
      grep -qxF -- "$t" "$W/active" && continue
      cand=$((cand+1))
      if [ "$protrc" != 0 ]; then protn=$((protn+1)); _fe_say "protected: $t (protected row flaky_e2e.$p.protected unreadable)"; continue; fi
      if why=$(fe_protected "$file" "$prot" "$sroot"); then protn=$((protn+1)); _fe_say "protected: $t ($file: $why)"; continue; fi
      if [ "$MAX" = 0 ]; then held=$((held+1)); _fe_say "held: $t (kill switch E2E_QUARANTINE_MAX=0)"; continue; fi
      if [ "$slots" -le 0 ]; then held=$((held+1)); _fe_say "held: $t (cap E2E_QUARANTINE_MAX=$MAX reached)"; continue; fi
      # BH-11760: the row names its owner, settings row ci.quarantine.owner.flaky-e2e,
      # read once per tick. No row or an unreadable one: no ticket, no row, one
      # deduplicated alert; release and projection still run. `-` = no owner.
      if [ -z "$qown" ]; then
        qorc=0; qown=$(metric_flake_quarantine_owner flaky-e2e 2>/dev/null) || qorc=$?
        if [ "$qorc" != 0 ] || [ -z "$qown" ]; then
          qown="-"
          _fe_alert --id "flaky-e2e-owner-missing" --severity warn \
            "flaky-e2e $slug: settings row ci.quarantine.owner.flaky-e2e $([ "$qorc" = 2 ] && echo is missing || echo is unreadable or not a login); no Playwright test quarantined this tick"
        else _fe_alert --resolve --id "flaky-e2e-owner-missing" "flaky-e2e: quarantine owner row readable again"; fi
      fi
      if [ "$qown" = "-" ]; then held=$((held+1)); _fe_say "held: $t (no quarantine owner: settings row ci.quarantine.owner.flaky-e2e)"; continue; fi
      gen=$(fe_generation "$slug" "$t") || { _fe_say "skip $t: quarantine history unreadable"; continue; }
      h16=$(_fe_h16 "${t#pw:}"); idem="flake-$h16-g$gen"
      printf 'Flaky E2E test quarantined: %.150s [%s]\n' "${t#pw:}" "$idem" > "$W/title"
      {
        printf 'We quarantined the Playwright test `%s` in `%s`.\n\n' "${t#pw:}" "$file"
        printf 'It failed and passed on the same commit on %s commits in %s days (threshold %s):\n' "$n" "$E2E_FLAKE_WINDOW_DAYS" "$E2E_FLAKE_SHAS"
        awk -F'\t' -v t="$t" '$1 == t { printf "- %s on %s\n", substr($2, 1, 12), $3 }' "$W/heads"
        printf '\nWhat that means: E2E still runs this test, but its result no longer fails a PR. The list is the repo variable `%s`, which the E2E workflow reads.\n\n' "${var:-E2E_QUARANTINE}"
        printf 'How it ends: fix the flake, then close this ticket. The next daily harness run takes the test out of the list.\n\n'
        printf 'Key: %s\n' "$idem"
      } > "$W/body"
      : > "$FE_ERR"
      how=0; tk=$(fe_file_ticket "$p" "$idem" "$W/title" "$W/body") || how=$?
      if [ "$how" != 0 ]; then
        _fe_say "skip $t: ticket not filed ($(cat "$FE_ERR" 2>/dev/null)); no quarantine without its ticket"; continue
      fi
      IFS=$'\t' read -r tid tkey how <<<"$tk"
      [ "$how" = new ] && filed=$((filed+1))
      _fe_say "$t: ticket $tkey ($how, $idem)"
      reason="auto (flaky-e2e): $n flaky shas since $first; file $file; ticket board:$tid $tkey"
      if _fe_do "put $t active=1 ($tkey)" metric_flake_quarantine_put "$slug" "$t" 1 "$reason" flaky-e2e "$qown"; then
        quar=$((quar+1)); slots=$((slots-1)); _fe_say "quarantined $t ($n shas, ticket $tkey)"
      else _fe_say "row write failed for $t; ticket $tkey stays and the next tick reuses it"; fi
    done < "$W/counts"
  fi

  # 5. release: an active row written by flaky-e2e whose ticket reads closed.
  local a actor st
  while IFS=$'\t' read -r t a actor _ reason; do
    [ "$a" = 1 ] && [ "$actor" = flaky-e2e ] || continue
    case "$t" in pw:*) ;; *) continue ;; esac
    tid=$(printf '%s' "$reason" | sed -n 's/.*ticket board:\([A-Za-z0-9_.:-]*\) \([^ ;]*\).*/\1/p')
    tkey=$(printf '%s' "$reason" | sed -n 's/.*ticket board:\([A-Za-z0-9_.:-]*\) \([^ ;]*\).*/\2/p')
    [ -n "$tid" ] || { _fe_say "keep $t: no ticket id in its reason"; continue; }
    st=$(fe_ticket_state "$p" "$tid") || { _fe_say "keep $t: ticket $tkey unreadable"; continue; }
    [ "$st" = closed ] || continue
    if _fe_do "put $t active=0 (ticket $tkey closed)" metric_flake_quarantine_put "$slug" "$t" 0 "released: ticket $tkey closed" flaky-e2e; then
      rel=$((rel+1)); _fe_say "released $t (ticket $tkey closed)"
    else _fe_say "release write failed for $t"; fi
  done < "$W/rows"

  # 6. projection: active Playwright rows, minus protected, at most MAX.
  if ! [[ "$var" =~ ^[A-Z_][A-Z0-9_]{0,99}$ ]]; then FE_PROJ=failed; FE_WHY="no valid row flaky_e2e.$p.variable"
  elif [ "$protrc" = 1 ]; then FE_PROJ=failed; FE_WHY="protected row unreadable"
  elif ! metric_flake_quarantine_rows "$slug" > "$W/rows2" 2>/dev/null; then FE_PROJ=failed; FE_WHY="rows re-read failed"
  else
    : > "$W/want"
    if [ "$MAX" != 0 ]; then
      awk -F'\t' -v OFS='\t' '$2 == "1" && $1 ~ /^pw:./ { print $4, $1, $5 }' "$W/rows2" | LC_ALL=C sort -t$'\t' -k1,1 -k2,2 \
        | while IFS=$'\t' read -r _ t reason; do
            file=$(printf '%s' "$reason" | sed -n 's/.*; file \([^;]*\); ticket .*/\1/p')
            [ -n "$file" ] || { file="${t#pw:}"; file="${file%% > *}"; }
            fe_protected "$file" "$prot" "$sroot" >/dev/null && continue
            printf '%s\n' "${t#pw:}"
          done | head -n "$MAX" > "$W/want"
    fi
    _fe_project_var "$slug" "$var" "$(LC_ALL=C sort -u "$W/want" | jq -Rsc 'split("\n") | map(select(. != ""))')"
  fi
  if [ "$FE_PROJ" = failed ]; then
    _fe_alert --id "flaky-e2e-projection:$slug" --severity warn \
      "flaky-e2e $slug: ${var:-the variable} not projected ($FE_WHY); the E2E workflow keeps the old value, retry next tick"
  else
    _fe_alert --resolve --id "flaky-e2e-projection:$slug" "flaky-e2e $slug: ${var:-the variable} projected again"
  fi
  _fe_tick "$slug" "$cand" "$quar" "$filed" "$protn" "$held" "$rel"
  rm -rf "$W"
  return 0
}

# _fe_tick <slug> <cand> <quar> <filed> <prot> <held> <rel> — the one tick line.
_fe_tick() {
  local root line
  line=$(printf '%s flaky-e2e %s: candidates=%s quarantined=%s filed=%s protected=%s held=%s released=%s projection=%s%s' \
    "$(date -u -d "@${FE_NOW:-$(date -u +%s)}" '+%Y-%m-%d %H:%M:%SZ')" "$1" "$2" "$3" "$4" "$5" "$6" "$7" "${FE_PROJ:-skipped}" \
    "$([ "${FE_DRY:-0}" = 1 ] && echo ' [dry-run]')")
  root=$(_fe_root)
  printf '%s\n' "$line"
  [ -n "$root" ] && mkdir -p "$root/logs" 2>/dev/null && printf '%s\n' "$line" >> "$root/logs/flaky-tier.log"
  return 0
}

# fe_prodqa <project> <slug> — the newest completed Production QA run on the
# main branch. A failure: one ticket per red page (the failed entry's spec
# file), key prodqa-<sha256(page)[:16]>-g<n>, the ticket FIRST then the ledger
# row (kind e2e_prodqa, key `<slug> <h16>`). An open ticket for the page = no
# new ticket; a closed one = generation + 1. More than E2E_PRODQA_MAX_NEW red
# pages = no ticket and one warn alert.
fe_prodqa() {
  local p="${1:-}" slug="${2:-}" wf base mainb pre rec W run id sha co np
  wf=$(fe_conf "$p" prodqa_workflow 2>/dev/null) || return 0
  # catalog/lanes.d/flaky-tier.knobs.d/E2E_PRODQA_MAX_NEW.json
  local E2E_PRODQA_MAX_NEW="${E2E_PRODQA_MAX_NEW:-5}"
  _fe_int E2E_PRODQA_MAX_NEW 5
  base=$(_fe_wfbase "$wf") && mainb=$(fe_conf "$p" main_branch 2>/dev/null) && rec=$(fe_conf "$p" record_file 2>/dev/null) \
    || { _fe_say "flaky-e2e $slug prodqa: a row (prodqa_workflow, main_branch, record_file) is missing or bad; skipped"; return 0; }
  pre=$(fe_conf "$p" prodqa_artifact_prefix 2>/dev/null) || pre=$(fe_conf "$p" artifact_prefix 2>/dev/null) \
    || { _fe_say "flaky-e2e $slug prodqa: no artifact prefix row; skipped"; return 0; }
  run=$(gh api -X GET "repos/$slug/actions/workflows/$base/runs" -f branch="$mainb" -f status=completed -f per_page=1 \
    -q '.workflow_runs[0] // empty | [(.id | tostring), (.head_sha // ""), (.conclusion // "")] | @tsv' 2>/dev/null) \
    || { _fe_say "flaky-e2e $slug prodqa: the runs read failed; nothing filed"; return 0; }
  IFS=$'\t' read -r id sha co <<<"$run"
  [ "$co" = failure ] || { _fe_say "flaky-e2e $slug prodqa: newest run ${id:-none} is ${co:-absent}; nothing to file"; return 0; }
  W=$(mktemp -d "${TMPDIR:-/tmp}/flaky-e2e-qa.XXXXXX") || return 1
  local FE_ERR="$W/err"
  if ! _fe_run_records "$slug" "$id" "$pre" "$rec" "$W/rec"; then
    _fe_say "flaky-e2e $slug prodqa: run $id records unreadable; nothing filed"; rm -rf "$W"; return 0
  fi
  awk -F'\t' '$3 == 1 && $4 == 0 && $2 != "" { print $2 }' "$W/rec" | LC_ALL=C sort -u > "$W/pages"
  np=$(wc -l < "$W/pages")
  if [ "$np" -gt "$E2E_PRODQA_MAX_NEW" ]; then
    _fe_say "flaky-e2e $slug prodqa: $np red pages > E2E_PRODQA_MAX_NEW=$E2E_PRODQA_MAX_NEW; filing none"
    _fe_alert --id "flaky-e2e-prodqa-mass:$slug" --severity warn \
      "flaky-e2e $slug: Production QA run $id is red on $np pages at once; that looks like an outage, so no page ticket was filed"
    rm -rf "$W"; return 0
  fi
  _fe_alert --resolve --id "flaky-e2e-prodqa-mass:$slug" "flaky-e2e $slug: Production QA red pages back under the cap"
  local page h16 lk row lrc g tid tkey st idem tk how filed=0
  while IFS= read -r page; do
    [ -n "$page" ] || continue
    h16=$(_fe_h16 "$page"); lk="$slug $h16"; lrc=0
    row=$(job_ledger_row e2e_prodqa "$lk" 2>/dev/null) || lrc=$?
    case "$lrc" in
      2) g=1 ;;
      0) g=$(printf '%s' "$row" | jq -r '.detail | fromjson? | .g // empty' 2>/dev/null)
         tid=$(printf '%s' "$row" | jq -r '.detail | fromjson? | .id // empty' 2>/dev/null)
         [[ "$g" =~ ^[0-9]+$ ]] && [ -n "$tid" ] || { _fe_say "prodqa $page: ledger row unreadable; skipped"; continue; }
         st=$(fe_ticket_state "$p" "$tid") || { _fe_say "prodqa $page: ticket $tid unreadable; skipped"; continue; }
         [ "$st" = closed ] || { _fe_say "prodqa $page: ticket $tid still open"; continue; }
         g=$((g+1)) ;;
      *) _fe_say "flaky-e2e $slug prodqa: the ledger is unreadable; nothing filed"; break ;;
    esac
    idem="prodqa-$h16-g$g"
    printf 'Production QA page red: %.150s [%s]\n' "$page" "$idem" > "$W/title"
    {
      printf 'The Production QA run %s on `%s` at %s failed on the page `%s`.\n\n' "$id" "$mainb" "${sha:0:12}" "$page"
      printf 'Failed tests:\n'
      awk -F'\t' -v pg="$page" 'n < 20 && $2 == pg && $3 == 1 && $4 == 0 { n++; printf "- %s\n", $1 }' "$W/rec"
      printf '\nHow it ends: fix the page, then close this ticket. If the page is red again after that, we file a new ticket.\n\n'
      printf 'Key: %s\n' "$idem"
    } > "$W/body"
    : > "$FE_ERR"
    how=0; tk=$(fe_file_ticket "$p" "$idem" "$W/title" "$W/body") || how=$?
    [ "$how" = 0 ] || { _fe_say "prodqa $page: ticket not filed ($(cat "$FE_ERR" 2>/dev/null))"; continue; }
    IFS=$'\t' read -r tid tkey how <<<"$tk"
    [ "$how" = new ] && filed=$((filed+1))
    _fe_say "prodqa $page: ticket $tkey ($how, $idem)"
    _fe_do "ledger e2e_prodqa $lk g=$g" job_ledger_put e2e_prodqa "$lk" filed \
      "$(jq -nc --argjson g "$g" --arg i "$tid" --arg k "$tkey" --arg p "$page" '{g: $g, id: $i, key: $k, page: $p}')" \
      || _fe_say "prodqa $page: ledger write failed; the next tick reuses ticket $tkey"
  done < "$W/pages"
  _fe_say "flaky-e2e $slug prodqa: run $id red pages=$np filed=$filed"
  rm -rf "$W"
  return 0
}

# fe_tier_all — bin/flaky-tier.sh step 8: fe_tier and fe_prodqa for every
# project in flaky_e2e.projects, each with its own repo's App token.
fe_tier_all() {
  local ps rc=0 p slug
  ps=$(fe_projects 2>/dev/null) || rc=$?
  if [ "$rc" != 0 ]; then
    _fe_say "flaky-e2e: settings row flaky_e2e.projects $([ "$rc" = 2 ] && echo absent || echo unreadable); no Playwright quarantine"
    return 0
  fi
  [ -n "$ps" ] || { _fe_say "flaky-e2e: flaky_e2e.projects lists no project"; return 0; }
  for p in $ps; do
    slug=$(fe_slug "$p") || { _fe_say "flaky-e2e $p: no repo in fleet.conf; skipped"; continue; }
    command -v gh_auth_for >/dev/null 2>&1 && gh_auth_for "$slug" >/dev/null 2>&1
    fe_tier "$p" "$slug"
    fe_prodqa "$p" "$slug"
  done
  command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset
  return 0
}
