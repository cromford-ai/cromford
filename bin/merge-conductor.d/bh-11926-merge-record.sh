# shellcheck shell=bash
# bin/merge-conductor.d/bh-11926-merge-record.sh — BH-11926: the merge record in
# the conductor. Sourced by bin/merge-conductor.sh (the BH-7453 fragment
# block); functions only. The record is built by bin/lib/merge-record.sh.
#
# mc_mrec_gate <merge|hold>   per READY head. `merge`: after the block gate,
#   before the enqueue. `hold`: in the arm where the block gate refused.
#   Reads the pr_worker's globals KEY HEAD SLUG NUM P URL PBASE.
#     off      rc 0, nothing is read
#     shadow   rc 0 always; one record per (head, live word)
#     enforce  rc 1 when the record says no-merge or could not be written; the
#              caller returns, the row stays READY and the next tick asks again.
#              A held head takes no merge budget
#     hold     (the mode can not be read, and the last copy says enforce) rc 1
#   In enforce and hold it marks its answer for this tick (ae_mark mrec-ok or
#   mrec-no), so the comment path below does not collect the record again.
# mc_mrec_ae_gate   the same gate for the other enqueue path, the
#   `@mergifyio queue` comment (_ae_offer, bin/lib/autoenqueue.sh). Reads AE_KEY
#   AE_HEAD AE_SLUG AE_NUM AE_P AE_URL AE_PBASE AE_EXTERNAL. rc 1 = no comment.
#   A conductor row takes the answer of its worker when there is one this tick.
#   An external row (xe_project) has no worker, so it is always asked here.
# mc_mrec_settle <slug>   once per project tick: builds `pending` rows again
#   when their test-proof run finished, or after merge_record.settle_every_s;
#   sends the next run after one that could not finish. After the last run, or
#   merge_record.settle_max_h, the row gets its final status. Always rc 0.
#
# Attempts marks (mc_attempt_put). A mark is a pr_attempts row when the flag
# pr-state-rows is up, and the worker cuts all after KEY at 64 characters
# (worker/jobs/src/routes/pr-state.js). So a mark has room for the head and 23
# characters; the merge base is in the record (`base`), not in a mark.
#   mrrec KEY HEAD <live>                    the record of this live word is written
#   mrproof KEY HEAD <n> <check_id>          run n is in the checks queue
#   mrspent KEY HEAD                         the alert for spent runs was sent

# shellcheck source=bin/lib/merge-record.sh
[ -r "${H:-}/bin/lib/merge-record.sh" ] && . "$H/bin/lib/merge-record.sh"
# shellcheck source=bin/lib/verdicts.sh
command -v vd_standing >/dev/null 2>&1 || { [ -r "${H:-}/bin/lib/verdicts.sh" ] && . "$H/bin/lib/verdicts.sh"; }

# _mc_mrec_running <check-id> — rc 0 when that run is queued or running now.
_mc_mrec_running() {
  local s
  s=$(JOBS_ALERT=0 _jobs_req GET "/api/checks/$1" 2>/dev/null | jq -r '.status // empty' 2>/dev/null)
  [ "$s" = queued ] || [ "$s" = running ]
}

# _mc_mrec_proof <dir> <key> <head> <project> — the evidence is in <dir>, the
# record in <dir>/rec. Sends run 1, or the next one after a run that could not
# finish. A record that a failed gate already decides needs no run. rc 0 = the
# last run is spent; rc 1 = not spent.
_mc_mrec_proof() {
  local d="$1" base n id max
  jq -e '(.gates | any(.id == "test-proof" and .result == "could-not-run")) and (.gates | all(.result != "fail"))' "$d/rec" >/dev/null 2>&1 || return 1
  base=$(jq -r '.base // empty' "$d/rec")
  read -r n id <<<"$(mc_attempt_tail mrproof "$2" "$3" last)"
  if [ -z "$id" ]; then
    n=0
  else
    # Only a run that is known to be over is followed by the next one.
    jq -e '.status | type == "string" and . != "queued" and . != "running"' "$d/check.json" >/dev/null 2>&1 || return 1
    max=$(mr_knob proof_tries_max); [ "$n" -lt "$max" ] || return 0
  fi
  n=$((n + 1))
  id=$(mr_proof_send "$4" "$base" "$3" "$n") || return 1
  mc_attempt_put "mrproof $2 $3 $n $id"
  mc_log "$2 merge record: test-proof run $n is check $id on ${3:0:12}"
  return 1
}

# _mc_mrec_build <dir> <slug> <num> <head> <live> [base] — collect and build
# <dir>/rec. [base] is the merge base of an earlier record of this head: after
# the merge, a compare from main does not give it. Not given, and a run was
# sent: it is read from that record, so one failed compare does not lose it.
_mc_mrec_build() {
  local id base="${6:-}"
  read -r _ id <<<"$(mc_attempt_tail mrproof "$2#$3" "$4" last)"
  [ -n "$base" ] || [ -z "$id" ] || base=$(JOBS_ALERT=0 _jobs_req GET "/api/ledger?kind=merge_record&key=$(_mr_uri "$2#$3@$4")" 2>/dev/null \
    | jq -r '.ledger.detail | fromjson | .base // empty' 2>/dev/null)
  MR_PBASE="${PBASE:-main}" mr_collect "$1" "$2" "$3" "$4" "$5" "$id" "$base"
  mr_build "$1" > "$1/rec" 2>/dev/null && [ -s "$1/rec" ]
}

mc_mrec_gate() {
  local live="$1" mode d rc=0
  command -v mr_mode >/dev/null 2>&1 || return 0
  mode=$(mr_mode "$SLUG")
  case "$mode" in
    off) return 0 ;;
    hold)
      [ "$live" = merge ] || return 0
      _mc_mrec_mark mrec-no
      mc_ready_why "$KEY" "$HEAD" merge-record "the merge record mode can not be read and its last copy says enforce: nothing merges until it can be read"
      return 1 ;;
  esac
  mc_step merge-record
  if [ "$mode" = shadow ] || [ "$live" = hold ]; then
    mc_attempt_has "mrrec $KEY $HEAD $live" 2>/dev/null && return 0
  fi
  if d=$(mktemp -d "${TMPDIR:-/tmp}/mrec.XXXXXX"); then
    _mc_mrec_gate_in "$d" "$mode" "$live" || rc=1
    rm -rf "${d:?}"
  else rc=1; fi
  [ "$mode" = enforce ] || return 0
  if [ "$live" = merge ]; then
    if [ "$rc" = 0 ]; then _mc_mrec_mark mrec-ok; else _mc_mrec_mark mrec-no; fi
  fi
  return "$rc"
}

# _mc_mrec_mark <mrec-ok|mrec-no> — the answer of this tick for mc_mrec_ae_gate.
_mc_mrec_mark() { command -v ae_mark >/dev/null 2>&1 && ae_mark "$P" "$1" "$KEY" "$HEAD"; return 0; }

mc_mrec_ae_gate() {
  local KEY="$AE_KEY" HEAD="$AE_HEAD" SLUG="$AE_SLUG" NUM="$AE_NUM" P="$AE_P" URL="$AE_URL" PBASE="$AE_PBASE"
  if [ "${AE_EXTERNAL:-0}" != 1 ]; then
    _ae_marked "$P" mrec-no "$KEY" "$HEAD" && return 1
    _ae_marked "$P" mrec-ok "$KEY" "$HEAD" && return 0
  fi
  mc_mrec_gate merge
}

# _mc_mrec_gate_in <dir> <shadow|enforce> <merge|hold> — rc 1 = held.
_mc_mrec_gate_in() {
  local d="$1" mode="$2" live="$3" final=0 id dec why
  if [ "$mode" = enforce ] && [ "$live" = merge ] && mc_attempt_has "mrrec $KEY $HEAD merge" 2>/dev/null; then
    read -r _ id <<<"$(mc_attempt_tail mrproof "$KEY" "$HEAD" last)"
    # Nothing can say merge while the run is open, so no other read is made.
    if [ -n "$id" ] && _mc_mrec_running "$id"; then
      mc_ready_why "$KEY" "$HEAD" merge-record "the merge record waits for test-proof (check $id)"; return 1
    fi
  fi
  if ! _mc_mrec_build "$d" "$SLUG" "$NUM" "$HEAD" "$live"; then
    mc_log "$KEY merge record: not built for ${HEAD:0:12}"
    _mc_mrec_why "$mode" "$live" "the merge record could not be built"; return 1
  fi
  _mc_mrec_proof "$d" "$KEY" "$HEAD" "$P" && final=1
  dec=$(jq -r .decision "$d/rec"); why=$(jq -r '.blockers | join(", ")' "$d/rec")
  # In enforce a no-merge record is what the conductor does: it holds.
  if [ "$mode" = enforce ] && [ "$dec" != merge ]; then
    jq -c '.live = "hold"' "$d/rec" > "$d/rec.n" && mv -f "$d/rec.n" "$d/rec"
  fi
  if mr_put "$d/rec" "$(mr_status "$d/rec" "$final")"; then
    mc_attempt_has "mrrec $KEY $HEAD $live" 2>/dev/null || mc_attempt_put "mrrec $KEY $HEAD $live"
  else
    _mc_mrec_why "$mode" "$live" "the merge record could not be written"; return 1
  fi
  [ "$dec" != merge ] || return 0
  _mc_mrec_why "$mode" "$live" "the merge record says no-merge: $why"
  [ "$final" = 1 ] && [ "$mode" = enforce ] && [ "$live" = merge ] && _mc_mrec_spent "$why"
  return 1
}

# _mc_mrec_why <mode> <live> <text> — the READY note, where the record holds.
_mc_mrec_why() {
  [ "$1" = enforce ] && [ "$2" = merge ] || return 0
  mc_ready_why "$KEY" "$HEAD" merge-record "$3"
}

# _mc_mrec_spent <blockers> — one warn alert per head whose runs are used up.
_mc_mrec_spent() {
  mc_attempt_has "mrspent $KEY $HEAD" 2>/dev/null && return 0
  mc_attempt_put "mrspent $KEY $HEAD"
  [ -x "$MC_H/bin/lane-alert.sh" ] || return 0
  "$MC_H/bin/lane-alert.sh" --severity warn --id "merge-record:$KEY:${HEAD:0:12}" merge-conductor \
    "$KEY is held: every test-proof run of its head ended with no answer. Blockers: $1. Read it with bin/merge-record.sh show '$KEY@$HEAD'. PR: $URL" >/dev/null 2>&1 || true
}

mc_mrec_settle() {
  local slug="$1" rows n batch now i=0 key created updated live base
  command -v mr_mode >/dev/null 2>&1 || return 0
  case "$(mr_mode "$slug")" in shadow|enforce) ;; *) return 0 ;; esac
  # The list has the pending rows of every repo; idx_ledgers_kind_status_updated.
  rows=$(JOBS_ALERT=0 _jobs_req GET "/api/ledger?kind=merge_record&status=pending&limit=1000" 2>/dev/null) || return 0
  rows=$(jq -r --arg r "$slug#" '[.ledgers[]? | select(.key | startswith($r))] | sort_by(.updated_at, .key)[]
    | (.detail // "" | try fromjson catch {}) as $d
    | [.key, (.created_at | fromdate? // 0), (.updated_at | fromdate? // 0), ($d.live // "hold"), ($d.base // "-")] | @tsv' <<<"$rows" 2>/dev/null)
  [ -n "$rows" ] || return 0
  n=$(grep -c . <<<"$rows"); batch=$(mr_knob settle_batch); now=$(mc_now)
  # More rows than one batch: each minute starts at another place in the list.
  if [ "$n" -gt "$batch" ]; then
    i=$(( now / 60 * batch % n ))
    rows=$(awk -v s="$i" -v b="$batch" '{l[NR-1]=$0} END{for (k=0; k<b; k++) print l[(s+k)%NR]}' <<<"$rows")
  fi
  while IFS=$'\t' read -r key created updated live base; do
    _mc_mrec_settle_one "$slug" "$key" "$created" "$updated" "$live" "$now" "$base" </dev/null
  done <<<"$rows"
  return 0
}

# _mc_mrec_settle_one <slug> <key> <created> <updated> <live> <now> <base|->
_mc_mrec_settle_one() {
  local pr="${2%@*}" head="${2##*@}" d id st fin=0 final=0 ck
  [[ "$head" =~ ^[0-9a-f]{40}$ && "${pr##*#}" =~ ^[0-9]+$ ]] || return 0
  [ $(( $6 - $3 )) -lt $(( $(mr_knob settle_max_h) * 3600 )) ] || final=1
  if [ "$final" = 0 ] && [ $(( $6 - $4 )) -lt "$(mr_knob settle_every_s)" ]; then
    # A young row costs one worker read: it is built again when its run is over.
    read -r _ id <<<"$(mc_attempt_tail mrproof "$pr" "$head" last)"
    [ -n "$id" ] || return 0
    ck=$(JOBS_ALERT=0 _jobs_req GET "/api/checks/$id" 2>/dev/null) || return 0
    IFS=$'\t' read -r st fin <<<"$(jq -r '[.status // "queued", (.finished_at // "" | fromdate? // 0)] | @tsv' <<<"$ck" 2>/dev/null)"
    case "$st" in ''|queued|running) return 0 ;; esac
    [ "${fin:-0}" -ge "$4" ] || return 0
  fi
  d=$(mktemp -d "${TMPDIR:-/tmp}/mrec.XXXXXX") || return 0
  if _mc_mrec_build "$d" "$1" "${pr##*#}" "$head" "$5" "${7#-}"; then
    [ "$final" = 1 ] || { _mc_mrec_proof "$d" "$pr" "$head" "$P" && final=1; }
    mr_put "$d/rec" "$(mr_status "$d/rec" "$final")" || true
  fi
  rm -rf "${d:?}"
  return 0
}
