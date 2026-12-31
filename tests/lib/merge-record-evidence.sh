#!/bin/bash
# shellcheck shell=bash
# tests/lib/merge-record-evidence.sh — BH-11926: evidence for the merge record
# suites. Sourced after tests/lib/scratch.sh; needs $T and jq.
#
# mre_green <dir> <repo> <pr> <head>   an evidence directory (the files
#   mr_collect writes) with every gate at pass, bound to <head>.
# mre_ledger <key> <status> <detail>   one GET /api/ledger answer.
# mre_check <head> <proof> <rc> [extra jq] [last line]   one GET /api/checks/:id
#   answer with a MERGE_PROOF line.
# mre_store <dir>   (MRE_KEEP=1 keeps its list of calls) a file-backed fake of the jobs worker and of GitHub, as
#   functions in this shell: _jobs_req, job_ledger_put, setting_get, vd_standing,
#   gh_rest, ae_mergify_admit_checks. A path it does not know is an error. Files:
#     settings/<key>   ledger/<kind>/<key with / as _>   checks/<id>
#     specialists.json (GET /api/review-plan/ready; absent = 404)
#     risk.json  verdict.tsv  gh/{pull,checkruns,status,compare}.json
#     attempts (the pr_attempts rows)  required.txt  calls (one line per request)  down (every request fails)
MRE_AT=2026-12-27T12:00:00Z

mre_ledger() { jq -nc --arg k "$1" --arg s "$2" --arg d "$3" --arg t "$MRE_AT" '{ledger:{key:$k,status:$s,detail:$d,created_at:$t,updated_at:$t}}'; }

mre_proof() { # <head> <proof> [jq]
  jq -nc --arg h "$1" --arg p "$2" '{head:$h, base:("b"*40), proof:$p, why:"fixture", files:[], weakened:[], noassert:[], commit_reason:false}' | jq -c "${3:-.}"
}
mre_check() {
  local l="${5-}"
  [ -n "$l" ] || l="MERGE_PROOF $(mre_proof "$1" "$2" "${4:-.}")"
  jq -nc --arg h "$1" --argjson rc "$3" --arg l "$l" --arg t "$MRE_AT" \
    '{check_id:77, project:"cromford", ref:$h, sha:$h, status:(if $rc==0 then "ok" else "failed" end), rc:$rc, started_at:$t, finished_at:$t, log_tail:("some output\n"+$l+"\n"), detail:null, attempts:0}'
}

mre_green() {
  local d="$1" r="$2" n="$3" h="$4"
  mkdir -p "$d"
  jq -nc --arg r "$r" --argjson n "$n" --arg h "$h" '{repo:$r, pr:$n, head:$h, live:"merge", previews:true}' > "$d/meta.json"
  jq -nc --arg h "$h" --arg t "$MRE_AT" '{head:$h, verdict:"MERGE", source:"lead", id:"lv-9", created_at:$t}' > "$d/verdict.json"
  jq -nc --arg h "$h" --arg t "$MRE_AT" '{rows:[{head_sha:$h, tier:"medium", reasons:"rule 4", created_at:$t}]}' > "$d/risk.json"
  printf 'lint\nshards\n' > "$d/required.txt"
  jq -nc --arg h "$h" --arg t "$MRE_AT" '{total_count:2, check_runs:[("lint","shards")|{name:., head_sha:$h, status:"completed", conclusion:"success", started_at:$t, completed_at:$t}]}' > "$d/checkruns.json"
  jq -nc --arg h "$h" --arg t "$MRE_AT" '{sha:$h, statuses:[{context:"prequeue-verdict", state:"success", description:"green on main 111122223333", target_url:"https://example.com/run/1", updated_at:$t}]}' > "$d/status.json"
  mre_ledger "$r#$n" clear "$h iron-law scan clean" > "$d/ironlaw.json"
  mre_check "$h" proven 0 > "$d/check.json"
  jq -nc --arg h "$h" '{base:("b"*40), head:$h, truncated:false, files:[{filename:"console-ui/src/app/x.tsx"},{filename:"bin/a.sh"}], messages:["a change"]}' > "$d/compare.json"
  jq -nc --arg h "$h" '{head:{sha:$h}, body:"What and why."}' > "$d/pull.json"
  mre_ledger "$r@$h:preview-qa" pass "{\"v\":1,\"why\":\"QA: PASS\"}" > "$d/qa.json"
  jq -nc --arg h "$h" --arg t "$MRE_AT" '{mode:"enforce", ready:true, why:"", owed:[], lenses:[{lens:"access", vendor_required:1}], at:$t, head:$h}' > "$d/specialists.json"
  rm -f "$d/findings.json"
}

_mre_f() { printf '%s' "${1//\//_}"; }
mre_store() {
  MRE="$1"; mkdir -p "$MRE/settings" "$MRE/ledger/merge_record" "$MRE/checks" "$MRE/gh"; [ -n "${MRE_KEEP:-}" ] || : > "$MRE/calls"
  _jobs_req() {
    local m="$1" p="$2" b="${3:-}" k v f id
    printf '%s %s %s\n' "$m" "$p" "$b" >> "$MRE/calls"
    JOBS_HTTP=000; [ -e "$MRE/down" ] && return 1
    JOBS_HTTP=200
    case "$m $p" in
      "GET /api/ledger?"*"&key="*)
        k=${p#*kind=}; k=${k%%&*}; v=${p#*&key=}; v=$(jq -rn --arg v "$v" '$v|gsub("%2F";"/")|gsub("%23";"#")|gsub("%40";"@")|gsub("%3A";":")')
        f="$MRE/ledger/$k/$(_mre_f "$v")"; [ -s "$f" ] || { JOBS_HTTP=404; return 2; }; cat "$f" ;;
      "GET /api/ledger?"*)
        k=${p#*kind=}; k=${k%%&*}; v=""; case "$p" in *status=*) v=${p#*status=}; v=${v%%&*} ;; esac
        [[ "$p" == *"before="* ]] && { echo '{"ledgers":[]}'; return 0; }
        find "$MRE/ledger/$k" -type f -exec cat {} + 2>/dev/null | jq -sc --arg s "$v" '{ledgers:[.[].ledger|select($s=="" or .status==$s)]|sort_by(.updated_at,.key)|reverse}' ;;
      "PUT /api/ledger")
        [ -e "$MRE/putfail" ] && { JOBS_HTTP=500; return 1; }
        k=$(jq -r .kind <<<"$b"); v=$(jq -r .key <<<"$b"); mkdir -p "$MRE/ledger/$k"; f="$MRE/ledger/$k/$(_mre_f "$v")"
        jq -c --arg t "${MRE_T:-$MRE_AT}" --arg c "$(jq -r '.ledger.created_at // empty' "$f" 2>/dev/null)" \
          '{ledger:{key, status, detail:((.detail // "")[0:4000]), created_at:(if $c=="" then $t else $c end), updated_at:$t}}' <<<"$b" > "$f.n" && mv "$f.n" "$f"; echo '{"ok":true}' ;;
      "GET /api/checks/"*) f="$MRE/checks/${p##*/}"; [ -s "$f" ] || { JOBS_HTTP=404; return 2; }; cat "$f" ;;
      "POST /api/checks")
        [ -e "$MRE/checkfail" ] && { JOBS_HTTP=500; return 1; }
        printf '%s\n' "$b" >> "$MRE/posts"; id=$(jq -rs 'map(.command)|unique|length' "$MRE/posts")
        id=$((100 + id)); [ -e "$MRE/checks/$id" ] || jq -c --argjson i "$id" '{check_id:$i, project, ref, sha:null, status:"queued", rc:null, log_tail:null}' <<<"$b" > "$MRE/checks/$id"
        printf '{"check_id":%s,"status":"queued","deduped":false}' "$id" ;;
      "GET /api/risk-tiers?"*) cat "$MRE/risk.json" 2>/dev/null || echo '{"rows":[]}' ;;
      "GET /api/review-plan/ready?"*) [ -s "$MRE/specialists.json" ] || { JOBS_HTTP=404; return 2; }; cat "$MRE/specialists.json" ;;
      # pr_attempts, as worker/jobs/src/routes/pr-state.js: `sha` is cut at 64.
      "PUT /api/pr-attempts") jq -r '[.repo, .number, .kind, .sha[0:64]] | @tsv' <<<"$b" > "$MRE/att.n"
        grep -qxF -f "$MRE/att.n" "$MRE/attempts" 2>/dev/null || cat "$MRE/att.n" >> "$MRE/attempts"; echo '{"recorded":true}' ;;
      "GET /api/pr-attempts?"*)
        v=$(jq -Rrn --arg q "${p#*\?}" '$q | split("&") | map(split("=") | {key: .[0], value: (.[1] | gsub("%2F";"/") | gsub("%20";" ") | gsub("%23";"#"))}) | from_entries | tojson')
        f=$(jq -Rsc --argjson q "$v" 'split("\n") | map(select(. != "") | split("\t") | {repo: .[0], number: .[1], kind: .[2], sha: .[3]}
          | select(.repo == $q.repo and .number == $q.number and ($q.kind == null or .kind == $q.kind) and ($q.sha == null or .sha == $q.sha))) | reverse' < <(cat "$MRE/attempts" 2>/dev/null))
        if [[ "$p" == *"&sha="* ]] && [ "$f" = "[]" ]; then JOBS_HTTP=404; return 2; fi
        jq -c '{attempts: ., count: length, attempt: .[0]}' <<<"$f" ;;
      *) JOBS_HTTP=404; echo "mre_store: unknown $m $p" >> "$MRE/unknown"; return 2 ;;
    esac
  }
  job_ledger_put() { _jobs_req PUT /api/ledger "$(jq -nc --arg k "$1" --arg v "$2" --arg s "$3" --arg d "${4:-}" '{kind:$k,key:$v,status:$s,detail:$d}')" >/dev/null; }
  setting_get() { [ -e "$MRE/down" ] || [ -e "$MRE/settings-down" ] && return 1; [ -s "$MRE/settings/$1" ] || return 2; cat "$MRE/settings/$1"; }
  setting_set() { printf '%s' "$2" > "$MRE/settings/$1"; }
  vd_standing() { [ -e "$MRE/down" ] && return 2; [ -s "$MRE/verdict.tsv" ] || return 1; cat "$MRE/verdict.tsv"; }
  ae_mergify_admit_checks() { cat "$MRE/required.txt" 2>/dev/null; }
  gh_rest() {
    printf 'GH %s %s\n' "$1" "$2" >> "$MRE/calls"; [ -e "$MRE/gh-down" ] && return 1
    case "$1 $2" in
      "GET repos/"*/check-runs*) cat "$MRE/gh/checkruns.json" ;;
      "GET repos/"*/commits/*/status*) cat "$MRE/gh/status.json" ;;
      "GET repos/"*/compare/*) cat "$MRE/gh/compare.json" ;;
      "GET repos/"*/pulls/*) cat "$MRE/gh/pull.json" ;;
      *) echo "mre_store: unknown gh $1 $2" >> "$MRE/unknown"; return 1 ;;
    esac
  }
}

# mre_store_green <repo> <pr> <head> — fills the store so that a collect of
# <head> has every gate at pass. The check is id 101 (the first POST's id).
mre_store_green() {
  local g="$MRE/green"; mre_green "$g" "$1" "$2" "$3"
  printf 'MERGE\tlead\tlv-9\t%s\t-\t-\n' "$MRE_AT" > "$MRE/verdict.tsv"
  jq -c 'del(.head)' "$g/specialists.json" > "$MRE/specialists.json"
  cp "$g/risk.json" "$MRE/risk.json"; cp "$g/required.txt" "$MRE/required.txt"
  cp "$g/checkruns.json" "$g/status.json" "$g/pull.json" "$MRE/gh/"
  jq -c '{merge_base_commit:{sha:.base}, total_commits:1, commits:[{sha:.head, commit:{message:.messages[0]}}], files}' "$g/compare.json" > "$MRE/gh/compare.json"
  mkdir -p "$MRE/ledger/mc-merge-verdict" "$MRE/ledger/merge_gate"
  cp "$g/ironlaw.json" "$MRE/ledger/mc-merge-verdict/$(_mre_f "$1#$2")"
  cp "$g/qa.json" "$MRE/ledger/merge_gate/$(_mre_f "$1@$3:preview-qa")"
  mre_check "$3" proven 0 | jq -c '.check_id=101' > "$MRE/checks/101"
}
