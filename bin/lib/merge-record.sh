#!/bin/bash
# shellcheck shell=bash
# bin/lib/merge-record.sh — BH-11926: one merge record per (repo, PR, head),
# built by code from evidence that is bound to that head. Sourced, never run.
# Callers: bin/merge-conductor.d/bh-11926-merge-record.sh, bin/merge-record.sh
# and bin/lib/rb/pr.sh (mr_qa_record only).
#
# THE RECORD is the detail of ledger row merge_record `<owner/repo>#<n>@<head40>`:
#   {v, repo, pr, head, base, live, risk:{level,rule}, gates:[{id,result,rule,ev,at}],
#    verdict:{word,source,id}, decision, blockers}
# `base` is the merge base of the head, null when the compare was not read.
# `result` is pass, fail or could-not-run. A gate that does not apply is a pass
# with the rule `n/a: <rule>`. `live` is what the conductor did: merge or hold.
# No build time and no clock value goes in: the same evidence, the same bytes.
# The row status: pending, agree-merge, agree-hold, diff-no-merge (the conductor
# merged and the record refuses), diff-merge (it held and the record would
# merge), or explained-<diff word> (bin/merge-record.sh explain).
#
# mr_mode <owner/repo>      prints off | shadow | enforce | hold. The settings row
#   merge_record.mode.<owner>.<name> (lower case), then merge_record.mode, else
#   off. A value that is none of the three is off. When the rows can not be
#   read, the last copy in state/settings-cache.json decides, at any age: there
#   `enforce` is hold (nothing merges this tick), any other value is off.
# mr_knob <name>            the row merge_record.<name>, else its fallback below.
# mr_collect <dir> <repo> <pr> <head> <merge|hold> [check-id] [merge-base]
#   Reads the evidence into <dir>, the reads in parallel. A read that fails
#   leaves its file out. MR_PBASE = the base branch for the first compare (main).
#   After a merge, <merge-base> must be given: main then holds the head, and a
#   compare from main is empty. Always rc 0.
#   Column 1 of fleet.conf names the project for GET /api/review-plan/ready, so
#   the mode is review.specialists_mode.<project>. The gate `specialists` binds
#   only in enforce. In shadow and off it is n/a and its rule says what is owed.
# mr_build <dir>            prints the record. Reads files only: no network, no
#   clock. rc 1 and no output for a head that is not 40 hex or an empty catalog.
# mr_decide                 stdin: a gates array; prints {decision, blockers}.
#   merge only when there is a gate and every result is `pass`.
# mr_status <record-file> <final 0|1>   the row status. pending = no gate failed,
#   one could not run, and it is not final.
# mr_put <record-file> <status>   writes the row; rc 1 = not written. The worker
#   cuts a detail at 4000 characters, and cut JSON is not JSON, so over
#   MR_DETAIL_MAX bytes the rules of the passed gates go; if it is still too
#   long nothing is written and one MERGE_RECORD_TOO_LONG line is logged.
# mr_proof_command <base> <head> <try>, mr_proof_send <project> <base> <head> <try>
#   The red-to-green run (bin/test-proof.sh) as one row of the checks queue;
#   send prints the check id, rc 1 = not queued. The script comes from the base.
# mr_qa_record <repo> <head> <ui 0|1> <wait-preview rc> <qa.md>
#   The preview QA result of a build, as ledger row merge_gate
#   `<repo>@<head>:preview-qa`. Always rc 0.
# Needs jq. gh_rest, _jobs_req, setting_get, vd_standing, ae_mergify_admit_checks
# come from the caller; a missing one is a read that failed.

MR_DETAIL_MAX=3900   # under the 4000 characters of PUT /api/ledger (worker/jobs/src/routes/ledger.js)
_MR_DIR="${BASH_SOURCE[0]%/*}"
# shellcheck source=bin/lib/mc/check-run-state.sh
command -v crs_word >/dev/null 2>&1 || { [ -r "$_MR_DIR/mc/check-run-state.sh" ] && . "$_MR_DIR/mc/check-run-state.sh"; }

_mr_root() { printf '%s' "${HARNESS:-${H:-}}"; }
_mr_log() {
  if command -v mc_log >/dev/null 2>&1; then mc_log "$*"
  elif command -v log >/dev/null 2>&1; then log "$*"; else echo "merge-record: $*" >&2; fi
  return 0
}
# _mr_log_daily <what> <text> — one line a day when the attempts file is there.
_mr_log_daily() {
  local m
  m="mrmode $1 $(date -u +%F)"
  if command -v mc_attempt_has >/dev/null 2>&1; then mc_attempt_has "$m" && return 0; mc_attempt_put "$m"; fi
  _mr_log "$2"
}

mr_mode() {
  local slug="${1:-}" k v="" rc=2 src root
  [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo off; return 0; }
  k="merge_record.mode.$(printf '%s' "$slug" | tr 'A-Z/' 'a-z.')"
  for src in "$k" merge_record.mode; do
    [ "${#src}" -le 64 ] || continue   # the longest key the settings route takes
    rc=1; command -v setting_get >/dev/null 2>&1 && { rc=0; v=$(setting_get "$src") || rc=$?; }
    [ "$rc" = 2 ] || break
  done
  [ "$rc" = 2 ] && { echo off; return 0; }
  if [ "$rc" != 0 ]; then
    root=$(_mr_root)
    v=$(jq -r --arg k "$k" '(.values // {}) as $v | (.seeded // {}) as $s | $v[$k] // $s[$k] // $v["merge_record.mode"] // ""' "$root/state/settings-cache.json" 2>/dev/null)
    v=$(printf '%s' "$v" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    _mr_log_daily "unread-$slug" "$slug merge record: the mode row can not be read; the last copy says '${v:-nothing}'"
    if [ "$v" = enforce ]; then echo hold; else echo off; fi
    return 0
  fi
  v=$(printf '%s' "$v" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
  case "$v" in
    off|shadow|enforce) echo "$v" ;;
    *) _mr_log_daily "bad-$slug" "$slug merge record: $src reads '${v:0:40}', not off, shadow or enforce; off"; echo off ;;
  esac
  return 0
}

# The fallbacks of the settings rows merge_record.<name>, seeded by
# worker/jobs/schema.d/202612291500-bh-11926-merge-record-knobs.sql: value min max.
mr_knob() {
  local d lo hi v
  case "${1:-}" in
    proof_tries_max) d=3 lo=1 hi=9 ;;
    settle_batch) d=20 lo=1 hi=200 ;;
    settle_every_s) d=1800 lo=60 hi=86400 ;;
    settle_max_h) d=24 lo=1 hi=720 ;;
    shadow_days) d=7 lo=1 hi=90 ;;
    proof_file_timeout_s) d=600 lo=10 hi=3600 ;;
    proof_timeout_s) d=3600 lo=60 hi=3600 ;;
    *) return 1 ;;
  esac
  v=$(command -v setting_get >/dev/null 2>&1 && setting_get "merge_record.$1" 2>/dev/null | tr -d '[:space:]')
  [[ "$v" =~ ^[0-9]{1,6}$ ]] && [ "$((10#$v))" -ge "$lo" ] && [ "$((10#$v))" -le "$hi" ] || v=$d
  printf '%s\n' "$((10#$v))"
}

# _mr_uri <text> — percent-encoded for a query.
_mr_uri() { jq -rn --arg v "$1" '$v | @uri'; }
# _mr_save <file> <command...> — the output as <file>, only when the read worked.
_mr_save() {
  local f="$1"; shift
  if JOBS_ALERT=0 "$@" > "$f.part" 2>/dev/null; then mv -f "$f.part" "$f"; else rm -f "$f.part"; fi
}
_mr_ledger() { _mr_save "$1" _jobs_req GET "/api/ledger?kind=$2&key=$(_mr_uri "$3")"; }

_mr_read_verdict() { # <dir> <repo> <pr> <head> — and the findings row of a machine BLOCK
  local line w s i at
  line=$(vd_standing "$2" "$3" "$4" 2>/dev/null) || return 0
  IFS=$'\t' read -r w s i at _ <<<"$line"
  jq -nc --arg h "$4" --arg w "$w" --arg s "$s" --arg i "$i" --arg t "$at" '{head:$h, verdict:$w, source:$s, id:$i, created_at:$t}' > "$1/verdict.json"
  [ "$w" = BLOCK ] && [ "$s" != human ] && _mr_ledger "$1/findings.json" merge_gate "$2@$4:findings"
  return 0
}
_mr_read_specialists() { # <dir> <repo> <pr> <head> <project|""> — what the specialist lenses of this head owe
  local f="$1/specialists.json"
  _mr_save "$f.raw" _jobs_req GET "/api/review-plan/ready?repo=$(_mr_uri "$2")&head=$4&pr=$3${5:+&project=$(_mr_uri "$5")}"
  [ -s "$f.raw" ] && jq -c --arg h "$4" 'select((.mode | IN("off", "shadow", "enforce")) and (.owed | type) == "array") | . + {head:$h}' "$f.raw" > "$f.part" 2>/dev/null \
    && [ -s "$f.part" ] && mv -f "$f.part" "$f"
  rm -f "$f.raw" "$f.part"
}
_mr_read_required() { # <dir> <repo> — the check names that Mergify asks for
  local n
  n=$(ae_mergify_admit_checks "$2" 2>/dev/null) || return 0
  command -v qsc_list >/dev/null 2>&1 && n=$(grep -vxF -f <(qsc_list) <<<"$n")
  printf '%s\n' "$n" > "$1/required.txt"
}
_mr_read_compare() { # <dir> <repo> <base sha or branch> <head> — a base that holds the head tells nothing
  GH_REASON=record-miss:merge-record _mr_save "$1/compare.raw" gh_rest GET "repos/$2/compare/$3...$4"
  [ -s "$1/compare.raw" ] && jq -c --arg h "$4" 'select((.files | type) == "array" and .merge_base_commit.sha != $h) | {base:.merge_base_commit.sha, head:$h,
    truncated:((.files | length) >= 300), files:[.files[] | {filename}]}' "$1/compare.raw" > "$1/compare.part" 2>/dev/null \
    && [ -s "$1/compare.part" ] && mv -f "$1/compare.part" "$1/compare.json"
  rm -f "$1/compare.raw" "$1/compare.part"
}

mr_collect() {
  local d="$1" repo="$2" pr="$3" head="$4" live="$5" chk="${6:-}" mb="${7:-}" root prev project pids=() p
  root=$(_mr_root); mkdir -p "$d" || return 0
  # fleet.conf: column 1 is the project; column 3 is the production URL, `-` = no web app, so no preview.
  read -r project prev < <(awk -v r="$repo" '$1 !~ /^#/ && $2 == r {print $1, ($3 == "-" ? "false" : "true"); exit}' "${FLEET_CONF:-$root/fleet.conf}" 2>/dev/null)
  jq -nc --arg r "$repo" --argjson n "$pr" --arg h "$head" --arg l "$live" --argjson p "${prev:-null}" --arg b "$mb" \
    '{repo:$r, pr:$n, head:$h, live:$l, previews:$p} + (if $b == "" then {} else {base:$b} end)' > "$d/meta.json"
  _mr_read_verdict "$d" "$repo" "$pr" "$head" & pids+=($!)
  _mr_save "$d/risk.json" _jobs_req GET "/api/risk-tiers?repo=$(_mr_uri "$repo")&pr=$pr&limit=50" & pids+=($!)
  _mr_ledger "$d/ironlaw.json" mc-merge-verdict "$repo#$pr" & pids+=($!)
  _mr_ledger "$d/qa.json" merge_gate "$repo@$head:preview-qa" & pids+=($!)
  [ -z "$chk" ] || { _mr_save "$d/check.json" _jobs_req GET "/api/checks/$chk" & pids+=($!); }
  _mr_read_specialists "$d" "$repo" "$pr" "$head" "$project" & pids+=($!)
  _mr_read_required "$d" "$repo" & pids+=($!)
  GH_REASON=record-miss:merge-record _mr_save "$d/checkruns.json" gh_rest GET "repos/$repo/commits/$head/check-runs?per_page=100" & pids+=($!)
  GH_REASON=record-miss:merge-record _mr_save "$d/status.json" gh_rest GET "repos/$repo/commits/$head/status" & pids+=($!)
  GH_REASON=record-miss:merge-record _mr_save "$d/pull.json" gh_rest GET "repos/$repo/pulls/$pr" & pids+=($!)
  _mr_read_compare "$d" "$repo" "${mb:-${MR_PBASE:-main}}" "$head" & pids+=($!)
  # Explicit pids: a bare wait would also wait for children of the caller.
  for p in "${pids[@]}"; do wait "$p" 2>/dev/null; done
  return 0
}

_MR_DECIDE='def decide: {decision: (if length > 0 and all(.[]; .result == "pass") then "merge" else "no-merge" end),
  blockers: map(select(.result != "pass") | .id)};'
# shellcheck disable=SC2016 # jq variables
_MR_JQ='
def j: try fromjson catch null;
def g($r; $rule; $ev; $at): {result: $r, rule: ($rule | tostring | gsub("[\n\t]"; " ") | .[0:240]), ev: $ev, at: ($at // "")};
def cnr($rule; $ev): g("could-not-run"; $rule; $ev; "");
def row($k): (.ledger? // null) | if type == "object" and .key == $k then . else null end;
def detail: ((.detail // "") | j) | if type == "object" then . else {} end;
($meta | j) as $m | $m.repo as $repo | $m.pr as $pr | $m.head as $h
| ($compare | j | if type == "object" and .head == $h then . else null end) as $cmp
| ($pull | j | if type == "object" and .head.sha == $h then . else null end) as $pl
| "https://github.com/\($repo)" as $gh

# The proof line of the check that ran this head: the last line, with this head
# and this merge base, and with the exit code that belongs to its word.
| ($check | j) as $ck | (if $ck == null then "checks: none" else "check:\($ck.check_id)" end) as $ckev
| (if ($ck | type) == "object" and $ck.sha == $h and $ck.ref == $h and ($ck.status == "ok" or $ck.status == "failed")
   then (($ck.log_tail // "") | split("\n") | map(select(test("\\S"))) | last // "")
     | if startswith("MERGE_PROOF ") then .[12:] | j else null end
     | if type == "object" and .head == $h and .base != null and .base == ($m.base // $cmp.base)
          and ({"proven":0,"n/a":0,"fail":1,"could-not-run":3}[.proof // ""] == $ck.rc) then . else null end
   else null end) as $pf
| (if $ck == null then "no test-proof run for this head" elif ($ck.status == "queued" or $ck.status == "running") then "the test-proof run is \($ck.status)"
   elif $pf == null then "the test-proof run gave no result for this head and base (status \($ck.status), rc \($ck.rc))" else "" end) as $nopf

| ($risk | j | (.rows? // []) | to_entries | map(select(.value.head_sha == $h)) | sort_by([.value.created_at // "", -.key]) | last | .value // null) as $rt
| ($verdict | j | if type == "object" and .head == $h then . else null end) as $v

| ($specialists | j | if type == "object" and .head == $h and (.mode | IN("off", "shadow", "enforce")) and (.owed | type) == "array" then . else null end) as $sp

# The findings row of this head under a BLOCK that is not from a person, or null.
| def block_findings: if $v.verdict != "BLOCK" or $v.source == "human" then null
      else ($findings | j | row("\($repo)@\($h):findings")) as $f | ($f // {} | detail)
        | if .verdict == "BLOCK" and (.count | type) == "number" and (.stopping | type) == "number" and .count >= 1 then . else null end end;
  def first_finding: "\(.first[0].class // "?") \(.first[0].loc // "")";
  def gate_verdict: "verdict:\($v.id)" as $ev
    | if $v == null then cnr("no standing verdict on this head"; "\($gh)/pull/\($pr)")
      elif $v.verdict == "MERGE" or $v.verdict == "MERGE-WITH-NOTES" then g("pass"; "\($v.verdict) by \($v.source)"; $ev; $v.created_at)
      elif $v.verdict != "BLOCK" then cnr("the verdict word is \($v.verdict)"; $ev)
      elif $v.source == "human" then g("fail"; "a person blocked this head"; $ev; $v.created_at)
      else block_findings as $d
        | if $d == null then cnr("a \($v.source) BLOCK with no findings row"; $ev)
          elif $d.stopping > 0 then g("fail"; "\($d.stopping) of \($d.count) finding(s) stop: \($d | first_finding)"; $ev; $v.created_at)
          else g("pass"; "a \($v.source) BLOCK with no proven critical or high finding (\($d.count) finding(s))"; $ev; $v.created_at) end end;
  def gate_risk: "risk-tiers:\($repo)#\($pr)" as $ev
    | if $rt == null then cnr("no risk tier for this head"; $ev)
      elif ($rt.tier | IN("low", "medium", "high")) then g("pass"; "tier \($rt.tier)"; $ev; $rt.created_at)
      else cnr("the tier is \($rt.tier)"; $ev) end;
  def gate_ci: "\($gh)/commit/\($h)/checks" as $ev | ($checkruns | j) as $c | ($required | split("\n") | map(select(test("\\S")))) as $names
    | if ($c.check_runs? | type) != "array" or ($c.total_count // 0) > ($c.check_runs | length) then cnr("the check runs were not read whole"; $ev)
      elif $names == [] then cnr("the required check names were not read"; $ev)
      else ($names | map(. as $n | ([$c.check_runs[] | select(.name == $n and .head_sha == $h)] | sort_by(.started_at // "") | last) as $r
             | {n: $n, at: ($r.completed_at // ""), w: (if $r == null then "absent" else ($r | crs_status) + "/" + ($r.conclusion // "none") end)})) as $w
        | ($w | map(select(.w | IN("completed/failure", "completed/timed_out", "completed/startup_failure", "completed/action_required")))) as $red
        | ($w | map(select(.w != "completed/success"))) as $open
        | if $red != [] then g("fail"; ($red | map("\(.n): \(.w)") | join(", ")); $ev; ($red | map(.at) | max))
          elif $open != [] then cnr(($open | map("\(.n): \(.w)") | join(", ")); $ev)
          else g("pass"; "\($w | length) required check(s) green"; $ev; ($w | map(.at) | max)) end end;
  def gate_prequeue: ($status | j | if .sha? == $h then [.statuses[]? | select(.context == "prequeue-verdict")][0] else null end) as $s
    | ($s.target_url // "\($gh)/commit/\($h)") as $ev | ($s.description // "") as $d | ($s.updated_at // $s.created_at) as $at
    | if $s == null then cnr("no prequeue-verdict status on this head"; $ev)
      elif $s.state == "failure" or $s.state == "error" then g("fail"; "red: \($d)"; $ev; $at)
      elif $s.state != "success" then cnr("the status is \($s.state)"; $ev)
      elif $d | test("^(green|no-selection) on main [0-9a-f]|^red only on quarantined suites \\(") then g("pass"; $d; $ev; $at)
      elif $d | test("^(gate off$|no pre-queue workflow$|skipped \\()") then g("pass"; "n/a: \($d)"; $ev; $at)
      else cnr("success, but no finished run: \(if $d == "" then "no text" else $d end)"; $ev) end;
  def gate_iron_law: "ledger:mc-merge-verdict/\($repo)#\($pr)" as $ev | ($ironlaw | j | row("\($repo)#\($pr)")) as $r
    | if $r == null or (($r.detail // "") | startswith($h + " ") | not) then cnr("no scan of this head"; $ev)
      elif $r.status == "clear" then g("pass"; "the scan is clean"; $ev; $r.updated_at)
      elif $r.status == "hold" and ($r.detail | contains("iron-law:")) then g("fail"; $r.detail[41:]; $ev; $r.updated_at)
      else cnr("the scan did not finish: \($r.detail[41:])"; $ev) end;
  def gate_test_proof: if $pf == null then cnr($nopf; $ckev)
      elif $pf.proof == "proven" then g("pass"; $pf.why; $ckev; $ck.finished_at)
      elif $pf.proof == "n/a" then g("pass"; "n/a: \($pf.why)"; $ckev; $ck.finished_at)
      elif $pf.proof == "fail" then g("fail"; (if ($pf.noassert | length) > 0 then "a new test has no assertion: \($pf.noassert | join(", "))" else $pf.why end); $ckev; $ck.finished_at)
      else cnr($pf.why; $ckev) end;
  def gate_weakened_tests: if $pf == null then cnr($nopf; $ckev)
      elif ($pf.weakened | type) != "array" then cnr("no scan in the proof line"; $ckev)
      elif $pf.weakened == [] then (if $pf.proof == "could-not-run" then cnr($pf.why; $ckev) else g("pass"; "none found"; $ckev; $ck.finished_at) end)
      else ($pf.weakened | join(", ")) as $w
        | if $pf.commit_reason == true then g("pass"; "TEST-CHANGE: in a commit, for \($w)"; $ckev; $ck.finished_at)
          elif $pl == null then cnr("the PR body was not read, for \($w)"; $ckev)
          elif ($pl.body // "") | test("(^|\n)[ \t>*-]*TEST-CHANGE:[ \t]*[^ \t\r\n]") then g("pass"; "TEST-CHANGE: in the PR body, for \($w)"; $ckev; $ck.finished_at)
          else g("fail"; "no TEST-CHANGE: reason for \($w)"; $ckev; $ck.finished_at) end end;
  def gate_preview_qa: "\($gh)/pull/\($pr)/files" as $files | ($qa | j | row("\($repo)@\($h):preview-qa")) as $q
    | "ledger:merge_gate/\($repo)@\($h):preview-qa" as $ev | (($q // {} | detail).why // $q.status) as $why
    | if $q.status == "pass" then g("pass"; $why; $ev; $q.updated_at)
      elif $q.status == "n/a" then g("pass"; "n/a: no UI file changed"; $ev; $q.updated_at)
      elif $q.status == "fail" then g("fail"; $why; $ev; $q.updated_at)
      elif $m.previews == false then g("pass"; "n/a: the project has no previews"; $files; "")
      elif $q != null then cnr($why; $ev)
      elif $cmp == null then cnr("the changed files were not read"; $files)
      elif any($cmp.files[].filename; test("\\.(tsx|jsx|css)$|(^|/)app/|(^|/)components/|(^|/)pages/"; "i")) then cnr("a UI file changed and no preview QA is recorded"; $files)
      elif $cmp.truncated then cnr("the changed files were not read whole"; $files)
      else g("pass"; "n/a: no UI file changed"; $files; "") end;
  # High risk adds the specialist reviews (#8811), never a person. The rule of rs_ready
  # (bin/lib/review-ready.sh), and: a high head needs a lens that the high tier planned.
  def gate_specialists: "review-plan:\($repo)#\($pr)@\($h)" as $ev
    | if $sp == null then cnr("the review plan was not read"; $ev)
      elif $sp.mode != "enforce" then g("pass"; "n/a: review.specialists_mode is \($sp.mode)\(if ($sp.why // "") == "" then "" else "; owed: \($sp.why)" end)"; $ev; $sp.at)
      elif $v.source == "human" and ($v.verdict | IN("MERGE", "MERGE-WITH-NOTES")) then g("pass"; "a person\u0027s \($v.verdict) stands"; $ev; $v.created_at)
      else ($sp.owed | map(select(type == "object" and .why == "\(.lens) BLOCK") | .lens)) as $blocks
        | ($blocks | join(", ")) as $names | block_findings as $d
        | (if ($sp.lenses | type) == "array" then $sp.lenses else null end) as $lenses
        | if $blocks != [] and $d != null and $d.stopping > 0 then g("fail"; "\($names) BLOCK: \($d | first_finding)"; $ev; $sp.at)
          elif ($sp.owed | length) > ($blocks | length) then cnr($sp.why // "a specialist review is owed"; $ev)
          elif $blocks != [] and $d == null then cnr("the BLOCK of \($names) is not in the findings of the standing verdict"; $ev)
          elif $rt.tier == "high" and (any($lenses[]?; .vendor_required == 1) | not) then cnr("no specialist is planned for this high-risk head"; $ev)
          elif $blocks != [] then g("pass"; "\($names) BLOCK with no proven critical or high finding"; $ev; $sp.at)
          elif $lenses == null then g("pass"; "nothing is owed; the answer does not name the lenses"; $ev; $sp.at)
          elif $lenses == [] then g("pass"; "n/a: no trigger matched"; $ev; $sp.at)
          else g("pass"; "each planned lens stands: \($lenses | map(.lens) | join(", "))"; $ev; $sp.at) end end;
  def gate($id): if $id == "verdict" then gate_verdict elif $id == "risk" then gate_risk elif $id == "ci" then gate_ci
      elif $id == "prequeue" then gate_prequeue elif $id == "iron-law" then gate_iron_law elif $id == "test-proof" then gate_test_proof
      elif $id == "weakened-tests" then gate_weakened_tests elif $id == "preview-qa" then gate_preview_qa
      elif $id == "specialists" then gate_specialists
      else cnr("no reader for this gate"; "catalog/merge-gates.tsv") end;
  ($gates | split("\n") | map(split("\t") | select(.[0] == "gate" and (.[1] // "") != "") | .[1])) as $ids
| select($ids != [] and ($h // "" | test("^[0-9a-f]{40}$")) and ($repo // "" | contains("/")) and ($pr | type) == "number")
| ($ids | map(. as $id | {id: $id} + gate($id))) as $gs
| {v: 1, repo: $repo, pr: $pr, head: $h, base: ($m.base // $cmp.base), live: $m.live,
   risk: {level: ($rt.tier // "unknown"), rule: ((($rt.reasons // "no risk tier for this head") | tostring | .[0:240])
     + (if $rt.tier == "high" then "; specialists: \($sp.mode // "not read")" else "" end))},
   gates: $gs, verdict: {word: ($v.verdict // "none"), source: ($v.source // "none"), id: (($v.id // "none") | tostring)}} + ($gs | decide)'

mr_decide() { jq -c "$_MR_DECIDE"' if type == "array" then decide else {decision: "no-merge", blockers: []} end'; }

mr_build() {
  local d="$1" n f a=() cat out
  cat="${MR_GATES:-$(_mr_root)/catalog/merge-gates.tsv}"
  for n in meta verdict findings risk checkruns status ironlaw check compare pull qa specialists; do
    f="$d/$n.json"; [ -r "$f" ] || f=/dev/null
    a+=(--rawfile "$n" "$f")
  done
  f="$d/required.txt"; [ -r "$f" ] || f=/dev/null
  [ -r "$cat" ] || cat=/dev/null
  out=$(jq -ncS "${a[@]}" --rawfile required "$f" --rawfile gates "$cat" "${CRS_JQ_DEFS:-def crs_status: \"\";} $_MR_DECIDE $_MR_JQ") || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

mr_status() {
  jq -r --arg final "$2" '(.gates | map(.result)) as $r
    | if ($r | index("could-not-run")) and ($r | index("fail") | not) and $final != "1" then "pending"
      elif .decision == "merge" then (if .live == "merge" then "agree-merge" else "diff-merge" end)
      else (if .live == "merge" then "diff-no-merge" else "agree-hold" end) end' "$1"
}

mr_put() {
  local body key
  key=$(jq -r '"\(.repo)#\(.pr)@\(.head)"' "$1") && body=$(jq -cS . "$1") && [ -n "$2" ] || return 1
  if [ "$(printf '%s' "$body" | wc -c)" -gt "$MR_DETAIL_MAX" ]; then
    body=$(jq -cS '.gates |= map(if .result == "pass" then del(.rule) else . end)' "$1")
    if [ "$(printf '%s' "$body" | wc -c)" -gt "$MR_DETAIL_MAX" ]; then
      _mr_log "$key MERGE_RECORD_TOO_LONG: over $MR_DETAIL_MAX bytes without the rules of the passed gates; not written"; return 1
    fi
  fi
  command -v job_ledger_put >/dev/null 2>&1 && JOBS_ALERT=0 job_ledger_put merge_record "$key" "$2" "$body"
}

mr_proof_command() {
  printf 'git worktree add -q --detach /tmp/tp %s && bash /tmp/tp/bin/test-proof.sh --base %s --head %s --file-timeout %s --try %s' \
    "$1" "$1" "$2" "$(mr_knob proof_file_timeout_s)" "$3"
}

mr_proof_send() {
  local body out
  [[ "$2" =~ ^[0-9a-f]{40}$ && "$3" =~ ^[0-9a-f]{40}$ ]] || return 1
  body=$(jq -nc --arg p "$1" --arg r "$3" --arg c "$(mr_proof_command "$2" "$3" "$4")" --argjson t "$(mr_knob proof_timeout_s)" \
    '{project:$p, ref:$r, command:$c, timeout_s:$t, actor:"merge-record"}') || return 1
  out=$(JOBS_ALERT=0 _jobs_req POST /api/checks "$body" 2>/dev/null) || return 1
  jq -er '.check_id // empty' <<<"$out" 2>/dev/null
}

mr_qa_record() {
  local repo="$1" head="$2" ui="$3" rc="$4" md="$5" st why
  [[ "$head" =~ ^[0-9a-f]{40}$ && "$repo" == */* ]] || return 0
  why=$(grep -E 'QA: (PASS|FAIL)' "$md" 2>/dev/null | tail -n 1)
  if [ "$ui" != 1 ]; then st=n/a; why="no UI file changed"
  elif [ "$rc" != 0 ]; then st=could-not-run; why=$(tail -n 1 "$md" 2>/dev/null)
  elif tail -n 1 "$md" 2>/dev/null | grep 'QA: PASS' >/dev/null; then st=pass
  elif [ -n "$why" ]; then st=fail
  else st=could-not-run; why="the QA session gave no verdict"; fi
  command -v job_ledger_put >/dev/null 2>&1 \
    && JOBS_ALERT=0 job_ledger_put merge_gate "$repo@$head:preview-qa" "$st" "$(jq -nc --arg w "${why:0:240}" '{v:1, why:$w}')" \
    || _mr_log "$repo@${head:0:12}: the preview-qa row was not written"
  return 0
}
