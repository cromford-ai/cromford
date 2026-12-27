# shellcheck shell=bash
# bin/jobs-client.d/bh-8923-hosted-board-webhook.sh — BH-8923: manage the
# outgoing webhooks of a hosted board (docs/HOSTED-BOARD-WEBHOOKS.md) through
# the gated route family /api/hosted-board-webhooks/ (HARNESS_SECRET only).
#   list <project>                      the subscriptions: id, url, events, revoked
#   add <project> <url> [events,csv]    a subscription (events default "*"); prints
#                                       `added <id>` and the signing secret ONCE.
#                                       No log line and no file keeps the secret.
#   revoke <project> <id>               revoked_at once; cancels its pending rows
#   test <project> <id>                 one signed ping, never retried. The call
#                                       waits HOSTED_BOARD_WEBHOOK_TIMEOUT_S (the
#                                       hosted-board-deliver lane knob) and is not
#                                       repeated, so a receiver that hangs gets one
#                                       ping and the answer is `failed`.
#   deliveries <project> <id> [limit]   the newest deliveries (worker cap
#                                       hosted_board.deliveries_list_max)
# rc: 0 done, 2 usage or not found (404), 9 conflict (409), 1 anything else
# (a 400 prints the worker's reason). An operator reads the answer here, so the
# calls run with JOBS_ALERT=0: a typo is not an ALERTS line.
#: hosted-board-webhook list <p> | add <p> <url> [events,csv] | revoke <p> <id> | test <p> <id> | deliveries <p> <id> [limit]
jc_verb_hosted_board_webhook() {
  local sub="${1:-}" usage out rc bf why body path to
  usage="usage: jobs-client.sh hosted-board-webhook list <p> | add <p> <url> [events,csv] | revoke <p> <id> | test <p> <id> | deliveries <p> <id> [limit]"
  _hbw_req() { # _hbw_req <method> <path> [body] — the answer on stdout, the reason of a refusal on stderr
    bf=$(mktemp "${TMPDIR:-/tmp}/hbw-body.XXXXXX" 2>/dev/null) || bf=""
    out=$(JOBS_ALERT=0 JOBS_BODY_FILE="$bf" _jobs_req "$@"); rc=$?
    if [ "$rc" -ne 0 ]; then
      why=$(jq -r '[.error, .detail] | map(select(. != null)) | join(": ")' "$bf" 2>/dev/null)
      [ -z "$why" ] && [ -n "$out" ] && why=$(jq -r '[.error, .detail] | map(select(. != null)) | join(": ")' <<<"$out" 2>/dev/null)
      echo "hosted-board-webhook: $sub refused (rc $rc)${why:+: $why}" >&2
    fi
    [ -n "$bf" ] && rm -f "$bf"
    [ "$rc" -eq 0 ] && printf '%s' "$out"
    return "$rc"
  }
  # The worker's own shapes (routes/hosted-board-webhooks.js P and HOOK_ID_RE):
  # anything else would only build a path to another route.
  if [ $# -ge 2 ] && ! [[ "$2" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then echo "hosted-board-webhook: bad project '$2'" >&2; return 2; fi
  case "$sub" in revoke|test|deliveries)
    if [ $# -ge 3 ] && ! [[ "$3" =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then echo "hosted-board-webhook: bad webhook id '$3'" >&2; return 2; fi ;;
  esac
  case "$sub" in
    list)
      [ $# -eq 2 ] || { echo "$usage" >&2; return 2; }
      out=$(_hbw_req GET "/api/hosted-board-webhooks/p/$2") || return $?
      jq -r '.webhooks[] | [.id, .url, (.events | join(",")), (if .revokedAt then "revoked " + .revokedAt else "live" end)] | @tsv' <<<"$out"
      return 0 ;;
    add)
      { [ $# -eq 3 ] || [ $# -eq 4 ]; } || { echo "$usage" >&2; return 2; }
      body=$(jq -cn --arg u "$3" --arg e "${4:-*}" '{url:$u, events:($e | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != "")))}')
      out=$(_hbw_req POST "/api/hosted-board-webhooks/p/$2" "$body") || return $?
      echo "added $(jq -r '.id' <<<"$out") for $2 (events $(jq -r '.events | join(",")' <<<"$out"))"
      echo "The signing secret is shown once. Give it to the receiver now:"
      jq -r '.secret' <<<"$out"
      return 0 ;;
    revoke|test)
      [ $# -eq 3 ] || { echo "$usage" >&2; return 2; }
      if [ "$sub" = test ]; then
        to="${HOSTED_BOARD_WEBHOOK_TIMEOUT_S:-}"
        # shellcheck source=bin/lib/lane-gate.sh
        [ -n "$to" ] || to=$(. "${JOBS_HARNESS:-}/bin/lib/lane-gate.sh" 2>/dev/null && lane_knob hosted-board-deliver HOSTED_BOARD_WEBHOOK_TIMEOUT_S 2>/dev/null)
        case "$to" in ''|*[!0-9]*|0) to=130 ;; esac   # fallback 130: the knob's registry default
        local JOBS_TIMEOUT="$to" JOBS_RETRIES=0
      fi
      out=$(_hbw_req POST "/api/hosted-board-webhooks/p/$2/$3/$sub" '{}') || return $?
      if [ "$sub" = revoke ]; then
        echo "revoked $(jq -r '.id' <<<"$out") at $(jq -r '.revokedAt' <<<"$out"); cancelled $(jq -r '.cancelled' <<<"$out") pending"
      else
        echo "test $(jq -r '.deliveryId' <<<"$out"): $(jq -r '.status' <<<"$out") (http $(jq -r '.httpStatus // "-"' <<<"$out"))"
      fi
      return 0 ;;
    deliveries)
      { [ $# -eq 3 ] || [ $# -eq 4 ]; } || { echo "$usage" >&2; return 2; }
      path="/api/hosted-board-webhooks/p/$2/$3/deliveries"
      if [ -n "${4:-}" ]; then
        case "$4" in *[!0-9]*) echo "$usage" >&2; return 2 ;; esac
        path="$path?limit=$4"
      fi
      out=$(_hbw_req GET "$path") || return $?
      jq -r '.deliveries[] | [.id, .kind, .status, (.attempts | tostring), (.lastStatus // "-" | tostring), (.nextAt // "-"), .createdAt] | @tsv' <<<"$out"
      return 0 ;;
    *)
      echo "$usage" >&2
      return 2 ;;
  esac
}
