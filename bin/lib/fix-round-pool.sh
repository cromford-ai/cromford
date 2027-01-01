# shellcheck shell=bash
# bin/lib/fix-round-pool.sh — BH-8065: a blocked-resolver fix round placed on
# the Fly pool. Sourced by bin/fix-round-claim.sh, never run. Defines functions
# only; nothing runs and nothing is written on source.
#
# WHY. The hub queues a fix round for the project box (fix_round_jobs), and
# bin/fix-round-claim.sh on that box runs `blocked-resolver.sh --fix-here`.
# On box-project-6-os-1 that round died with rc 137 (SIGKILL). Builds, rebases
# and lead reviews of that project already run on the Fly pool.
#
# THE ROW. lane_placement.blocked-resolver-fix.<project> (the project row only:
# a lane row or the default row never moves a round). The project must be
# pool-routed (queue_routing_facts = pool|0), because only bin/fly-pool.sh runs
# an FXR- row. frp_placed answers:
#   row fly (trimmed, any case) + pool|0           the pool
#   row fly + any other routing                    the box, one log line
#   any other row value (box, box:<name>, hub, '') the box: an explicit row wins
#   no row (BH-10089) + pool|0 + FIX_ROUND_POOL_DEFAULT=1
#                                                  the pool, one log line
#   no row + another routing, the knob not 1, a hub_only row,
#   a settings outage, a name that is no settings key part   the box
# KILL KNOBS: the project row box (one project);
# lane.fix-round-claim.FIX_ROUND_POOL_DEFAULT=0 (the default, fleet-wide).
#
# THE ROW KIND. The box still CLAIMS the fix_round_jobs row; it then puts ONE
# build_queue row and runs nothing here:
#   key   FXR-<id>-<ck8>   target fly, ticket_id <id>. <ck8> is the first 8 hex
#                          of sha256(cap_key). Two dashes: no ticket key shape
#                          ([A-Z]+-[0-9]+, project-3 TK-<n>) matches it.
#         FXR-<id>-<ck8>-r<n>  the same round re-offered n > 0 times after a
#                          timeout (BH-9906, frp_key). The hub mapping
#                          (bin/lib/queue-row-job.sh _qrj_fixround) accepts
#                          both forms (BH-10115). A meta it refuses closes the
#                          pool row failed AND posts one setup-blocked finish
#                          as the meta's box, so the row is not left claimed.
#   meta  {kind:"fixround", id, box, project, cap_key, attempt, by[, url]}
#         url is the PR of the round, https://github.com/<owner>/<repo>/pull/<n>.
#         The pool reads its state before it starts a machine (BH-12116). A
#         value of another form is not stored, and the round is queued without it.
# Identity only: args and record_in (up to 256 KB) stay in the fix_round_jobs
# row, and the worker cuts meta at 4000 chars. bin/lib/queue-row-job.sh carries
# it to job.json as `fixround`, fly/builder-runner.sh run_fixround_job runs
# `bin/fix-round-claim.sh --run-pool <id> <box> <project> <cap_key>`, which reads
# the row again, runs the round and posts the finish as <box>.
#
# ONE ROUND, NEVER A LOCAL RUN AFTER FLY. Before a put, one read of the pool row:
#   none            put, attempt 0                              FRP_WORD=queued
#   queued|claimed  a machine has it or will: nothing           FRP_WORD=inflight
#   done|failed     the pool ran (or tried) it and no finish landed: the caller
#                   finishes the fix row setup-blocked, no second round
#                                                               FRP_WORD=ran
#   unreadable, another status, or the put fails: nothing here, the row stays
#                   claimed, the stale re-offer comes back      FRP_WORD=deferred
# A pool row that may be a live machine is never answered with a local run.
#
#   frp_key <id> <cap_key> [<requeues>]
#                              prints FXR-<id>-<ck8>, or FXR-<id>-<ck8>-r<n> for
#                              a row the runner re-offered n > 0 times after a
#                              timeout (BH-9906; a stale re-offer keeps n, so it
#                              keeps its key and its "no second round" guard)
#   frp_placed <project>       rc 0 when the project's fix rounds go to the pool.
#                              Sets FRP_WHY (the reason, for the wait alert).
#                              One settings read set a project a process (cached).
#   frp_put <id> <box> <project> <cap_key> <attempt> [<requeues>] [<pr-url>]
#                              the read and the put above. Sets FRP_WORD, FRP_KEY,
#                              and for `ran` FRP_ST and FRP_REASON. rc 0 for every
#                              word but deferred.
# Log: the caller's frc_log. The root is never read here.

# -g: bin/lib/fix-round-wait.sh may source this lib inside a function.
declare -gA _FRP_PLACE=() _FRP_WHY=()

_frp_log() { if command -v frc_log >/dev/null 2>&1; then frc_log "$*"; else printf '%s\n' "$*" >&2; fi; }

frp_key() {
  local ck8 n="${3:-0}"
  ck8=$(printf '%s' "${2:-}" | sha256sum 2>/dev/null | cut -c1-8)
  [ "${#ck8}" = 8 ] || return 1
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  # A row re-offered after a timeout (BH-9906) is a new pool round: its own key.
  if [ "$n" -gt 0 ]; then printf 'FXR-%s-%s-r%s' "${1:-}" "$ck8" "$n"; else printf 'FXR-%s-%s' "${1:-}" "$ck8"; fi
}

frp_placed() {
  local p="${1:-}" f v rc key k
  FRP_WHY=""
  [ -n "$p" ] || return 1
  if [ -z "${_FRP_PLACE[$p]+x}" ]; then
    _FRP_PLACE[$p]=0; _FRP_WHY[$p]="bin/lib/lane-placement.sh not loaded"
    key="lane_placement.blocked-resolver-fix.$p"
    if command -v lp_decide >/dev/null 2>&1; then
      lp_decide blocked-resolver-fix "$p"
      if [ "$LP_PLACE" = fly ] && [ "$LP_WHY" = "$key=fly" ]; then
        f=$(queue_routing_facts "$p" 2>/dev/null)
        if [ "$f" = "pool|0" ]; then
          _FRP_PLACE[$p]=1; _FRP_WHY[$p]="$LP_WHY"
        else
          _FRP_WHY[$p]="$LP_WHY, routing '${f:-unreadable}'"
          _frp_log "$p: $LP_WHY, but its routing is '${f:-unreadable}', not pool|0; fix rounds run on this box"
        fi
      elif [[ $LP_WHY == "hub_only: "* ]]; then
        _FRP_WHY[$p]="$LP_WHY"
      elif ! command -v _setting_key_ok >/dev/null 2>&1 || ! _setting_key_ok "$key"; then
        _FRP_WHY[$p]="project name not a settings key"
      else
        v=$(setting_get "$key"); rc=$?
        case "$rc" in
          0) _FRP_WHY[$p]="$key='$v' (explicit row)" ;;
          2) # No project row: the pool default (BH-10089).
             if v=$(lp_hub_only_reason blocked-resolver-fix); then
               _FRP_WHY[$p]="hub_only: $v"
             else
               # FIX_ROUND_POOL_DEFAULT: lane.fix-round-claim.FIX_ROUND_POOL_DEFAULT (registry default 1; no answer = 0, the box)
               k=""; command -v lane_knob >/dev/null 2>&1 && k=$(lane_knob fix-round-claim FIX_ROUND_POOL_DEFAULT "$p")
               if [ "$k" != 1 ]; then
                 _FRP_WHY[$p]="no project row; FIX_ROUND_POOL_DEFAULT='$k'"
               else
                 f=$(queue_routing_facts "$p" 2>/dev/null)
                 if [ "$f" = "pool|0" ]; then
                   _FRP_PLACE[$p]=1; _FRP_WHY[$p]="no project row; pool-routed (pool|0), FIX_ROUND_POOL_DEFAULT=1"
                   _frp_log "$p: no placement row, pool-routed: fix rounds go to the Fly pool (default)"
                 else
                   _FRP_WHY[$p]="no project row; routing '${f:-unreadable}'"
                 fi
               fi
             fi ;;
          *) _FRP_WHY[$p]="settings unreadable" ;;
        esac
      fi
    fi
  fi
  FRP_WHY="${_FRP_WHY[$p]}"
  [ "${_FRP_PLACE[$p]}" = 1 ]
}

frp_put() {
  local id="${1:-}" box="${2:-}" p="${3:-}" ck="${4:-}" att="${5:-}" nrq="${6:-0}" url="${7:-}" resp st reason meta res
  FRP_WORD=deferred; FRP_KEY=""; FRP_ST=""; FRP_REASON=""
  FRP_KEY=$(frp_key "$id" "$ck" "$nrq") || { _frp_log "row $id $p/$ck: no pool key (sha256sum); not queued"; return 1; }
  resp=$(_jobs_req GET "/api/queue?project=$p&key=$FRP_KEY&limit=1" 2>/dev/null) \
    && IFS=$'\t' read -r st reason < <(jq -r --arg k "$FRP_KEY" 'if (.queue | type) != "array" then error("no queue") else
         ([.queue[] | select(.ticket_key == $k)][0] // {}) | [(.status // "none"),
           ((.reason // "") | tostring | (split("\n")[0] // "") | if . == "" then "-" else .[0:200] end)] end | @tsv' <<<"$resp" 2>/dev/null)
  [ -n "${st:-}" ] || { _frp_log "$FRP_KEY: its pool row is unreadable; nothing runs here, the row stays claimed"; return 1; }
  case "$st" in
    queued|claimed) _frp_log "$FRP_KEY is $st on the Fly pool; nothing runs here"; FRP_WORD=inflight; return 0 ;;
    done|failed) FRP_ST="$st"; FRP_REASON="$reason"; FRP_WORD=ran
                 _frp_log "$FRP_KEY is $st on the Fly pool ($reason) and the fix row was offered again; no second round"
                 return 0 ;;
    none) ;;
    *) _frp_log "$FRP_KEY: its pool row is '$st'; nothing runs here, the row stays claimed"; return 1 ;;
  esac
  [[ $url =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[1-9][0-9]*$ ]] || url=""
  meta=$(jq -nc --argjson id "$id" --arg b "$box" --arg p "$p" --arg ck "$ck" --argjson a "$att" --arg u "$url" \
    '{kind:"fixround", id:$id, box:$b, project:$p, cap_key:$ck, attempt:$a, by:"fix-round-claim"}
     + (if $u == "" then {} else {url:$u} end)' 2>/dev/null) \
    || { _frp_log "$FRP_KEY: the pool row meta could not be built; nothing runs here"; return 1; }
  res=$(queue_put "$p" "$FRP_KEY" "$id" fly 0 "$meta" 2>/dev/null) || { _frp_log "$FRP_KEY: the queue put failed; nothing runs here, the row stays claimed"; return 1; }
  _frp_log "row $id $p/$ck: queued on the Fly pool as $FRP_KEY (${res:-queued}, attempt $att); no local round"
  FRP_WORD=queued
  return 0
}
