# shellcheck shell=bash
# bin/lib/lookback-board.sh — BH-1795.4: lookback_file_board, the filer the
# weekly `lookback` lane (bin/lookback.sh) calls for a target:app cluster. It
# puts the cluster on that project's product board through the tracker contract
# (BH-11512): tracker_read for the ticket state, tracker_comment for a comment,
# and trk_file_once (bin/lib/trk-file.sh: search the board, then create once)
# for a new ticket. Sourced, never executed; no output on source.
# The shapes and rc convention are in bin/lib/lookback-common.sh.
#
#   lookback_file_board <cluster_json> <run_dir>
#     4  the project has no board: its tracker kind (tracker_kind) is not
#        `board`, or its env file has no token/base. Zero calls, no ALERTS line.
#        (A DUPLICATE token is a broken env, and bin/lib/board-creds.sh writes
#        its usual alert.)
#     75 the ledger row cannot be read. Nothing is sent.
#     3  the row names a ticket that is still open: one comment listing only
#        the item ids the row does not have yet (none new: no comment), and the
#        row's item_ids are unioned. Also rc 3: no open row ticket, and the
#        board search finds an OPEN ticket with this title whose description
#        holds `lookback-cluster: <fingerprint>` (a row lost after a create):
#        the same comment, and the row is written again on that ticket.
#     0  a new ticket, whose description ends `lookback-cluster: <fingerprint>`,
#        sent with the Idempotency-Key lookback-<fp> (lookback-<fp>-<closed
#        ticket> after a closed one) through TRK_CREATE_IDEM. Only a create
#        that answered an id counts, and only then is the ledger row written
#        (status filed, detail {board, ticket_id, key, ...}).
#     1  anything else failed; nothing is written.
#   lookback_board_comment <project> <ticket_id> <textfile> — 0 posted, 4 no
#     board, 1 failed. bin/lib/lookback-followup.sh posts through it.
#
# THE TOKEN rides curl's stdin config (`-K -`), never argv, a log or a line:
# every function here that calls the tracker sets TRK_BOARD_TOKEN_STDIN=1 for
# the board adapter (bin/lib/tracker/board.sh).
# Every posted text has its em and en dashes replaced first.

_LBB_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/lib/internal-token.sh
declare -F internal_token_var >/dev/null || . "$_LBB_LIB/internal-token.sh" 2>/dev/null
# shellcheck source=bin/lib/board-creds.sh
declare -F board_token_var >/dev/null || . "$_LBB_LIB/board-creds.sh" 2>/dev/null
# shellcheck source=bin/lib/env-path.sh
declare -F harness_env_dir >/dev/null || . "$_LBB_LIB/env-path.sh" 2>/dev/null
# The filer seam (it sources tracker.sh), beside this lib first.
if ! declare -F trk_file_once >/dev/null; then
  if [ -r "$_LBB_LIB/trk-file.sh" ]; then
    # shellcheck source=bin/lib/trk-file.sh
    . "$_LBB_LIB/trk-file.sh"
  elif [ -n "${HARNESS:-}" ] && [ -r "$HARNESS/bin/lib/trk-file.sh" ]; then
    # shellcheck source=/dev/null
    . "$HARNESS/bin/lib/trk-file.sh"
  fi
fi

_lbb_now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# _lbb_clean — stdin to stdout with ` — ` as `, ` and any other em/en dash as `-`.
_lbb_clean() { sed -e 's/ — /, /g' -e 's/—/-/g' -e 's/–/-/g'; }

# _lbb_html — stdin text to HTML, the same rules as _fcb_html in fc-board.sh.
_lbb_html() {
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' | awk '
    /^[ \t]*$/ { if (p != "") { print "<p>" p "</p>"; p = "" }; next }
    { p = (p == "" ? $0 : p "<br>" $0) }
    END { if (p != "") print "<p>" p "</p>" }'
}

# lookback_board_resolve <project> — sets the tracker context of <project>
# (tracker_context <project> lookback) and nothing else. rc 0 resolved, rc 4
# no board. "No board" is decided before anything alerts.
lookback_board_resolve() {
  # The root is HARNESS, then H (BH-2613); bin/lookback.sh owns the default.
  # No root is "no board" (rc 4): zero calls, never a path from an empty root.
  local p="${1:-}" h="${HARNESS:-${H:-}}" kind envf rt rb
  [ -n "$p" ] && [ -n "$h" ] || return 4
  declare -F tracker_context >/dev/null || return 4
  kind=$(tracker_kind "$p" 2>/dev/null) || return 4
  [ "$kind" = board ] || return 4
  envf="$(harness_env_dir "$h")/$p.env"
  [ -r "$envf" ] || return 4
  internal_token_var "$envf" >/dev/null; rt=$?
  app_base_var "$envf" >/dev/null; rb=$?
  if [ "$rt" = 1 ] || [ "$rb" = 1 ]; then return 4; fi
  if [ "$rt" != 0 ] || [ "$rb" != 0 ]; then
    board_token_var "$p" "$envf" lookback >/dev/null
    board_base_var "$p" "$envf" lookback >/dev/null
    return 4
  fi
  tracker_context "$p" lookback 2>/dev/null || return 4
  [ "${TRK_ADAPTER:-}" = board ] || return 4
  return 0
}

# _lbb_post_text <ticket id> <textfile> — one tracker_comment of the cleaned,
# HTML'd text. The caller has set the board context.
_lbb_post_text() {
  local f rc=0 TRK_BOARD_TOKEN_STDIN=1
  f=$(mktemp "${TMPDIR:-/tmp}/lookback-board.XXXXXX") || return 1
  printf '%s' "$(_lbb_clean < "$2" | _lbb_html)" > "$f" || { rm -f "$f"; return 1; }
  tracker_comment "$1" "$f" >/dev/null 2>&1 || rc=$?
  rm -f "$f"
  [ "$rc" = 0 ]
}

lookback_board_comment() {
  local TRK_BOARD_TOKEN_STDIN=1 h="${HARNESS:-${H:-}}"
  # fleet.conf under the root, as the board read always took it (FLEET_CONF wins).
  [ -n "${FLEET_CONF:-}" ] || { [ -n "$h" ] && [ -f "$h/fleet.conf" ] && local -x FLEET_CONF="$h/fleet.conf"; }
  lookback_board_resolve "${1:-}" || return 4
  [ -n "${2:-}" ] && [ -r "${3:-}" ] || return 1
  _lbb_post_text "$2" "$3" || return 1
  return 0
}

# _lbb_item_lines <bundle> <ids json> — one evidence line per item id.
_lbb_item_lines() {
  jq -r --argjson ids "$2" '
    (.items // []) as $all | $ids[] as $id
    | ($all | map(select(.id == $id)) | first) as $it
    | if $it == null then "- \($id)" else
        "- \($id): \($it.project // "?")"
        + (if $it.ticket then ", ticket \($it.ticket)" else "" end)
        + (if $it.pr then ", PR #\($it.pr)" else "" end)
        + (if ($it.files // []) | length > 0 then ", files \($it.files | join(" "))" else "" end)
        + (if $it.lane then ", lane \($it.lane)" else "" end)
        + (if $it.reason then ": \($it.reason)" else "" end)
      end' "$1" 2>/dev/null || jq -r '.[] | "- \(.)"' <<<"$2"
}

# _lbb_comment_path <fp> <project> <ticket id> <detail> <status> <ids> <run> <title> <put always 0|1>
# — the comment of the new ids only, then the row (item_ids unioned) under its
# OWN status. With no new id nothing is posted, and the row is written only
# when <put always> is 1 (a lost row healed). rc 3, or 1 when the comment failed.
_lbb_comment_path() {
  local fp="$1" p="$2" tid="$3" detail="$4" rstat="$5" ids="$6" run="$7" title="$8" always="$9" new n tmp put=""
  new=$(jq -c --argjson have "$(jq -c '.item_ids // [] | if type == "array" then . else [] end' <<<"$detail")" '. - $have' <<<"$ids")
  n=$(jq 'length' <<<"$new")
  if [ "$n" -gt 0 ]; then
    tmp=$(mktemp "${TMPDIR:-/tmp}/lookback-board.XXXXXX") || { echo "failed: no temp file"; return 1; }
    { printf '%s new:\n' "$n"; _lbb_item_lines "$run/bundle.json" "$new"; } > "$tmp"
    if ! _lbb_post_text "$tid" "$tmp"; then
      rm -f "$tmp"; echo "failed: comment on $p ticket $tid"; return 1
    fi
    rm -f "$tmp"
  fi
  if [ "$n" -gt 0 ] || [ "$always" = 1 ]; then
    job_ledger_put lookback_cluster "$fp" "$rstat" \
      "$(jq -c --argjson new "$new" '.item_ids = ((.item_ids // []) + $new | unique)' <<<"$detail")" \
      || put="; ledger write failed"
  fi
  echo "$title on $p ticket $tid ($n new items)$put"
  return 3
}

lookback_file_board() {
  local c="${1:-}" run="${2:-}" fp p title ids row rrc detail="" tid st rd rstat="" prior="" rc
  local h="${HARNESS:-${H:-}}" fcs pof slug ct tmp idem ans act nid nkey now put err
  local TRK_BOARD_TOKEN_STDIN=1
  fp=$(jq -er '.fingerprint | select(type == "string" and length > 0)' <<<"$c" 2>/dev/null) \
    && p=$(jq -er '.project | select(type == "string" and length > 0)' <<<"$c" 2>/dev/null) \
    && ids=$(jq -ec '.item_ids | select(type == "array")' <<<"$c" 2>/dev/null) \
    || { echo "failed: unreadable cluster"; return 1; }
  title=$(jq -r '.title // "lookback cluster"' <<<"$c")
  # fleet.conf under the root, as the board read always took it (FLEET_CONF wins).
  [ -n "${FLEET_CONF:-}" ] || { [ -n "$h" ] && [ -f "$h/fleet.conf" ] && local -x FLEET_CONF="$h/fleet.conf"; }

  lookback_board_resolve "$p" || { echo "$p has no board configured"; return 4; }

  # THE LEDGER IS READ BEFORE ANYTHING IS SENT; an outage sends nothing.
  declare -F job_ledger_row >/dev/null || { echo "ledger unreadable: $title"; return 75; }
  row=$(job_ledger_row lookback_cluster "$fp"); rrc=$?
  case "$rrc" in
    0|2) ;;
    *) echo "ledger unreadable: $title"; return 75 ;;
  esac
  if [ "$rrc" = 0 ]; then
    detail=$(jq -c '.detail | if type == "string" then (try fromjson catch null) else . end
                    | select(type == "object")' <<<"$row" 2>/dev/null)
    tid=$(jq -r '.ticket_id // empty | tostring' <<<"${detail:-null}" 2>/dev/null)
    # A row we cannot read a ticket from is not "never filed": a guess here is
    # a duplicate ticket on a client board.
    [ -n "$tid" ] || { echo "failed: ledger row $fp names no ticket"; return 1; }
    # The comment path writes back the row's OWN status: resetting a
    # followed_up_* row to `filed` would re-arm the one-time 30-day follow-up.
    rstat=$(jq -r '.status // empty' <<<"$row" 2>/dev/null)
    [ -n "$rstat" ] || rstat=filed
    rd=$(tracker_read "$tid" 2>/dev/null) || { echo "failed: ticket $tid state unreadable"; return 1; }
    st=$(jq -r '.state // empty' <<<"$rd" 2>/dev/null)
    [ -n "$st" ] || { echo "failed: ticket $tid state unreadable"; return 1; }
    if [ "$st" = closed ]; then
      prior="$tid"
    else
      _lbb_comment_path "$fp" "$p" "$tid" "$detail" "$rstat" "$ids" "$run" "$title" 0
      return
    fi
  fi

  # SEARCH, THEN CREATE ONCE, through the seam on the project's own repo. The
  # repo must resolve back to this project: a repo that does not would be
  # filed on GitHub by the seam's fallback, never on this board.
  fcs="$_LBB_LIB/../fleet-conf.sh"; [ -x "$fcs" ] || fcs="$h/bin/fleet-conf.sh"
  slug=$("$fcs" "$p" repo 2>/dev/null) || slug=""
  pof="$h/bin/project-of.sh"; [ -x "$pof" ] || pof="$_LBB_LIB/../project-of.sh"
  if [ -z "$slug" ] || [ "$("$pof" --repo "$slug" 2>/dev/null | head -n 1)" != "$p" ]; then
    echo "failed: the repo of $p does not resolve back to $p"; return 1
  fi
  ct=$(printf '%s' "$title" | _lbb_clean)
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/lookback-board.XXXXXX") || { echo "failed: no temp dir"; return 1; }
  printf '%s\n' "$ct" > "$tmp/title"
  printf '%s' "$({
    jq -r '.cause // ""' <<<"$c"; echo
    echo "Evidence:"; _lbb_item_lines "$run/bundle.json" "$ids"; echo
    echo "Proposed fix:"; jq -r '.proposed_fix // ""' <<<"$c"; echo
    echo "lookback-cluster: $fp"
  } | _lbb_clean | _lbb_html)" > "$tmp/body"
  # A re-create after a closed ticket gets its own key, so a board that honours
  # it never answers with the closed original.
  idem="lookback-$fp"; [ -n "$prior" ] && idem="$idem-$prior"
  rc=0
  TRK_CREATE_IDEM="$idem" trk_file_once "$slug" "$ct" "$tmp/title" "$tmp/body" \
    --marker "lookback-cluster: $fp" > "$tmp/ans" 2> "$tmp/err" || rc=$?
  ans=$(head -n 1 "$tmp/ans"); err=$(grep -m1 '^trk-file: ' "$tmp/err")
  rm -rf "$tmp"
  act=$(jq -r '.action // empty' <<<"$ans" 2>/dev/null)
  nid=$(jq -r '.id // empty | tostring' <<<"$ans" 2>/dev/null)
  nkey=$(jq -r '.key // empty | tostring' <<<"$ans" 2>/dev/null)
  if [ "$rc" != 0 ] || [ -z "$nid" ]; then echo "failed: create on $p (rc=$rc${err:+: $err})"; return 1; fi
  now=$(_lbb_now_iso)
  if [ "$act" = existing ]; then
    detail=$(jq -c --arg p "$p" --arg id "$nid" --arg k "$nkey" --arg at "$now" --arg prior "$prior" --argjson c "$c" '
      (. // {}) + {board:$p, ticket_id:$id} + (if $k != "" then {key:$k} else {} end)
      + {filed_at:(.filed_at // $at), key_kind:$c.key_kind, key_value:$c.key_value, project:$c.project, target:"app"}
      + (if $prior != "" then {prior_ticket:$prior} else {} end)' <<<"${detail:-null}")
    _lbb_comment_path "$fp" "$p" "$nid" "$detail" "${rstat:-filed}" "$ids" "$run" "$title" 1
    return
  fi
  [ "$act" = created ] || { echo "failed: create on $p (answer: $act)"; return 1; }
  put=""
  job_ledger_put lookback_cluster "$fp" filed "$(jq -c --arg p "$p" --arg id "$nid" --arg k "$nkey" \
      --arg at "$now" --arg prior "$prior" --argjson ids "$ids" '
    {board:$p, ticket_id:$id} + (if $k != "" then {key:$k} else {} end)
    + {filed_at:$at, key_kind, key_value, project, target:"app", items:($ids|length), item_ids:$ids}
    + (if $prior != "" then {prior_ticket:$prior} else {} end)' <<<"$c")" \
    || put="; ledger write failed, next run may duplicate"
  echo "$title on $p ticket ${nkey:-$nid}$put"
  return 0
}
