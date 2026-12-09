# shellcheck shell=bash
# bin/merge-conductor.d/bh-11379-closed-reoffer.sh - A PR CLOSED WITHOUT A MERGE
# WHILE ITS TICKET IS OPEN: RELEASE THE LEASE AND RE-OFFER THE TICKET (BH-11379
# W3, #9557 item 8). Sourced by bin/merge-conductor.sh (the BH-7453 fragment
# block). It defines functions only.
#
# THE DEFECT. The closed-unmerged settle (tick_project, fragment 5200 of
# config/merge-conductor.d/) wrote `CLOSED closed-unmerged-issue-open` and sent
# one alert "rebuild or close the issue". Nothing released the custody lease and
# nothing put the ticket back in the queue, so the ticket waited on a person.
#
#   mc_closed_reoffer <project> <slug> <num> <record-dir-or-empty> <branch> [open-nums]
#     rc 0  handled: re-offered, superseded or guard-closed (or done on an
#           earlier tick). The caller sends no alert.
#     rc 1  not handled: the knob is 0, no ticket key, a read or write
#           failed, the harness closed the PR itself (step 0), or another
#           writer took the custody lease first (release rc 9). The caller
#           sends today's alert. No attempt row is written, no queue line.
#   Once per PR: the attempt row `closedreoffer <slug>#<num> <KEY>` (writer
#   mc_attempt_put, reader mc_attempt_has), written LAST, after every write it
#   stands for returned rc 0.
#   The decision, in this order:
#   0. THE HARNESS CLOSED IT ITSELF: no re-offer, rc 1 (today's path, the
#      alert only). "ABANDONED is final" (br_abandon) and a resolver rebuild or
#      re-plan already owns the ticket, so a re-offer is a second paid build.
#      Evidence, any one: the conductor row was ABANDONED before this
#      transition (env MC_CLOSED_PREV_STATE, set by fragment 5200); the record
#      holds .blocked-resolver-abandoned or .blocked-resolver-superseded; a PR
#      comment is a bin/blocked-resolver.sh close ("Abandoned by
#      `bin/blocked-resolver.sh`", "Closing this PR because … says ABANDON",
#      "Superseded by a fresh build", "Superseded by #<n>"). An unread closer
#      (MC_CLOSER_TXT "closer unread …") is rc 1 too: unread is not "none".
#   1. The closer note (mc_closer_note, MC_CLOSER_TXT) names a successor PR of
#      the same repo that is open (in <open-nums>, else one pulls/<n> read),
#      or another open PR's head branch names the same ticket key (env
#      MC_OPEN_HEADS, lines `<num> TAB <branch>`, set by fragment 5200):
#      no re-offer. A custody row owned by a lane gets `next wait --state
#      pr_open --pr <successor>` (best effort). Log CLOSED_SUPERSEDED.
#   2. A comment on the PR is a close by bin/pr-owner-sweep.sh's duplicate or
#      done-ticket guard ("Closing this one:" with the `_bin/pr-owner-sweep.sh`
#      footer): custody settle `closed` with that reason, no re-offer. Log
#      CLOSED_GUARD. An unreadable comment list is rc 1 (unread is not "none").
#   3. Else: a custody row owned by a lane is released to the custodian with
#      next_action `reoffer` and deadline now, then bin/queue-line-put.sh writes
#      the ticket's queue line. Log CLOSED_REOFFERED. Release rc 9 (another
#      writer took the row first, for example a live rebuild lane) is rc 1 with
#      no queue line: the ticket is held, so a re-offer could start a second
#      build.
#   A custody row owned by the custodian is not touched: the worker refuses
#   `custodian` as a lane name (custody.js laneOf), so `next` as custodian
#   cannot be sent. The queue line is the re-offer.
#
# Knob MC_CLOSED_REOFFER (row lane.merge-conductor.mc_closed_reoffer, catalog/
# lanes.d/merge-conductor.knobs.d/MC_CLOSED_REOFFER.json). Default 1. 0 = the
# path before BH-11379: the alert only.
# Knob MC_CLOSED_REOFFER_COMMENTS (MC_CLOSED_REOFFER_COMMENTS.json beside it),
# default 1000: the comments step 0 reads for the resolver's close comment.
# Test: tests/mc-closed-unmerged-reoffer.bh-11379-test.sh.

# The custody client, when the conductor did not load it. _jobs_req comes from
# bin/jobs-client.sh, which the conductor sources.
if ! declare -F custody_row >/dev/null 2>&1 && [ -r "$H/bin/lib/jobs/custody.sh" ]; then
  # shellcheck source=bin/lib/jobs/custody.sh
  . "$H/bin/lib/jobs/custody.sh" 2>/dev/null
fi

# _mc_cro_key <record-dir-or-empty> <branch> — the ticket KEY, upper case.
#   The record dir is <project>-<KEY>-<stamp> (pool-<...> too); the branch is
#   ticket/<key> or agent/<KEY>. Empty when neither names a key.
_mc_cro_key() {
  local b k=""
  if [ -n "$1" ]; then
    b=$(basename "$1")
    k=$(sed -nE 's/^(pool-)?.*-([A-Za-z]+-[0-9]+)-[0-9]+$/\2/p' <<<"$b")
  fi
  if [ -z "$k" ]; then
    k=$(sed -nE 's#^(ticket|agent)/([A-Za-z]+-[0-9]+)([^0-9].*)?$#\2#p' <<<"$2")
  fi
  printf '%s' "${k^^}"
}

# _mc_cro_meta <record-dir-or-empty> <field> — the ticket id, size or kind from
#   the build record, with the fallbacks bin/queue-line-put.sh accepts.
_mc_cro_meta() {
  local rec="$1" v=""
  case "$2" in
    tid)  [ -n "$rec" ] && v=$(jq -r '.ticket_id // empty' "$rec/job.json" 2>/dev/null)
          case "$v" in ''|*[[:space:]=]*) v="" ;; esac ;;
    size) [ -n "$rec" ] && v=$(sed -nE 's/^SIZE: (S|M|L|XL)[[:space:]]*$/\1/p' "$rec/plan.md" 2>/dev/null | tail -1)
          [ -n "$v" ] || v=M ;;
    kind) [ -n "$rec" ] && v=$(sed -nE 's/^KIND: (bug|feature|copy|migration|infra)[[:space:]]*$/\1/p' "$rec/kind.txt" 2>/dev/null | tail -1)
          [ -n "$v" ] || v=feature ;;
  esac
  printf '%s' "$v"
}

# _mc_cro_owner <project> <KEY> — the lane that owns the custody row, on stdout.
#   rc 0 with a lane name (an open row whose owner is a lane), rc 0 with nothing
#   (no row, a settled row, or the custodian owns it), rc 1 unreadable.
_mc_cro_owner() {
  local body rc=0 o
  declare -F custody_row >/dev/null 2>&1 || return 1
  body=$(custody_row "$1" "$2" 2>/dev/null) || rc=$?
  case "$rc" in 0) ;; 2) return 0 ;; *) return 1 ;; esac
  jq -e '.row | type == "object"' >/dev/null 2>&1 <<<"$body" || return 1
  o=$(jq -r 'if .row.settled_at != null then "" else (.row.owner_lane // "") end' <<<"$body" 2>/dev/null) || return 1
  [ "$o" = custodian ] && o=""
  printf '%s' "$o"
}

mc_closed_reoffer() {
  local p="$1" slug="$2" num="$3" rec="${4:-}" br="${5:-}" open=" ${6:-} "
  local key line succ="" sn="" sst="" sb="" owner rc body tid size kind out ev why="" ob onum
  [ "${MC_CLOSED_REOFFER:-1}" = 1 ] || return 1
  key=$(_mc_cro_key "$rec" "$br")
  if [ -z "$key" ]; then
    mc_log "$slug#$num CLOSED_REOFFER skipped: no ticket key in record '${rec:--}' or branch '${br:--}' (BH-11379)"
    return 1
  fi
  line="closedreoffer $slug#$num $key"
  if mc_attempt_has "$line"; then
    mc_log "$slug#$num CLOSED_REOFFER already done for $key (BH-11379)"
    return 0
  fi

  # 0. The harness closed this PR itself. The comments are read here once;
  #    step 2 reads the same list.
  case "${MC_CLOSER_TXT:-}" in
    "closer unread"*)
      mc_log "$slug#$num CLOSED_REOFFER skipped: the closer is unread (${MC_CLOSER_TXT}) (BH-11379)"
      return 1 ;;
  esac
  rc=0; body=$(mc_issue_comments_read "$slug" "$num" "${MC_CLOSED_REOFFER_COMMENTS:-1000}" 2>/dev/null) || rc=$?
  if [ "$rc" != 0 ] || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$body"; then
    mc_log "$slug#$num CLOSED_REOFFER skipped: the PR's comments are unread (rc $rc) (BH-11379)"
    return 1
  fi
  if [ "${MC_CLOSED_PREV_STATE:-}" = ABANDONED ]; then
    why="the conductor row was ABANDONED"
  elif [ -n "$rec" ] && [ -e "$rec/.blocked-resolver-abandoned" ]; then
    why="the record holds .blocked-resolver-abandoned"
  elif [ -n "$rec" ] && [ -e "$rec/.blocked-resolver-superseded" ]; then
    why="the record holds .blocked-resolver-superseded"
  else
    ev=$(jq -r '[.[]? | (.body // "") | select(
                  startswith("Abandoned by `bin/blocked-resolver.sh`")
                  or (startswith("Closing this PR because") and (split("\n")[0] | contains("says ABANDON")))
                  or startswith("Superseded by a fresh build")
                  or test("^Superseded by #[0-9]+"))]
               | (last // "") | (split("\n")[0] // "") | .[0:120]' <<<"$body" 2>/dev/null)
    [ -n "$ev" ] && why="a blocked-resolver close: $ev"
  fi
  if [ -n "$why" ]; then
    mc_log "$slug#$num CLOSED_REOFFER declined for $key: $why — the resolver owns this ticket, no re-offer (BH-11379)"
    return 1
  fi

  # 1. An open successor PR: the ticket is being worked. No re-offer.
  if [[ "${MC_CLOSER_TXT:-}" =~ successor\ https://github\.com/([^/[:space:]]+/[^/[:space:]]+)/pull/([0-9]+) ]] \
     && [ "${BASH_REMATCH[1],,}" = "${slug,,}" ] && [ "${BASH_REMATCH[2]}" != "$num" ]; then
    succ="${BASH_REMATCH[0]#successor }"; sn="${BASH_REMATCH[2]}"
    if [[ "$open" == *" $sn "* ]]; then
      sst=OPEN
    else
      rc=0; sb=$(mc_rest_pr_json "$slug" "$sn" 2>/dev/null) || rc=$?
      if [ "$rc" != 0 ]; then
        mc_log "$slug#$num CLOSED_REOFFER skipped: successor #$sn unread (rc $rc) (BH-11379)"
        return 1
      fi
      sst=$(jq -r '.STATE // .state // "" | ascii_upcase' <<<"$sb" 2>/dev/null)
    fi
  fi
  # 1b. No open successor in the closer note: another open PR whose head
  #     branch names the same ticket key is a successor too.
  if [ "$sst" != OPEN ] && [ -n "${MC_OPEN_HEADS:-}" ]; then
    while IFS=$'\t' read -r onum ob; do
      case "$onum" in ''|*[!0-9]*) continue ;; esac
      [ "$onum" != "$num" ] || continue
      if [ "$(_mc_cro_key "" "$ob")" = "$key" ]; then sn="$onum"; sst=OPEN; break; fi
    done <<<"$MC_OPEN_HEADS"
  fi
  if [ -n "$sn" ]; then
    if [ "$sst" = OPEN ]; then
      owner=$(_mc_cro_owner "$p" "$key") || owner=""
      if [ -n "$owner" ]; then
        custody_next "$p" "$key" "$owner" wait --state pr_open --pr "$sn" \
          --evidence "closed-unmerged $slug#$num; successor #$sn open" >/dev/null 2>&1 \
          || mc_log "$slug#$num custody next for $key (successor #$sn) answered rc $? (BH-11379)"
      fi
      mc_attempt_put "$line"
      mc_log "$slug#$num CLOSED_SUPERSEDED $key successor=#$sn open — not re-offered (BH-11379)"
      return 0
    fi
  fi

  # 2. A guard close by bin/pr-owner-sweep.sh: the ticket shipped or another PR
  #    owns it. Settle the custody row closed; no re-offer. (The comment list
  #    is the one step 0 read.)
  ev=$(jq -r '[.[]? | (.body // "") | select(contains("_bin/pr-owner-sweep.sh") and startswith("Closing this one:"))]
             | (last // "") | (split("\n")[0] // "") | .[0:200]' <<<"$body" 2>/dev/null)
  if [ -n "$ev" ]; then
    rc=0; custody_settle "$p" "$key" merge-conductor closed --evidence "closed-unmerged guard $slug#$num: $ev" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0|2) ;;
      *) mc_log "$slug#$num CLOSED_GUARD not recorded: custody settle for $key answered rc $rc (BH-11379)"; return 1 ;;
    esac
    mc_attempt_put "$line"
    mc_log "$slug#$num CLOSED_GUARD $key — custody settled closed: $ev (BH-11379)"
    return 0
  fi

  # 3. Release the lease and re-offer: custody first, the queue line second,
  #    the attempt row last.
  owner=$(_mc_cro_owner "$p" "$key") || {
    mc_log "$slug#$num CLOSED_REOFFER skipped: the custody row of $key is unread (BH-11379)"
    return 1
  }
  if [ -n "$owner" ]; then
    rc=0; custody_release "$p" "$key" "$owner" reoffer --deadline-min 0 \
      --evidence "closed-unmerged $slug#$num, issue open" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0|2) ;;
      9) mc_log "$slug#$num CLOSED_REOFFER declined: another writer holds the custody lease of $key (release by $owner rc 9) — no re-offer (BH-11379)"; return 1 ;;
      *) mc_log "$slug#$num CLOSED_REOFFER skipped: custody release of $key by $owner answered rc $rc (BH-11379)"; return 1 ;;
    esac
  fi
  tid=$(_mc_cro_meta "$rec" tid)
  [ -n "$tid" ] || tid=$(mc_issue_of "$rec" "$br" 2>/dev/null)
  [ -n "$tid" ] || tid=-
  size=$(_mc_cro_meta "$rec" size); kind=$(_mc_cro_meta "$rec" kind)
  rc=0; out=$("$MC_H/bin/queue-line-put.sh" "$p" "$key" "$tid" "$size" "$kind" \
    "closed-unmerged: $slug#$num closed without a merge, issue open; re-offered (BH-11379)" 2>&1 9>&-) || rc=$?
  if [ "$rc" != 0 ]; then
    mc_log "$slug#$num CLOSED_REOFFER failed: queue-line-put.sh rc $rc: $(head -1 <<<"$out") (BH-11379)"
    return 1
  fi
  mc_attempt_put "$line"
  mc_log "$slug#$num CLOSED_REOFFERED $key${owner:+ lease released by $owner} — $(head -1 <<<"$out") (BH-11379)"
  return 0
}
