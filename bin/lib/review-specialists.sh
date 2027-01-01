#!/bin/bash
# shellcheck shell=bash
# bin/lib/review-specialists.sh — BH-11928: the review router. For one PR head it
# picks the specialist lenses from the trigger rows in `settings`, with no model
# call, and stores the plan in review_plan (POST /api/review-plan,
# worker/jobs/src/routes/review-plan.js). Sourced; run only for `replay` (rs_replay).
#
#   rs_plan <owner/repo> <pr> <head> <project>
#       Reads the context (mode, rules, risk tier, author: one worker read), the
#       compare (lgc_compare) and the ticket the PR names, matches the rules and
#       posts the plan. A repeat is safe: the worker keeps a running or done lens.
#       Sets RS_MODE, RS_ROWS (the head's stored rows, JSON; [] when none) and
#       RS_TICKET (the ticket text, empty when it was not read).
#       rc 0  the plan is stored, or the mode is off (then nothing else is read)
#       rc 1  the head has no finished plan: the context was not read or the post
#             failed (no row), or the ticket was not read and only its text can
#             decide a lens (a `failed` router row). One log line says which.
#       A compare that failed or is not whole is not an error: every enabled lens
#       with no matching rule is planned with the reason `diff not read whole`.
#   rs_planned <owner/repo> <pr> <head>
#       rc 0 when the head has a done router row and no superseded lens.
#   rs_match <context file> <dir> <whole 0|1>
#       The matcher, with no network. <dir> holds paths, lines (each added or
#       removed line with its sign), line-paths (the file of each line) and
#       ticket; ticket-unread exists when the ticket was not read. Prints
#       {lenses:[{lens,trigger_rule,reason}], notes:[..], unread:[lens..]}. rc 1
#       and no output when the rules cannot be read.
#   rs_vendor <runner> <model>
#       The company whose model answers: the model's family first, then the
#       runner (a Claude model on the openrouter runner is anthropic). rc 1 and
#       nothing when neither names one.
#   rs_prompt <lens> <worktree> <base> <head> <ticket file|-> [tools|none]
#       The prompt of a lens on stdout: prompts/lead-review.d/<lens>.md, then
#       ## Worktree, ## Ticket, ## Reader pack and ## Diff (source files first,
#       then tests, then generated files). <base> is a full ref or sha. The diff is
#       cut at review.specialists.max_diff_bytes and the pack at
#       review.specialists.pack_bytes, each with a marker, and the files that the
#       cut diff does not hold whole are named. `none` is for a runner that has no
#       tools: a ## Tools section says so, and the reader pack holds the text of the
#       closest files, with line numbers, in place of their signatures. rc 1, one log
#       line and no output when the prompt file or the diff cannot be read.
#   rs_reader_pack <worktree> <base> <head> [max bytes]
#       The files OUTSIDE the diff that share a changed name, a data model or a
#       directory with its source files, closest first, with their exported
#       signatures. Text matches only, no model. Tests, generated files and
#       markdown are left out. rc 1 when git cannot read the diff or the tree.
#   rs_route <lens>
#       The model route of a lens, which is also its stage and its role, from
#       _RSP_ROUTES. rc 1 and nothing for a lens with none: such a lens is never called.
#   rs_lens_call <lens> <owner/repo> <pr> <head> <project> <runs> <runner> <model>
#                <timeout s> <prompt file> <out> <worktree> <row>
#       One paid call on the route of the lens (rs_route). <runs> is the claim number that
#       POST /api/review-plan/claim answered and <row> is the number of the route row
#       (1, 2, ..): both are in the guard key, so a second process cannot buy it again,
#       and AGENT_CALL_ONE_CALL=1 keeps agent-call from starting the CLI again after a
#       timeout, a kill or a vendor error. So one row of one claim buys one call, and
#       call_budget_usd and timeout_s bound the claim.
#       Only <runner> may answer. The prompt holds untrusted text, so each runner has a
#       limit outside the model: claude has Read, Grep and Glob and nothing else; every
#       other runner has no tools at all, and bin/agent-call.sh proves that before the
#       call (bin/lib/codex-no-tools.sh) or refuses with rc 78 and nothing billed.
#       rc = agent-call's, or 2 with nothing called when an argument is missing, the lens
#       has no route, or the guard key cannot hold the claim and the row. <pr> 0 = no PR
#       (rs_replay).
#   rs_replay <worktree> <base> <head> <project> [<lens>]
#       bash bin/lib/review-specialists.sh replay <worktree> <base> <head> <project> [<lens>]
#       A live check of one lens by hand (default access), for example after a prompt
#       edit. It builds the prompt of <base>...<head> in that checkout, goes through the
#       rows of the route of the lens as a claim does (_rsp_walk; rows call_budget_usd and
#       timeout_s bound the call) and prints the answer on stdout. It reads and writes no review_plan row, no
#       verdict and no PR; the call has its cost row, and it counts for the day cap. The
#       same prompt on the same head has the same guard key, so a repeat is not bought
#       twice. rc 0 = an answer with a verdict line (stderr names the verdict and the
#       classes), 1 = no prompt, route or readable answer, 78 = each row refused with
#       nothing billed (stderr names the reasons), else agent-call's rc.
#   rs_pick_rung <lens> <project> <author vendor> <other vendor needed 0|1>
#       The rows of the route of the lens (rs_route) that may answer, in route order, one per line:
#       `<model> TAB <runner> TAB <vendor|-> TAB <same-vendor|->`. When another vendor is
#       needed: only the rows of a known vendor that is not the author's. The route has
#       none = its first row and `same-vendor`. rc 1 and nothing when the route has no row.
#   rs_settle <owner/repo> <pr> <head> <project> <worktree> <base ref> <seconds left>
#             <job> <key> <report file>
#       After rs_plan, in the same shell: runs each owed lens of RS_ROWS and stores its
#       result. Before a call it checks the time left, the live head, the day cap
#       (today's spend of all the lenses together plus one call budget) and takes the claim; a check that fails or
#       cannot be read makes no call. A row whose runner cannot start with its tool limit
#       (rc 78, nothing billed) gives way to the next row of the route in the same claim;
#       all of them refused = `failed` with each reason. Another refusal before billing
#       and a rate limit give the attempt back; a time limit (it can be billed) and an empty or unreadable
#       paid answer are `failed`.
#       The report gets one `- specialists (BH-11928):` header line. In enforce a lens
#       BLOCK is added to it as `## <Lens> review` and its verdict becomes BLOCK; in
#       shadow its verdict and findings do not change. RS_SUM is the text of the line.
#       rc 0 = a BLOCK was added (the caller's verdict is now BLOCK), else rc 1.
#   rs_only <request id> <job> <owner/repo> <pr> <head> <project> <key> <report>
#           <report title> <pr body fp>
#       For bin/lead-review.sh review_one only (it uses its r, WT, REPO_DIR, DEADLINE
#       and result functions). In enforce, on a head where a lead MERGE stands and a lens
#       is owed or holds a BLOCK: runs the lenses and no lead review, and posts BLOCK, or
#       the standing word again, with the reviewer model `lens-only`. A lens that did not
#       finish ends the request as superseded with the reason. A request whose notes hold
#       RS_ASK_NOTE asks for the plan and the lenses, never for a second lead review: on
#       such a head it is lens-only with nothing owed too, and a plan that was not stored
#       leaves it for a later tick. rc 0 = the request is ended or left for a later tick;
#       rc 1 = nothing was done, review it.
#   rs_ready: bin/lib/review-ready.sh, which this file loads.
#
# A rule is a row review.specialist.<lens>.<rule>: `path:<ERE>`, `diff:<ERE>`,
# `ticket:<ERE>`, `tier:<low|medium|high>` or `off` (catalog/review-specialists.tsv
# is the seed). Matching is grep -iE. The first match in key order names the lens's
# rule. A row that cannot be used is skipped and named in the plan's detail.
#
# The caller loads bin/jobs-client.sh and bin/lib/gh-rest.sh. Private names are
# _rsp_* and _RSP_* (bin/lib/review-saving.sh owns _rs_log in the same shell).

RS_MODE=""; RS_ROWS="[]"; RS_TICKET=""; RS_SUM=""
# shellcheck source=bin/lib/review-ready.sh
. "${BASH_SOURCE[0]%/*}/review-ready.sh"
# A field separator that no path, pattern or reason holds (control characters are
# replaced before it is used), so `read` keeps backslashes and empty fields.
_RSP_SEP=$'\037'
# GitHub returns at most this many files in one compare (its limit, not a knob;
# bin/lib/risk-tier.sh rule 0 reads the same number).
_RSP_COMPARE_FILES_MAX=300
# The lenses that can be called, one `<lens> <model route>` line each. Each one also
# needs a call line in rs_lens_call and a prompt file.
_RSP_ROUTES='access review-access
send-money review-send-money'

_rsp_log() { if declare -F log >/dev/null; then log "$*"; else printf '%s\n' "$*" >&2; fi; }

rs_route() {
  local lens route
  while read -r lens route; do
    if [ -n "$lens" ] && [ "$lens" = "${1:-}" ]; then printf '%s\n' "$route"; return 0; fi
  done <<<"$_RSP_ROUTES"
  return 1
}

rs_vendor() {
  local runner model
  runner=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')
  model=$(printf '%s' "${2:-}" | tr '[:upper:]' '[:lower:]')
  case "$model" in
    *claude*|*opus*|*sonnet*|*haiku*|*fable*) echo anthropic; return 0 ;;
    *gpt*|*codex*|openai/*) echo openai; return 0 ;;
    *grok*) echo xai; return 0 ;;
    *gemini*) echo google; return 0 ;;
    *deepseek*) echo deepseek; return 0 ;;
    *kimi*) echo moonshot; return 0 ;;
    *glm*) echo zai; return 0 ;;
    *qwen*) echo alibaba; return 0 ;;
  esac
  case "$runner" in
    claude) echo anthropic; return 0 ;;
    codex) echo openai; return 0 ;;
    grok) echo xai; return 0 ;;
  esac
  # An `owner/model` slug of a family this list does not know: its owner. A
  # fireworks slug (accounts/<host>/...) names the host, not the maker.
  if [[ "$model" =~ ^([a-z0-9][a-z0-9_.-]{0,63})/ ]] && [ "${BASH_REMATCH[1]}" != accounts ]; then
    printf '%s\n' "${BASH_REMATCH[1]}"; return 0
  fi
  return 1
}

# _rsp_inputs <compare file> <dir> — writes paths, lines, line-paths and fp.
#   fp is the sha256 of the sorted (path, old path, status, patch) with the hunk
#   line numbers removed, so the same change on a newer base has the same fp.
_rsp_inputs() {
  jq -r '.files[] | .filename, (.previous_filename // empty) | gsub("[\u0000-\u001f]"; " ")' "$1" > "$2/paths" 2>/dev/null \
    && jq -r '.files[] | (.patch // "") | split("\n")[] | select(test("^[+-]"))' "$1" > "$2/lines" 2>/dev/null \
    && jq -r '.files[] | (.filename | gsub("[\u0000-\u001f]"; " ")) as $f | (.patch // "") | split("\n")[] | select(test("^[+-]")) | $f' \
         "$1" > "$2/line-paths" 2>/dev/null \
    && jq -c '[.files[] | [.filename, (.previous_filename // ""), (.status // ""),
         ((.patch // "") | split("\n") | map(if startswith("@@ ") then sub("^@@ -[0-9,]+ \\+[0-9,]+ @@"; "@@") else . end) | join("\n"))]]
         | sort | .[]' "$1" > "$2/fp-in" 2>/dev/null \
    && sha256sum < "$2/fp-in" | cut -c1-64 > "$2/fp"
}

# _rsp_whole <compare file> <LGC_SELF> — rc 0 when the whole diff is in the file:
#   every commit listed, fewer files than GitHub's limit, and a patch on each file
#   except a pure rename, which has none.
_rsp_whole() {
  case "$2" in true|false) ;; *) return 1 ;; esac
  jq -e --argjson max "$_RSP_COMPARE_FILES_MAX" '(.files | type) == "array" and (.files | length) < $max
    and all(.files[]; (.patch | type) == "string" or (.status == "renamed" and ((.additions // 0) + (.deletions // 0)) == 0))' \
    "$1" >/dev/null 2>&1
}

rs_match() {
  local ctx="$1" d="$2" whole="$3" lens rule value note why kind re hit rc tier
  local planned=" " enabled=" " unread=" "
  tier=$(jq -r '.tier // ""' "$ctx" 2>/dev/null)
  : > "$d/out-lenses"; : > "$d/out-notes"
  # To a file, with its rc: rules that cannot be read are never "nothing matched".
  jq -r --arg s "$_RSP_SEP" '[.rules[] | {lens, rule, value: ((.value // "") | tostring), note: ((.note // "") | tostring)}]
      | sort_by(.lens, .rule)[] | [.lens, .rule, .value, .note]
      | map(gsub("[\u0000-\u001f]"; " ") | sub("^ +"; "") | sub(" +$"; "")) | join($s)' "$ctx" > "$d/rules" 2>/dev/null || return 1
  while IFS="$_RSP_SEP" read -r lens rule value note; do
    [ "$value" = off ] && continue
    if [ "$lens" = router ] || [ "${#lens}" -gt 32 ]; then
      echo "rule $lens.$rule skipped: not a lens name" >> "$d/out-notes"; continue
    fi
    case "$enabled" in *" $lens "*) ;; *) enabled="$enabled$lens " ;; esac
    kind="${value%%:*}"; re="${value#*:}"; why=""
    case "$kind" in
      path|diff|ticket)
        rc=0; LC_ALL=C grep -aiE -e "$re" </dev/null >/dev/null 2>&1 || rc=$?
        [ -n "$re" ] && [ "$rc" -le 1 ] || why="bad pattern" ;;
      tier) case "$re" in low|medium|high) ;; *) why="bad tier" ;; esac ;;
      *) why="not path:, diff:, ticket:, tier: or off" ;;
    esac
    # A value with no colon is its own kind and pattern.
    [ "$kind" != "$value" ] || why="not path:, diff:, ticket:, tier: or off"
    if [ -n "$why" ]; then echo "rule $lens.$rule skipped: $why" >> "$d/out-notes"; continue; fi
    case "$planned" in *" $lens "*) continue ;; esac
    hit=""
    case "$kind" in
      path) hit=$(LC_ALL=C grep -aiE -m1 -e "$re" "$d/paths" 2>/dev/null) || continue ;;
      diff)
        hit=$(LC_ALL=C grep -aniE -m1 -e "$re" "$d/lines" 2>/dev/null) || continue
        hit=$(sed -n "${hit%%:*}p" "$d/line-paths") ;;
      ticket)
        if [ -e "$d/ticket-unread" ]; then unread="$unread$lens "; continue; fi
        LC_ALL=C grep -aiqE -e "$re" "$d/ticket" 2>/dev/null || continue ;;
      tier) [ "$tier" = "$re" ] || continue ;;
    esac
    planned="$planned$lens "
    [ -n "$note" ] || note="rule $rule matched"
    hit=$(printf '%s' "$hit" | LC_ALL=C tr -cd '[:print:]')
    printf '%s\037%s\037%s\n' "$lens" "$rule" "${note:0:250}${hit:+: ${hit:0:150}}" >> "$d/out-lenses"
  done < "$d/rules"
  if [ "$whole" != 1 ]; then
    for lens in $enabled; do
      case "$planned" in *" $lens "*) continue ;; esac
      planned="$planned$lens "
      printf '%s\037\037diff not read whole\n' "$lens" >> "$d/out-lenses"
    done
  fi
  : > "$d/out-unread"
  for lens in $unread; do
    case "$planned" in *" $lens "*) ;; *) echo "$lens" >> "$d/out-unread" ;; esac
  done
  jq -nc --rawfile l "$d/out-lenses" --rawfile n "$d/out-notes" --rawfile u "$d/out-unread" --arg s "$_RSP_SEP" '
    def lines: split("\n") | map(select(. != ""));
    {lenses: [$l | lines[] | split($s) | {lens: .[0], reason: .[2]} + (if .[1] == "" then {} else {trigger_rule: .[1]} end)],
     notes: ($n | lines), unread: ($u | lines | unique)}'
}

rs_planned() {
  local q out
  q=$(jq -rn --arg r "$1" --arg p "$2" --arg h "$3" '"repo=\($r|@uri)&pr=\($p|@uri)&head=\($h|@uri)"') || return 1
  out=$(JOBS_ALERT=0 _jobs_req GET "/api/review-plan?$q" 2>/dev/null) || return 1
  jq -e '(.rows | type) == "array" and any(.rows[]; .lens == "router" and .status == "done")
    and all(.rows[]; .status != "superseded")' <<<"$out" >/dev/null 2>&1
}

# _rsp_ticket <owner/repo> <pr body json file> <dir> — writes <dir>/ticket (title
#   and body of the ticket the PR closes or refers to). Sets _RSP_TN and
#   _RSP_TWHY: a note, or why the ticket was not read (rc 1).
_rsp_ticket() {
  local slug="$1" bf="$2" d="$3" rc=0
  _RSP_TN=""; _RSP_TWHY=""; : > "$d/ticket"
  # shellcheck source=bin/lib/pr-dep-gate.sh
  command -v _pdg_linked_issue >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/pr-dep-gate.sh" 2>/dev/null || true
  # shellcheck source=bin/lib/tracker/github-issues.sh
  command -v trk_gh_issue_raw >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/tracker/github-issues.sh" 2>/dev/null || true
  if ! command -v _pdg_linked_issue >/dev/null 2>&1 || ! command -v trk_gh_issue_raw >/dev/null 2>&1; then
    _RSP_TWHY="ticket not read: no reader loaded"; return 1
  fi
  _RSP_TN=$(_pdg_linked_issue "$(jq -r '.body // ""' "$bf" 2>/dev/null)")
  [ -n "$_RSP_TN" ] || { _RSP_TWHY="no ticket named in the PR body"; return 0; }
  TRK_SLUG="$slug" GH_REASON=review-plan trk_gh_issue_raw "$_RSP_TN" > "$d/issue" 2>/dev/null || rc=$?
  if [ "$rc" = 44 ]; then _RSP_TWHY="ticket #$_RSP_TN is absent"; return 0; fi
  if [ "$rc" != 0 ] || ! jq -r '"\(.title // "")\n\(.body // "")"' "$d/issue" > "$d/ticket" 2>/dev/null; then
    _RSP_TWHY="ticket #$_RSP_TN not read (HTTP ${GH_REST_STATUS:-000})"; return 1
  fi
  return 0
}

rs_plan() {
  local d rc=0
  RS_MODE=""; RS_ROWS="[]"; RS_TICKET=""
  d=$(mktemp -d "${TMPDIR:-/tmp}/review-plan.XXXXXX" 2>/dev/null) || { _rsp_log "$1#$2 @${3:0:12}: review plan: no scratch dir; not planned"; return 1; }
  _rsp_plan "$1" "$2" "$3" "${4:-}" "$d" || rc=$?
  [ ! -s "$d/ticket" ] || RS_TICKET=$(cat "$d/ticket")
  rm -rf "$d"
  return "$rc"
}

_rsp_plan() {
  local slug="$1" n="$2" head h12="${3:0:12}" project="$4" d="$5" key="" bf q whole=0 match status=done reason author detail need=0 body v
  head=$(printf '%s' "$3" | tr '[:upper:]' '[:lower:]')
  # The PR: its ticket key finds the author's cost row, its body names the ticket.
  # RS_PR_JSON is the read that the caller made; else the gates' own (once per
  # process) when it is loaded.
  bf="$d/pr"
  if [ -n "${RS_PR_JSON:-}" ]; then printf '%s\n' "$RS_PR_JSON" > "$bf"
  elif command -v lgs_pr_body >/dev/null 2>&1 && lgs_pr_body "$slug" "$n"; then bf="$LGS_BODY_FILE"
  else GH_REASON=review-plan gh_rest GET "repos/$slug/pulls/$n" > "$d/pr" 2>/dev/null || : > "$d/pr"; fi
  # shellcheck source=bin/lib/patch-fp.sh
  command -v patch_ticket_key >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/patch-fp.sh" 2>/dev/null || true
  if [ -s "$bf" ] && command -v patch_ticket_key >/dev/null 2>&1; then
    key=$(patch_ticket_key "$(jq -r '.head.ref // ""' "$bf" 2>/dev/null)" "$(jq -r '.title // ""' "$bf" 2>/dev/null)") || key=""
  fi
  q=$(jq -rn --arg r "$slug" --arg p "$n" --arg h "$head" --arg j "$project" --arg t "$key" \
    '"repo=\($r|@uri)&pr=\($p|@uri)&head=\($h|@uri)&project=\($j|@uri)&ticket=\($t|@uri)"')
  if ! JOBS_ALERT=0 _jobs_req GET "/api/review-plan/context?$q" > "$d/ctx" 2>/dev/null \
     || ! jq -e '(.mode | IN("off", "shadow", "enforce")) and (.rules | type) == "array"' "$d/ctx" >/dev/null 2>&1; then
    _rsp_log "$slug#$n @$h12: review plan: context unreadable (HTTP ${JOBS_HTTP:-none}); not planned"; return 1
  fi
  RS_MODE=$(jq -r .mode "$d/ctx")
  [ "$RS_MODE" != off ] || return 0

  : > "$d/paths"; : > "$d/lines"; : > "$d/line-paths"; : > "$d/fp"
  # shellcheck source=bin/lib/lead-gates-compare.sh
  command -v lgc_compare >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/lead-gates-compare.sh" 2>/dev/null || true
  if command -v lgc_compare >/dev/null 2>&1 && lgc_compare "$slug" "$n" "$head" && _rsp_inputs "$LGC_FILE" "$d" \
     && _rsp_whole "$LGC_FILE" "$LGC_SELF"; then whole=1
  else : > "$d/fp"; fi
  if [ ! -s "$bf" ]; then _RSP_TWHY="ticket not read: the PR body is unreadable"; : > "$d/ticket-unread"
  else _rsp_ticket "$slug" "$bf" "$d" || : > "$d/ticket-unread"; fi

  match=$(rs_match "$d/ctx" "$d" "$whole") && [ -n "$match" ] \
    || { _rsp_log "$slug#$n @$h12: review plan: the matcher failed; not planned"; return 1; }
  reason=$(jq -r 'if (.lenses | length) == 0 then "no trigger matched" else "planned: " + ([.lenses[].lens] | join(", ")) end' <<<"$match")
  [ "$whole" = 1 ] || reason="$reason; diff not read whole"
  if [ "$(jq '.unread | length' <<<"$match")" -gt 0 ]; then
    status=failed; reason="$_RSP_TWHY, and only its text can decide: $(jq -r '.unread | join(", ")' <<<"$match")"
  fi
  detail=$(jq -r '.notes | join("; ")' <<<"$match")
  [ -z "$_RSP_TWHY" ] || detail="${detail:+$detail; }$_RSP_TWHY"
  author=$(rs_vendor "$(jq -r '.author.runner // ""' "$d/ctx")" "$(jq -r '.author.model // ""' "$d/ctx")") || author=""
  if [ -z "$author" ]; then
    # Row review.specialists.author_vendor_default; the word is its code fallback.
    v=$(setting_get review.specialists.author_vendor_default 2>/dev/null | tr -d '[:space:]')
    [[ "$v" =~ ^[a-z0-9][a-z0-9_.-]{0,63}$ ]] || v=anthropic
    author="$v"; detail="author vendor assumed${detail:+; $detail}"
  fi
  [ "$(jq -r '.tier // ""' "$d/ctx")" != high ] || need=1
  body=$(jq -nc --arg r "$slug" --argjson p "$n" --arg h "$head" --arg j "$project" --arg m "$RS_MODE" --arg fp "$(cat "$d/fp")" \
    --arg a "$author" --argjson need "$need" --arg st "$status" --arg why "${reason:0:400}" --arg dt "${detail:0:900}" --argjson x "$match" \
    '{repo:$r, pr:$p, head_sha:$h, project:$j, mode:$m, diff_fp:$fp, author_vendor:$a, vendor_required:$need,
      router:{status:$st, reason:$why}, lenses:$x.lenses, detail:$dt}')
  if ! JOBS_ALERT=0 _jobs_req POST /api/review-plan "$body" > "$d/res" 2>/dev/null; then
    _rsp_log "$slug#$n @$h12: review plan: not stored (HTTP ${JOBS_HTTP:-none})"; return 1
  fi
  RS_ROWS=$(jq -c '.rows // []' "$d/res" 2>/dev/null) || RS_ROWS="[]"
  _rsp_log "$slug#$n @$h12: review plan: $status, mode $RS_MODE: $reason"
  [ "$status" = done ]
}

# _rsp_int <name> <lo> <hi> <fallback> — the row review.specialists.<name> when it
# is a whole number in lo..hi, else the fallback.
_rsp_int() {
  local v=""
  command -v setting_get >/dev/null 2>&1 && v=$(setting_get "review.specialists.$1" 2>/dev/null 7>&- 8>&- | tr -d '[:space:]')
  if [[ "$v" =~ ^[0-9]{1,9}$ ]] && [ "$((10#$v))" -ge "$2" ] && [ "$((10#$v))" -le "$3" ]; then printf '%s' "$((10#$v))"
  else printf '%s' "$4"; fi
}

# _rsp_cut <max bytes> <what> — stdin up to <max> bytes in whole lines, then a
#   marker when it was cut. For a diff, the files from the cut on are named too, in
#   at most a tenth of <max>.
_rsp_cut() {
  LC_ALL=C awk -v max="$1" -v what="$2" '
    /^diff --git / { f = $0; sub(/^.* b\//, "", f); if (cut) name[++k] = f }
    cut { next }
    { n += length($0) + 1; if (n <= max) { print; next } cut = 1; if (f != "") name[k = 1] = f }
    END {
      if (!cut) exit
      printf "\n[%s is cut at %s bytes]\n", what, max
      if (!k) exit
      print "Files that are not whole above:"
      for (i = 1; i <= k; i++) {
        m += length(name[i]) + 3
        if (i > 1 && m > max / 10) { printf "- and %d more files\n", k - i + 1; exit }
        print "- " name[i]
      }
    }'
}

# _rsp_changed <worktree> <base> <head> <dir> — the changed paths by class
#   (ldp_class): <dir>/c-rest, c-test and c-digest, and all of them in c-all.
_rsp_changed() {
  local f
  # shellcheck source=bin/lib/lead-diff-parts.sh
  command -v ldp_class >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/lead-diff-parts.sh" 2>/dev/null || return 1
  : > "$4/c-rest"; : > "$4/c-test"; : > "$4/c-digest"
  git -C "$1" -c core.quotePath=false diff --no-renames --name-only "$2...$3" > "$4/c-all" 2>/dev/null || return 1
  while IFS= read -r f; do printf '%s\n' "$f" >> "$4/c-$(ldp_class "$f")"; done < "$4/c-all"
}

# _rsp_diff <worktree> <base> <head> <list file> — the diff of the listed paths.
_rsp_diff() {
  [ -s "$4" ] || return 0
  tr '\n' '\0' < "$4" | GIT_LITERAL_PATHSPECS=1 xargs -0 git -C "$1" -c core.quotePath=false diff --no-color --no-ext-diff --no-renames "$2...$3" --
}

# _rsp_names <worktree> <base> <head> <dir> — what the change is about, from its
#   source files: <dir>/words (matched as whole words) and <dir>/calls (a data
#   model as code reads it, `.deal.`). Words are the top-level names declared in
#   a hunk or its header, the names on a changed import, and SQL tables. Models are
#   the ones the changed files read anywhere, plus a `model X` of a hunk.
_rsp_names() {
  local wt="$1" head="$3" d="$4"
  _rsp_diff "$wt" "$2" "$head" "$d/c-rest" > "$d/src.diff" 2>/dev/null || return 1
  # chg = the changed lines. near = every line of a hunk and its header, because the
  # name of a changed function is often on a context line.
  LC_ALL=C sed -nE -e '/^(\+\+\+|---) /d' -e 's/^[+-]//p' "$d/src.diff" > "$d/chg"
  LC_ALL=C sed -nE -e '/^(\+\+\+|---) /d' -e 's/^@@ [^@]* @@ ?(.+)$/\1/p' -e 's/^[ +-]//p' "$d/src.diff" > "$d/near"
  {
    LC_ALL=C sed -nE 's/^(export +)?(default +)?(async +)?(function\*?|const|let|class|interface|type|enum|model|def|func) +([A-Za-z_$][A-Za-z0-9_$]*).*/\5/p' "$d/near"
    LC_ALL=C sed -nE 's/^([A-Za-z_][A-Za-z0-9_]*) *\(\).*/\1/p' "$d/near"
    LC_ALL=C grep -aE '^import ' "$d/chg" | LC_ALL=C sed -E 's/ from .*//; s/^import //' | LC_ALL=C grep -oE '[A-Za-z_$][A-Za-z0-9_$]*'
    LC_ALL=C grep -aoE '(FROM|INTO|UPDATE|JOIN|TABLE|EXISTS|ON) +"?[A-Za-z_][A-Za-z0-9_]*' "$d/chg" | LC_ALL=C sed -E 's/.*[ "]//'
  # A name under 4 letters and an SQL or import keyword match everywhere.
  } | LC_ALL=C grep -vxE '.{1,3}|type|EXISTS|ONLY|CONFLICT|DELETE|UPDATE' | LC_ALL=C sort -u > "$d/words"
  {
    [ ! -s "$d/c-rest" ] || tr '\n' '\0' < "$d/c-rest" | GIT_LITERAL_PATHSPECS=1 xargs -0 git -C "$wt" grep -hIoE \
      '\.[a-z][A-Za-z0-9_]*\.(find(Many|First|Unique)|create|update|upsert|delete|count|aggregate|groupBy)' "$head" -- 2>/dev/null \
      | LC_ALL=C sed -E 's/^(\.[^.]*\.).*/\1/'
    LC_ALL=C sed -nE 's/^model +([A-Za-z_][A-Za-z0-9_]*).*/\1/p' "$d/near" | awk '{ print "." tolower(substr($0, 1, 1)) substr($0, 2) "." }'
  } | LC_ALL=C sort -u > "$d/calls"
}

# _rsp_grep <worktree> <head> <names file> [-w] — `<path>:<match>` per hit in the
#   tree of <head>. No hit is rc 0; a git error is rc 1. The names go in as one
#   alternation: git reads many -F patterns about 6 times slower.
_rsp_grep() {
  local rc=0
  [ -s "$3" ] || return 0
  sed 's/[.$]/\\&/g' "$3" | paste -s -d '|' - > "$3.re"
  LC_ALL=C git -C "$1" -c core.quotePath=false grep -IoE ${4:+"$4"} -f "$3.re" "$2" -- . ':(exclude)*.md' > "$3.hits" 2>/dev/null || rc=$?
  [ "$rc" -le 1 ] || return 1
  LC_ALL=C sed "s/^$2://" "$3.hits"
}

rs_reader_pack() {
  local d rc=0
  d=$(mktemp -d "${TMPDIR:-/tmp}/reader-pack.XXXXXX" 2>/dev/null) || return 1
  _rsp_changed "$1" "$2" "$3" "$d" && _rsp_pack "$1" "$2" "$3" "$d" "${4:-$(_rsp_int pack_bytes 1000 400000 40000)}" || rc=1
  rm -rf "$d"
  return "$rc"
}

# _rsp_pack <worktree> <base> <head> <dir> <max> [none] — rs_reader_pack after
#   _rsp_changed. `none` = the reader cannot open a file: text in place of signatures.
#   The score of a file is the sum of 1/n over the names it shares, n = the files
#   that hold the name: a rare name says more than a common one. A file that only
#   shares a directory scores 0.
_rsp_pack() {
  local wt="$1" head="$3" d="$4" max="$5" f why total rc=0 cap=0 tab=$'\t'
  _rsp_names "$1" "$2" "$3" "$4" || return 1
  _rsp_grep "$wt" "$head" "$d/words" -w > "$d/hits" && _rsp_grep "$wt" "$head" "$d/calls" >> "$d/hits" || return 1
  git -C "$wt" -c core.quotePath=false ls-tree -r --name-only "$head" > "$d/tree" 2>/dev/null || return 1
  LC_ALL=C awk '
    FILENAME == ARGV[1] { chg[$0] = 1; next }
    FILENAME == ARGV[2] { x = $0; if (!sub(/\/[^\/]*$/, "", x)) x = "."; dir[x] = 1; next }
    FILENAME == ARGV[3] {
      i = match($0, /:[^:]*$/); p = substr($0, 1, i - 1); t = substr($0, i + 1)
      if (seen[p, t]++) next
      n[t]++; if (!(p in chg)) { c++; hp[c] = p; ht[c] = t }
      next
    }
    { x = $0; if (!sub(/\/[^\/]*$/, "", x)) x = "."; if (x in dir && !($0 in chg) && $0 !~ /\.md$/) { near[$0] = 1; all[$0] = 1 } }
    END {
      for (i = 1; i <= c; i++) { p = hp[i]; all[p] = 1; s[p] += 1 / n[ht[i]]; w[p] = w[p] (w[p] == "" ? "" : ", ") ht[i] }
      for (p in all) printf "%.6f\t%s\t%s\n", s[p], p, (w[p] == "" ? "same directory" : "shares " w[p])
    }' "$d/c-all" "$d/c-rest" "$d/hits" "$d/tree" | LC_ALL=C sort -t "$tab" -k1,1nr -k2,2 | cut -f2- > "$d/ranked"
  # No subshell per file: a common name has thousands of files.
  while IFS="$tab" read -r f why; do ldp_class "$f"; done < "$d/ranked" > "$d/class"
  paste "$d/class" "$d/ranked" | LC_ALL=C sed -n "s/^rest$tab//p" > "$d/pack"
  if [ ! -s "$d/pack" ]; then echo "(no file outside the diff shares a changed name, a model or a directory with it)"; return 0; fi
  total=$(grep -c . "$d/pack")
  # The names get at most half of the room, so the closest files keep signatures.
  LC_ALL=C awk -F '\t' -v max="$((max / 2))" -v total="$total" '
    { l = "- " $1 " (" substr($2, 1, 160) ")"; n += length(l) + 1
      if (NR > 1 && n > max) { printf "- and %d more files\n", total - NR + 1; exit } print l }' "$d/pack" > "$d/out"
  if [ "${6:-}" = none ]; then
    # A quarter of the room for one file at most, so one long file never hides the rest.
    cap=$((max / 4))
    head -n $((max / 100 + 1)) "$d/pack" | cut -f1 | tr '\n' '\0' | GIT_LITERAL_PATHSPECS=1 LC_ALL=C xargs -0 git -C "$wt" -c core.quotePath=false grep -In '' "$head" -- > "$d/sigs" 2>/dev/null || rc=$?
    # xargs answers 123 for the rc 1 of a grep with no line.
    case "$rc" in 0|1|123) rc=0 ;; esac
  else
    # One read of the tree, then the signatures in the order of the names.
    LC_ALL=C git -C "$wt" -c core.quotePath=false grep -InE '^(export |module\.exports|(async )?function |class |model |def |func |CREATE |[A-Za-z_][A-Za-z0-9_]*\(\))' \
      "$head" -- . ':(exclude)*.md' > "$d/sigs" 2>/dev/null || rc=$?
  fi
  [ "$rc" -le 1 ] || return 1
  LC_ALL=C sed "s/^$head://" "$d/sigs" | LC_ALL=C awk -v max="$max" -v cap="$cap" -v used="$(wc -c < "$d/out")" '
    NR == FNR { i = index($0, "\t"); p = substr($0, 1, i - 1); at[p] = NR; path[NR] = p; k = NR; next }
    { if (!match($0, /:[0-9]+:/)) next
      p = substr($0, 1, RSTART - 1); if (!(p in at)) next
      if (cap) {
        if (p in full) next
        l = substr($0, RSTART + 1)
        if (length(sig[at[p]]) + length(l) > cap) { full[p] = 1; l = "[the rest of this file is not shown]" }
      } else l = substr($0, RSTART + 1, RLENGTH - 2) ": " substr($0, RSTART + RLENGTH, 200)
      sig[at[p]] = sig[at[p]] l "\n" }
    END { for (i = 1; i <= k && used <= max; i++) if (i in sig) { o = "\n### " path[i] "\n" sig[i]; used += length(o); printf "%s", o } }' "$d/pack" - >> "$d/out"
  _rsp_cut "$max" "the reader pack" < "$d/out"
}

rs_prompt() {
  local d rc=0
  d=$(mktemp -d "${TMPDIR:-/tmp}/lens-prompt.XXXXXX" 2>/dev/null) || { _rsp_log "review lens $1: no scratch dir; no prompt"; return 1; }
  _rsp_prompt "$1" "$2" "$3" "$4" "$5" "${6:-tools}" "$d" > "$d/prompt" && cat "$d/prompt" || rc=1
  rm -rf "$d"
  return "$rc"
}

_rsp_prompt() {
  local lens="$1" wt="$2" base="$3" head="$4" tf="$5" mode="$6" d="$7" pf
  # Of the tree of this lib, not of $HARNESS: `replay` in a checkout reads the prompt
  # that was edited there.
  pf="${BASH_SOURCE[0]%/*}/../../prompts/lead-review.d/$lens.md"
  if ! [[ "$lens" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || [ ! -s "$pf" ]; then
    _rsp_log "review lens $lens: no prompt file prompts/lead-review.d/$lens.md; no prompt"; return 1
  fi
  if ! _rsp_changed "$wt" "$base" "$head" "$d" || [ ! -s "$d/c-all" ] \
     || ! { _rsp_diff "$wt" "$base" "$head" "$d/c-rest" && _rsp_diff "$wt" "$base" "$head" "$d/c-test" \
            && _rsp_diff "$wt" "$base" "$head" "$d/c-digest"; } > "$d/diff" 2>/dev/null \
     || ! _rsp_pack "$wt" "$base" "$head" "$d" "$(_rsp_int pack_bytes 1000 400000 40000)" "$mode" > "$d/packed"; then
    _rsp_log "review lens $lens: the diff ${base:0:12}...${head:0:12} is empty or unreadable; no prompt"; return 1
  fi
  cat "$pf"
  printf '\n## Worktree\n\n%s (at %s)\n' "$(cd "$wt" 2>/dev/null && pwd -P || printf '%s' "$wt")" "$head"
  if [ "$mode" = none ]; then
    printf '\n## Tools\n\nYou have no tools in this session. You cannot open a file, search or run a command. Read only the text below. The reader pack holds the text of the closest files outside the diff, each line with its number.\n'
  fi
  printf '\n## Ticket\n\n'
  # A `## ` line of the ticket would read as a section of this prompt.
  if [ "$tf" != - ] && [ -s "$tf" ]; then sed 's/^#/ #/' "$tf"; else echo "(the ticket was not read)"; fi
  printf '\n## Reader pack\n\n'; cat "$d/packed"
  printf '\n## Diff\n\n'; _rsp_cut "$(_rsp_int max_diff_bytes 100 2000000 200000)" "the diff" < "$d/diff"
}

rs_lens_call() {
  local lens="$1" slug="$2" n="$3" head="$4" project="$5" runs="$6" runner="$7" model="$8" secs="$9" pf="${10}" out="${11}" wt="${12:-}" row="${13:-}"
  local root="${HARNESS:-${H:-}}" usd fp pr="" route word
  route=$(rs_route "$lens") || route=""
  if [ -z "$route" ] || [ -z "$root" ] || ! [[ "$runs" =~ ^[1-9][0-9]{0,8}$ ]] || ! [[ "$row" =~ ^[1-9][0-9]{0,3}$ ]] || ! [[ "$secs" =~ ^[1-9][0-9]*$ ]] \
     || [ -z "$runner" ] || [ -z "$model" ] || [ -z "$out" ] || [ ! -s "$pf" ] || [ ! -d "$wt" ]; then
    _rsp_log "$slug#$n @${head:0:12}: review lens $lens: no call (a route, claim number, row number, runner, model, time, prompt or worktree is missing)"; return 2
  fi
  # The guard word holds a-z and 0-9 only, at most 24 of them: _rb_fp drops any other
  # one, and the key would then be the lead review's own.
  word="lens${route#review-}"; word="${word//-/}r${runs}g$row"
  if ! [[ "$word" =~ ^[a-z0-9]{1,24}$ ]]; then
    _rsp_log "$slug#$n @${head:0:12}: review lens $lens: no call (the guard key cannot hold '$word')"; return 2
  fi
  # Row review.specialists.call_budget_usd; 3 is its code fallback.
  usd=$(_rsp_usd call_budget_usd 3)
  # shellcheck source=bin/lib/review-bought.sh
  command -v lead_fp >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/review-bought.sh" 2>/dev/null || true
  command -v lead_fp >/dev/null 2>&1 || { _rsp_log "$slug#$n @${head:0:12}: review lens $lens: no guard key; no call"; return 2; }
  fp=$(lead_fp "$slug" "$n" "$head" "$word")
  [ "$n" = 0 ] || pr="https://github.com/$slug/pull/$n"
  (
    # An inherited name must not widen or change the limit of this runner.
    unset AGENT_CALL_ONE_CALL AGENT_CALL_TOOLS AGENT_CALL_NO_TOOLS AGENT_CALL_NO_TOOLS_CODEX AGENT_CALL_NO_TOOLS_PROBE_S
    if [ "$runner" = claude ]; then export AGENT_CALL_TOOLS=Read,Grep,Glob
    # Row review.specialists.no_tools_probe_s; 30 is its code fallback.
    else export AGENT_CALL_NO_TOOLS=1 AGENT_CALL_NO_TOOLS_CODEX=1 AGENT_CALL_NO_TOOLS_PROBE_S="$(_rsp_int no_tools_probe_s 1 600 30)"; fi
    export AGENT_CALL_RUNNERS="$runner" AGENT_CALL_BUDGET_USD="$usd" AGENT_CALL_GUARD_STAGE=lead-head AGENT_CALL_FP="$fp" \
      AGENT_CALL_PR="$pr" AGENT_CALL_ROW_NOTE="lens-$lens" AGENT_CALL_ONE_CALL=1
    # One literal call line per lens: the stage, context and environment lints read the
    # stage name from the text of the call.
    case "$route" in
      review-access)
        # agent-call-tools: on claude the lens must open files outside the diff, with Read, Grep and Glob only. Every other runner has no tools (the lines above), or agent-call refuses it
        AGENT_CALL_ROLE=review-access "$root/bin/agent-call.sh" review-access "$project" "$model" "$secs" "$out" "@$pf" >/dev/null 2>&1 7>&- 8>&- ;;
      review-send-money)
        # agent-call-tools: on claude the lens must open files outside the diff, with Read, Grep and Glob only. Every other runner has no tools (the lines above), or agent-call refuses it
        AGENT_CALL_ROLE=review-send-money "$root/bin/agent-call.sh" review-send-money "$project" "$model" "$secs" "$out" "@$pf" >/dev/null 2>&1 7>&- 8>&- ;;
      *) exit 2 ;;
    esac
  )
}

# _rsp_walk <lens> <owner/repo> <pr> <head> <project> <runs|-> <worktree> <base>
#           <ticket file|-> <SECONDS at which the time ends|-> <dir>
#   Calls the rows of <dir>/rung in order until one does not refuse. rc 78 of
#   agent-call = the runner could not start with its tool limit and nothing was billed:
#   the next row is tried. Any other end stops the walk, so one claim buys at most one
#   answer. <runs> `-` takes the number from the prompt that is sent (rs_replay). The
#   answer is <dir>/out. Sets _RSP_M, _RSP_R, _RSP_VN and _RSP_SAME (the row that ended the
#   walk, all empty when each one refused), _RSP_T (its time limit) and _RSP_REFUSED
#   (`<runner> <model>: <reason>; ..`). rc = agent-call's; 78 = each row refused. When the
#   walk stopped with no call, rc is 1 and _RSP_STOP says why: `prompt` or `time`.
_rsp_walk() {
  local lens="$1" slug="$2" n="$3" head="$4" project="$5" runs="$6" wt="$7" base="$8" tf="$9" end="${10}" d="${11}" rows g m r v same mode left rc why no
  _RSP_REFUSED=""; _RSP_STOP=""; _RSP_T=""
  mapfile -t rows < "$d/rung"
  for ((g = 1; g <= ${#rows[@]}; g++)); do
    IFS=$'\t' read -r m r v same <<<"${rows[g-1]}"
    _RSP_M="$m"; _RSP_R="$r"; _RSP_VN="${v#-}"; _RSP_SAME="${same#-}"
    mode=none; [ "$r" != claude ] || mode=tools
    if [ ! -s "$d/prompt.$mode" ] && ! rs_prompt "$lens" "$wt" "$base" "$head" "$tf" "$mode" > "$d/prompt.$mode"; then _RSP_STOP=prompt; return 1; fi
    # Row review.specialists.timeout_s; 1200 is its code fallback.
    _RSP_T=$(_rsp_int timeout_s 60 7200 1200)
    if [ "$end" != - ]; then
      left=$((end - SECONDS))
      # The probe of a refused row took time. min_left_s: _rsp_run has the same check.
      if [ "$g" -gt 1 ] && [ "$left" -lt "$(_rsp_int min_left_s 1 86400 300)" ]; then _RSP_STOP=time; return 1; fi
      [ "$_RSP_T" -le "$left" ] || _RSP_T="$left"
      [ "$_RSP_T" -ge 1 ] || _RSP_T=1
    fi
    no="$runs"; [ "$no" != - ] || no=$(cksum < "$d/prompt.$mode" | awk '{ print $1 % 99999999 + 1 }')
    rc=0; rs_lens_call "$lens" "$slug" "$n" "$head" "$project" "$no" "$r" "$m" "$_RSP_T" "$d/prompt.$mode" "$d/out" "$wt" "$g" || rc=$?
    [ "$rc" = 78 ] || return "$rc"
    why=$(head -n 1 "$d/out" 2>/dev/null | LC_ALL=C tr -cd '[:print:]' | sed 's/^AGENT_CALL_REFUSED //; s/^no-tools: //' | cut -c1-160)
    _RSP_REFUSED="${_RSP_REFUSED:+$_RSP_REFUSED; }$r $m: ${why:-refused with no reason}"
    # The next row must not be read with the files of this one.
    rm -f "$d/out" "$d/out".*
  done
  _RSP_M=""; _RSP_R=""; _RSP_VN=""; _RSP_SAME=""
  return 78
}

rs_replay() {
  local wt="$1" base="$2" head="$3" project="$4" lens="${5:-access}" d rc=0 slug route
  route=$(rs_route "$lens") || { _rsp_log "replay: the lens $lens has no model route; no call"; return 1; }
  head=$(git -C "$wt" rev-parse --verify -q "$head^{commit}" 2>/dev/null) && base=$(git -C "$wt" rev-parse --verify -q "$base^{commit}" 2>/dev/null) \
    || { _rsp_log "replay: the base or the head is not a commit of $wt; no call"; return 1; }
  wt=$(cd "$wt" && pwd -P) || return 1
  slug=$(awk -v p="$project" '$1 == p { print $2; exit }' "${FLEET_CONF:-${HARNESS:-${H:-}}/fleet.conf}" 2>/dev/null)
  d=$(mktemp -d "${TMPDIR:-/tmp}/lens-replay.XXXXXX" 2>/dev/null) || { _rsp_log "replay: no scratch dir; no call"; return 1; }
  if ! rs_pick_rung "$lens" "$project" "" 0 > "$d/rung"; then _rsp_log "replay: no route $route; no call"; rm -rf "$d"; return 1; fi
  _rsp_walk "$lens" "${slug:-replay/$project}" 0 "$head" "$project" - "$wt" "$base" - - "$d" || rc=$?
  [ -z "$_RSP_REFUSED" ] || _rsp_log "replay ${head:0:12}: refused, nothing billed: $_RSP_REFUSED"
  [ ! -s "$d/out" ] || cat "$d/out"
  if [ -n "$(_rsp_verdict "$d/out")" ]; then
    _rsp_blocks "$d/out" > "$d/blocks"
    _rsp_log "replay ${head:0:12}: $(_rsp_verdict "$d/out") $(_rsp_classes "$d/blocks") by $_RSP_M, cost $(jq -r '.total_cost_usd // "unknown"' "$d/out.json" 2>/dev/null || echo unknown)"
    rc=0
  else _rsp_log "replay ${head:0:12}: no answer with a verdict line (agent-call rc $rc)"; [ "$rc" != 0 ] || rc=1; fi
  rm -rf "$d"
  return "$rc"
}

# _rsp_usd <name> <fallback> [zero] — the row review.specialists.<name> when it is a
#   dollar amount above 0 (0 is good too with a third argument), else the fallback.
_rsp_usd() {
  local v=""
  command -v setting_get >/dev/null 2>&1 && v=$(setting_get "review.specialists.$1" 2>/dev/null 7>&- 8>&- | tr -d '[:space:]')
  [[ "$v" =~ ^[0-9]{1,4}(\.[0-9]{1,4})?$ ]] && { [ -n "${3:-}" ] || [[ "$v" =~ [1-9] ]]; } || v="$2"
  printf '%s' "$v"
}

rs_pick_rung() {
  local ladder model runner v first="" some=0 need="${4:-0}" tab=$'\t' route
  route=$(rs_route "$1") || return 1
  # shellcheck source=bin/lib/model-route.sh
  command -v model_ladder >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/model-route.sh" 2>/dev/null || return 1
  ladder=$(model_ladder "$route" "$2" 2>/dev/null) && [ -n "$ladder" ] || return 1
  while IFS="$tab" read -r _ model runner; do
    [ -n "$model" ] && [ -n "$runner" ] || continue
    v=$(rs_vendor "$runner" "$model") || v=-
    [ -n "$first" ] || first="$model$tab$runner$tab$v"
    if [ "$need" = 1 ] && { [ "$v" = - ] || [ -z "$3" ] || [ "$v" = "$3" ]; }; then continue; fi
    printf '%s\t%s\t%s\t-\n' "$model" "$runner" "$v"; some=1
  done <<<"$ladder"
  [ -n "$first" ] || return 1
  [ "$some" = 1 ] || printf '%s\tsame-vendor\n' "$first"
}

# _rsp_verdict <file> — the word of the last non-blank line when that line is the
#   verdict and nothing else. Nothing when it is not.
_rsp_verdict() {
  LC_ALL=C tr -d '\r' < "$1" 2>/dev/null | awk 'NF { l = $0 } END { print l }' \
    | sed -nE 's/^(VERDICT:|\*\*VERDICT:\*\*) (MERGE-WITH-NOTES|MERGE|BLOCK)[[:space:]]*$/\2/p'
}

# _rsp_blocks <file> — its BLOCK findings, one line each, in the shape that the land
#   lane and the fix round read: `- [BLOCK <class>] ...` at the start of the line.
_rsp_blocks() {
  LC_ALL=C tr -d '\r' < "$1" 2>/dev/null \
    | LC_ALL=C sed -nE '/^[[:space:]]*[-*][[:space:]]+(\*\*)?\[BLOCK[] ]/{ s/^[[:space:]]*[-*][[:space:]]+(\*\*)?/- /; s/\]\*\*/]/; p; }'
}

# _rsp_classes <blocks file> — the classes of those lines, once each, `a,b`. A line
#   with no class word is `untagged`. At most 200 characters, whole words.
_rsp_classes() {
  LC_ALL=C sed -E -e 's/^- \[BLOCK ([A-Za-z0-9-]+)\].*/\1/' -e '/^- /s/.*/untagged/' "$1" | tr '[:upper:]' '[:lower:]' \
    | awk '!seen[$0]++ { n += length($0) + 1; if (n > 201) exit; printf "%s%s", (NR > 1 ? "," : ""), $0 }'
}

# _rsp_judge <answer file> <project> <blocks file> <key> — what the answer says. Sets
#   _RSP_V, writes the BLOCK findings, and rewrites the answer as the review level
#   cap (rl_cap, review.mode) says. rc 1 with _RSP_WHY when it is not a review.
_rsp_judge() {
  local f="$1" rc=0
  : > "$3"
  _RSP_V=$(_rsp_verdict "$f")
  # A postscript after the review: the message of the session that holds it.
  if [ -z "$_RSP_V" ] && [ -s "$f" ] && declare -F lr_pick_review >/dev/null; then
    lr_pick_review "$f" "$4" && _RSP_V=$(_rsp_verdict "$f")
  fi
  if [ -z "$_RSP_V" ]; then
    if [ -s "$f" ]; then _RSP_WHY="the answer has no verdict line"; else _RSP_WHY="the answer is empty"; fi
    return 1
  fi
  _rsp_blocks "$f" > "$3"
  # The prompt's contract: one BLOCK finding makes the verdict BLOCK.
  if [ "$_RSP_V" != BLOCK ] && [ -s "$3" ]; then
    awk '{ a[NR] = $0 } NF { last = NR } END { for (i = 1; i < last; i++) print a[i]; print "VERDICT: BLOCK" }' "$f" > "$f.new" && mv -f "$f.new" "$f" || { _RSP_WHY="the answer could not be rewritten"; return 1; }
    _RSP_V=BLOCK
  fi
  [ "$_RSP_V" = BLOCK ] || return 0
  if command -v rl_cap >/dev/null 2>&1 && cp -f "$f" "$f.keep"; then
    rl_cap "$f" "$2" --approve MERGE-WITH-NOTES --block BLOCK --lens lead >/dev/null 2>&1 || rc=$?
    # A rewrite that no longer reads never replaces the model's BLOCK.
    if [ "$rc" != 0 ] || [ -z "$(_rsp_verdict "$f")" ]; then mv -f "$f.keep" "$f"; fi
    _RSP_V=$(_rsp_verdict "$f"); _rsp_blocks "$f" > "$3"
  fi
  if [ "$_RSP_V" = BLOCK ] && [ ! -s "$3" ]; then _RSP_WHY="the answer is a BLOCK with no finding line"; return 1; fi
  [ "$_RSP_V" = BLOCK ] || : > "$3"
}

# _rsp_fold <report> <lens> <blocks file> — the lens's findings go into the report
#   under `## <Lens> review`, and its verdict becomes BLOCK in the header and on the
#   last line. The text that was there stays.
_rsp_fold() {
  awk -v head="## $(printf '%s' "$2" | awk '{ print toupper(substr($0, 1, 1)) substr($0, 2) }') review" '
    FILENAME == ARGV[1] { b[++k] = $0; next }
    !done && /^- verdict: / { $0 = "- verdict: BLOCK"; done = 1 }
    { a[++n] = $0 } NF { last = n }
    END {
      if (a[last] ~ /^(\*\*)?VERDICT:/) last--
      while (last > 0 && a[last] ~ /^[ \t]*$/) last--
      for (i = 1; i <= last; i++) print a[i]
      printf "\n%s\n\n", head
      for (i = 1; i <= k; i++) print b[i]
      print "\nVERDICT: BLOCK"
    }' "$3" "$1" > "$1.rs.$$" && [ -s "$1.rs.$$" ] && mv -f "$1.rs.$$" "$1"
}

# _rsp_line <report> <text> — the one header line of the lenses, above `- pr body:`
#   (the last header line for its readers).
_rsp_line() {
  RSP_LINE="- specialists (BH-11928): $2" awk '
    !put && /^- specialists \(BH-11928\): / { next }
    !put && /^- pr body: / { print ENVIRON["RSP_LINE"]; put = 1 }
    { print }' "$1" > "$1.rs.$$" && [ -s "$1.rs.$$" ] && mv -f "$1.rs.$$" "$1"
}

# _rsp_stored <row> <blocks file> — the findings of a BLOCK that an earlier run
#   stored, from its artifact. A carried row names the head it was carried from.
#   When the text cannot be read, one line for each class says so.
_rsp_stored() {
  local row="$1" ref q job
  ref=$(jq -r '.verdict_ref // ""' <<<"$row")
  case "$ref" in
    carried:*)
      q=$(jq -r '"repo=\(.repo|@uri)&pr=\(.pr)"' <<<"$row")
      ref=$(JOBS_ALERT=0 _jobs_req GET "/api/review-plan?$q" 2>/dev/null | jq -r --argjson row "$row" '
        def go($all; $r): if $r == null then "" elif (($r.verdict_ref // "") | startswith("carried:") | not) then $r.verdict_ref // ""
          else ($r.verdict_ref[8:]) as $h | go($all; first($all[] | select(.lens == $r.lens and .id < $r.id and (.head_sha | startswith($h)))) // null) end;
        go(.rows; $row)' 2>/dev/null) ;;
  esac
  : > "$2"
  case "$ref" in
    artifact:*/*)
      job="${ref#artifact:}"
      job_artifact_detail "${job#*/}" "${job%%/*}" 2>/dev/null | jq -r '.body // ""' > "$2.body" 2>/dev/null && _rsp_blocks "$2.body" > "$2" ;;
  esac
  [ -s "$2" ] || jq -r '(.block_class // "untagged") | split(",")[] | if . == "untagged" then "[BLOCK]" else "[BLOCK \(.)]" end' <<<"$row" \
    | sed "s|\$| the $(jq -r .lens <<<"$row") review of this change found this; the text of the finding could not be read (${ref:-no reference})|; s/^/- /" > "$2"
}

# _rsp_end <outcome> <why> — ends the claimed run. Reads _rsp_run's locals. rc 1 when
#   the worker did not store it (asked twice): the row stays running, and a later
#   tick may claim it again.
_rsp_end() {
  local body i
  body=$(jq -nc --arg r "$slug" --argjson p "$n" --arg h "$head" --arg l "$lens" --argjson runs "$runs" --arg o "$1" --arg v "$_RSP_V" --arg c "$_RSP_CLS" \
    --arg ref "$ref" --arg m "$model" --arg rn "$runner" --arg vn "$vendor" --argjson usd "${cost:-null}" --arg w "run $runs: $2${refused:+; refused before it: $refused}" --argjson row "$row" '
    def opt(k; x): if x == "" then {} else {(k): x} end;
    {repo:$r, pr:$p, head_sha:$h, lens:$l, runs:$runs, outcome:$o, cost_usd:$usd,
     detail:((($row.detail // "") | sub("(; )?run [0-9]+: .*$"; "")) as $d | (if $d == "" then $w else "\($d[0:600]); \($w)" end)[0:1000])}
    + (if $o == "done" then {verdict:$v} + opt("block_class"; $c) else {} end)
    + opt("verdict_ref"; $ref) + opt("reviewer_model"; $m[0:128]) + opt("reviewer_runner"; $rn[0:64]) + opt("reviewer_vendor"; $vn)') || return 1
  for i in 1 2; do
    if JOBS_ALERT=0 _jobs_req POST /api/review-plan/result "$body" > "$d/res" 2>/dev/null; then return 0; fi
  done
  _rsp_log "$key: lens $lens run $runs: the result ($1) was not stored (HTTP ${JOBS_HTTP:-none})"
  return 1
}

# _rsp_run <lens> <row> — one owed lens: the checks, the claim, the call, the result.
#   Reads rs_settle's locals. rc 0 = it has a verdict (_RSP_V, _RSP_CLS, $d/blocks,
#   _RSP_BY); rc 2 = another run finished it (_RSP_ROW); rc 1 = not finished, _RSP_WHY.
_rsp_run() {
  local lens="$1" row="$2" route r live usd cap spent sum left rc=0 runs="" model="" runner="" vendor="" same="" cost="" ref="" out="$d/out" refused=""
  route=$(rs_route "$lens") || { _RSP_WHY="the lens has no model route"; return 1; }
  left=$((end - SECONDS))
  # Row review.specialists.min_left_s; 300 is its code fallback.
  [ "$left" -ge "$(_rsp_int min_left_s 1 86400 300)" ] || { _RSP_WHY="only ${left} s are left"; return 1; }
  # Still needed: a head that moved or a PR that closed buys nothing.
  GH_REASON=review-lens gh_rest GET "repos/$slug/pulls/$n" > "$d/live" 2>/dev/null || : > "$d/live"
  live=$(jq -r 'if (.state // "open") == "open" then .head.sha // "" else "closed" end' "$d/live" 2>/dev/null)
  if [ "$live" != "$head" ]; then
    case "$live" in "") _RSP_WHY="the live head could not be read" ;; closed) _RSP_WHY="the PR is closed" ;; *) _RSP_WHY="the head moved to ${live:0:12}" ;; esac
    return 1
  fi
  # Rows review.specialists.call_budget_usd (code fallback 3) and usd_cap_day (20).
  usd=$(_rsp_usd call_budget_usd 3); cap=$(_rsp_usd usd_cap_day 20 zero)
  # shellcheck source=bin/lib/llm-gate.sh
  command -v llm_gate_spend_today >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/llm-gate.sh" 2>/dev/null || true
  # The cap is one sum over every lens. One read that fails is not 0: no call.
  sum=0
  while read -r _ r; do
    spent=$(llm_gate_spend_today "$r" 2>/dev/null </dev/null)
    [[ "$spent" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { _RSP_WHY="the spend of today could not be read ($r)"; return 1; }
    sum=$(awk -v a="$sum" -v b="$spent" 'BEGIN { printf "%.10g", a + b }')
  done <<<"$_RSP_ROUTES"
  if awk -v s="$sum" -v u="$usd" -v c="$cap" 'BEGIN { exit !(s + u > c + 0.000001) }'; then
    _RSP_WHY="the day cap: \$$sum spent by all lenses and \$$usd for a call pass \$$cap"; return 1
  fi
  JOBS_ALERT=0 _jobs_req POST /api/review-plan/claim "$(jq -nc --arg r "$slug" --argjson p "$n" --arg h "$head" --arg l "$lens" '{repo:$r, pr:$p, head_sha:$h, lens:$l}')" \
    > "$d/claim" 2>/dev/null || rc=$?
  if [ "$rc" != 0 ]; then
    if [ "$rc" = 9 ] && jq -e '.row.status == "done"' "$d/claim" >/dev/null 2>&1; then _RSP_ROW=$(jq -c .row "$d/claim"); return 2; fi
    _RSP_WHY=$(jq -r '.why // empty' "$d/claim" 2>/dev/null); _RSP_WHY="${_RSP_WHY:-the claim was not answered (HTTP ${JOBS_HTTP:-none})}"
    return 1
  fi
  row=$(jq -c .row "$d/claim"); runs=$(jq -r '.runs // ""' <<<"$row")
  [[ "$runs" =~ ^[1-9][0-9]*$ ]] || { _RSP_WHY="the claim has no run number"; return 1; }
  if ! rs_pick_rung "$lens" "$project" "$(jq -r '.author_vendor // ""' <<<"$row")" "$(jq -r '.vendor_required // 0' <<<"$row")" > "$d/rung"; then
    _RSP_WHY="route $route has no model"; _rsp_end transient "$_RSP_WHY"; return 1
  fi
  # All lenses share $d: a call that writes no file must not leave the answer, model or
  # cost of the lens before it.
  rm -f "$d"/prompt.* "$out".*; : > "$out"
  _rsp_walk "$lens" "$slug" "$n" "$head" "$project" "$runs" "$wt" "$base" "$d/ticket" "$end" "$d" || rc=$?
  refused="$_RSP_REFUSED"
  case "$_RSP_STOP" in
    prompt) _RSP_WHY="no prompt could be built"; _rsp_end failed "$_RSP_WHY"; return 1 ;;
    time) _RSP_WHY="too little time is left after a refused row"; _rsp_end transient "$_RSP_WHY"; return 1 ;;
  esac
  model="$_RSP_M"; runner="$_RSP_R"; vendor="$_RSP_VN"; same="$_RSP_SAME"
  if [ "$rc" = 78 ]; then
    refused=""; _RSP_WHY="no row of the route can run the lens, nothing billed: $_RSP_REFUSED"; _rsp_end failed "$_RSP_WHY"; return 1
  fi
  if [ "$rc" -ge 74 ] && [ "$rc" -le 79 ]; then
    _RSP_WHY="agent-call refused (rc $rc), nothing billed"; _rsp_end transient "$_RSP_WHY"; return 1
  fi
  # Who answered and what it cost, from agent-call. No cost is unknown, never 0.
  [ ! -s "$out.model" ] || model=$(head -n 1 "$out.model" | LC_ALL=C tr -cd '[:print:]')
  [ ! -s "$out.runner" ] || runner=$(head -n 1 "$out.runner" | LC_ALL=C tr -cd '[:print:]')
  vendor=$(rs_vendor "$runner" "$model") || vendor=""
  cost=$(jq -r '.total_cost_usd | numbers | select(. >= 0)' "$out.json" 2>/dev/null)
  # A whole answer counts whatever the rc is: it is paid for.
  if ! _rsp_judge "$out" "$project" "$d/blocks" "$key"; then
    _RSP_V=""
    # A call that ran to its time limit can be billed, so it keeps its attempt.
    if [ "$rc" = 124 ]; then _RSP_WHY="the call hit its time limit ($_RSP_T s)"; _rsp_end failed "$_RSP_WHY"; return 1
    elif command -v lr_rate_limited >/dev/null 2>&1 && lr_rate_limited "$rc" "$out"; then _RSP_WHY="the vendor refused the call for its rate limit"
    else
      if [ "$rc" = 2 ] && grep -q '^AGENT_CALL_REFUSED' "$out" 2>/dev/null; then _RSP_WHY=$(head -n 1 "$out" | LC_ALL=C tr -cd '[:print:]' | cut -c1-200)
      elif [ "$rc" != 0 ]; then _RSP_WHY="$_RSP_WHY (agent-call rc $rc)"; fi
      _rsp_end failed "$_RSP_WHY"; return 1
    fi
    _rsp_end transient "$_RSP_WHY"; return 1
  fi
  _RSP_CLS=$(_rsp_classes "$d/blocks")
  # The findings first: the worker keeps the first 4000 units of a detail (lr_detail).
  if declare -F lr_detail >/dev/null; then
    { [ ! -s "$d/blocks" ] || { cat "$d/blocks"; echo; }; cat "$out"; } > "$d/kept"
    if job_artifact_put "lens_$lens" "$report" "$(lr_detail "$d/kept" "$report" "$_RSP_V")" "$job" 2>/dev/null; then ref="artifact:$job/lens_$lens"
    else _rsp_log "$key: lens $lens run $runs: the answer was not stored as an artifact"; fi
  fi
  _RSP_BY="by $model (${vendor:-unknown vendor}), cost $([ -n "$cost" ] && printf '$%s' "$cost" || echo unknown)$([ "$same" != same-vendor ] || printf ', same-vendor: the route has no other vendor than the author')"
  # The report first: a run that stops here leaves a BLOCK in the report and a row
  # that is claimed again, never a stored BLOCK that no report shows.
  if [ "$_RSP_V" = BLOCK ] && [ "$RS_MODE" = enforce ]; then
    if _rsp_fold "$report" "$lens" "$d/blocks"; then _RSP_FOLDED=1; else _rsp_log "$key: lens $lens: the BLOCK could not be added to $report"; fi
  fi
  if ! _rsp_end done "$_RSP_V"; then _RSP_OPEN=$((_RSP_OPEN + 1)); _RSP_BY="$_RSP_BY, the result was not stored"; fi
  return 0
}

rs_settle() {
  local slug="$1" n="$2" head="$3" project="$4" wt="$5" base="$6" end=$((SECONDS + $7)) job="$8" key="$9" report="${10}" d l row rc
  RS_SUM=""; _RSP_FOLDED=0; _RSP_OPEN=0
  case "$RS_MODE" in shadow|enforce) ;; *) return 1 ;; esac
  [ -s "$report" ] || return 1
  d=$(mktemp -d "${TMPDIR:-/tmp}/review-lens.XXXXXX" 2>/dev/null) || { _RSP_OPEN=1; RS_SUM="no scratch dir"; _rsp_log "$key: review lenses: no scratch dir; none ran"; return 1; }
  printf '%s\n' "$RS_TICKET" > "$d/ticket"; [ -n "$RS_TICKET" ] || : > "$d/ticket"
  for l in $(jq -r '.[] | select(.lens != "router") | .lens' <<<"$RS_ROWS" 2>/dev/null); do
    row=$(jq -c --arg l "$l" 'first(.[] | select(.lens == $l))' <<<"$RS_ROWS")
    _RSP_V=""; _RSP_CLS=""; _RSP_WHY=""; _RSP_BY=""; _RSP_ROW=""; rc=0
    if jq -e '.status == "done"' <<<"$row" >/dev/null 2>&1; then _RSP_ROW="$row"; rc=2; else _rsp_run "$l" "$row" || rc=$?; fi
    if [ "$rc" = 2 ]; then
      _RSP_V=$(jq -r '.verdict // ""' <<<"$_RSP_ROW"); _RSP_CLS=$(jq -r '.block_class // ""' <<<"$_RSP_ROW")
      _RSP_BY="from an earlier run ($(jq -r '.verdict_ref // "no reference"' <<<"$_RSP_ROW"))"
      if [ "$_RSP_V" = BLOCK ] && [ "$RS_MODE" = enforce ]; then
        _rsp_stored "$_RSP_ROW" "$d/blocks"
        if _rsp_fold "$report" "$l" "$d/blocks"; then _RSP_FOLDED=1; else _rsp_log "$key: lens $l: the BLOCK could not be added to $report"; fi
      fi
    fi
    if [ "$rc" = 1 ]; then _RSP_OPEN=$((_RSP_OPEN + 1)); row="$l not finished: $_RSP_WHY"
    else row="$l $_RSP_V${_RSP_CLS:+ ($_RSP_CLS)} $_RSP_BY"; fi
    _rsp_log "$key: lens $row (mode $RS_MODE)"
    RS_SUM="${RS_SUM:+$RS_SUM; }$row"
  done
  rm -rf "$d"
  [ -z "$RS_SUM" ] || _rsp_line "$report" "mode $RS_MODE; $RS_SUM" || _rsp_log "$key: review lenses: no report line written"
  [ "$_RSP_FOLDED" = 1 ]
}

rs_only() {
  local id="$1" job="$2" slug="$3" n="$4" head="$5" project="$6" key="$7" report="$8" hdr="$9" bfp="${10}" base st word src vid rep="$WT.lens" ask=0
  case "$(jq -r '.scope_notes // ""' <<<"${r:-null}" 2>/dev/null)" in *"$RS_ASK_NOTE"*) ask=1 ;; esac
  if [ "$ask" = 0 ]; then
    [ "$RS_MODE" = enforce ] || return 1
    jq -e 'any(.[]; .lens != "router" and (.status != "done" or .verdict == "BLOCK"))' <<<"$RS_ROWS" >/dev/null 2>&1 || return 1
  fi
  # shellcheck source=bin/lib/verdicts.sh
  command -v vd_standing >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/verdicts.sh" 2>/dev/null || return 1
  st=$(vd_standing "$slug" "$n" "$head" 2>/dev/null) || return 1
  IFS=$'\t' read -r word src vid _ <<<"$st"
  case "$src $word" in "lead MERGE"|"lead MERGE-WITH-NOTES") ;; *) return 1 ;; esac
  if [ "$ask" = 1 ] && { [ -z "$RS_MODE" ] || [ "$RS_MODE" = enforce ]; } \
     && ! jq -e 'any(.[]; .lens == "router" and .status == "done")' <<<"$RS_ROWS" >/dev/null 2>&1; then
    _rsp_log "$key: the review plan was asked for and is not stored; left for a later tick, not counted"
    lr_left_running "review plan not stored"; job_update "$job" status=failed; return 0
  fi
  # A box with no clone: the review path says so.
  [ -d "$REPO_DIR/.git" ] || return 1
  _rsp_log "$key: the lead verdict $word stands on ${head:0:12} (row $vid); only the specialist lenses run"
  base=$(jq -r '.base.ref // "main"' "$WT.pr" 2>/dev/null)
  if ! git -C "$REPO_DIR" fetch -q origin "$base" "+refs/pull/$n/head:refs/lead-review/$n" >/dev/null 2>&1; then
    log "checkout of $head for $key failed (fetch); left for the next tick, not counted"
    lr_left_running "fetch failed"; job_update "$job" status=failed; return 0
  fi
  if ! git -C "$REPO_DIR" worktree add -q --detach "$WT" "$head" >/dev/null 2>&1; then
    log "checkout of $head for $key failed"; lr_fail_counted "$id" "$job" "$head" checkout; return 0
  fi
  # The report of that lead verdict when this box holds it, else a short one.
  if [ -f "$report" ] && [ "$(lr_report_title "$report")" = "$hdr" ] && lr_report_body_ok "$report" "$bfp" && [ "$(lr_verdict "$report")" = "$word" ]; then cp -f "$report" "$rep"
  else
    printf '%s%s\n\n- verdict: %s\n- rules pack: not run (lens-only)\n- reviewer model: lens-only\n- pr body: %s\n\nThe lead verdict %s stands on this head (verdict row %s). Only the specialist lenses ran.\n\nVERDICT: %s\n' \
      "${RVLINE:-}" "$hdr" "$word" "$bfp" "$word" "$vid" "$word" > "$rep"
  fi
  if rs_settle "$slug" "$n" "$head" "$project" "$WT" "origin/$base" "$((DEADLINE - SECONDS))" "$job" "$key" "$rep"; then word=BLOCK
  elif [ "$_RSP_OPEN" -gt 0 ]; then
    # No verdict: the standing one stays, and the row is still owed. `failed` would
    # alert a person, and `done` would post the MERGE a second time.
    post_result "$id" "$(jq -nc --arg j "$job" --arg s "$head" --arg d "lens-only: $RS_SUM" '{job_id:$j, head_sha:$s, outcome:"superseded", detail:$d[0:400]}')" || return 0
    # shellcheck disable=SC2034  # the lane reads R
    job_update "$job" status=done; log "$key: lens-only run not finished: $RS_SUM"; R=superseded; return 0
  fi
  cp -f "$rep" "$report.tmp.$$" 2>/dev/null && mv -f "$report.tmp.$$" "$report" || { log "could not write $report"; job_update "$job" status=failed; return 0; }
  # The merge record reads the findings of a BLOCK. A MERGE keeps the row of the first review.
  if [ "$word" = BLOCK ] && command -v rf_record >/dev/null 2>&1; then rf_record "$slug" "$head" BLOCK "$report"; fi
  finish_done "$id" "$job" "$head" "$word" "$report" lens-only "host suite: not run (lens-only)" "$key"
  return 0
}

# Run, not sourced: the one verb is `replay` (rs_replay).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  if [ "${1:-}" != replay ] || [ $# -lt 5 ] || [ $# -gt 6 ]; then echo "usage: bash bin/lib/review-specialists.sh replay <worktree> <base> <head> <project> [<lens>]" >&2; exit 2; fi
  HARNESS="${HARNESS:-$(cd "${BASH_SOURCE[0]%/*}/../.." && pwd)}"; export HARNESS
  # shellcheck source=/dev/null
  { . "$HARNESS/bin/lib/env-path.sh" && set -a && . "$(harness_env_dir "$HARNESS")/global.env"; set +a; } 2>/dev/null
  # shellcheck source=/dev/null
  . "$HARNESS/bin/jobs-client.sh" || exit 1
  shift; rs_replay "$@"; exit
fi
