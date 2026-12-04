# pool_terminal_rearm_row <key> <ticket-id> — a re-armed key's row goes back to
# `queued` (BH-5006). pool_terminal_noted closed it `failed` on the flag-off
# path, and the spawn's bookkeeping queue_claim is a queued->claimed CAS that
# refuses a failed row: the build would run while every surface read `failed`.
# Only a row that reads `failed` is re-enqueued; an outage or no row writes
# nothing, and a queued/claimed row is already right.
pool_terminal_rearm_row() {
  local key="${1:-}" ticket="${2:-}" st
  command -v queue_status >/dev/null 2>&1 && command -v queue_put >/dev/null 2>&1 || return 0
  st=$(queue_status "$P" "$key" 2>/dev/null) || return 0
  [ "$st" = failed ] || return 0
  queue_put "$P" "$key" "$ticket" fly >/dev/null 2>&1 || true
}

# pool_terminal_check <key> <ticket-id> -> rc 0 if spawn should proceed (terminal removed on re-arm).
pool_terminal_check() {
  local key="${1:-}" ticket="${2:-}" tp br cur old created rearm_ts rearm_at created_at
  local row="" rrc=2 src=file reason="" cleared="" cleared_at=0 file_at=0 heal=""
  tp=$(pool_terminal_path "$key")
  # BH-5001: THE ROW FIRST. A verdict written on another hub (or before this hub
  # was rebuilt) is a row with no file here. A row decides when it exists:
  # active, it is the verdict; cleared at or after this file's verdict, the file
  # is stale (a re-arm on another hub) and goes. A file NEWER than the clear is a
  # verdict that never reached the row, so the file decides and heals the row.
  # No row: the file decides exactly as before and heals the row (if_absent).
  # No answer (rc 2): the file, as before.
  command -v psr_terminal >/dev/null 2>&1 && { row=$(psr_terminal "$key"); rrc=$?; }
  if [ "$rrc" = 0 ]; then
    cleared=$(jq -r '.cleared_at // empty' <<<"$row" 2>/dev/null)
    if [ -n "$cleared" ]; then
      cleared_at=$(date -u -d "$cleared" +%s 2>/dev/null) || cleared_at=0
      if [ -f "$tp" ]; then
        file_at=$(date -u -d "$(jq -r '.created_at // empty' "$tp" 2>/dev/null)" +%s 2>/dev/null) || file_at=0
      fi
      if [ ! -f "$tp" ] || [ "$cleared_at" -ge "$file_at" ]; then
        rm -f "$tp"
        return 0
      fi
      heal=full
    else
      src=row
      br=$(jq -r '.branch // empty' <<<"$row" 2>/dev/null)
      old=$(jq -r '.head_sha // empty' <<<"$row" 2>/dev/null)
      created=$(jq -r '.created_at // empty' <<<"$row" 2>/dev/null)
    fi
  fi
  if [ "$src" = file ]; then
    [ -f "$tp" ] || return 0
    br=$(jq -r '.branch // empty' "$tp" 2>/dev/null)
    old=$(jq -r '.head_sha // empty' "$tp" 2>/dev/null)
    created=$(jq -r '.created_at // empty' "$tp" 2>/dev/null)
    [ "$rrc" = 1 ] && heal=if_absent
    if [ -n "$heal" ] && command -v psr_terminal_put >/dev/null 2>&1; then
      reason=$(jq -r '.reason // empty' "$tp" 2>/dev/null)
      psr_terminal_put "$P" "$key" "$br" "$old" "$reason" "$created" "${heal#full}" || true
    fi
  fi
  cur=$(branch_head_rest "$br")
  # AN UNKNOWN HEAD IS NOT A CHANGED HEAD (review round 1, Important-3). The
  # reap writes `unknown` when the head read failed AT THAT MOMENT (see the
  # push-rejected terminal block below, `${HEADSHA:-unknown}`). Comparing a real
  # sha against it reads as "the branch moved" on the very next readable tick,
  # and buys a machine whose push will be rejected again — a respawn bought with
  # nothing but an unreadable read, which is the loop this ticket exists to
  # close. Record the head instead and stay terminal; a LATER change off this
  # recorded sha is a real one.
  if [ "$old" = unknown ] && [ -n "$cur" ]; then
    local recorded=0
    if [ -f "$tp" ] && jq --arg s "$cur" '.head_sha=$s' "$tp" > "$tp.tmp" 2>/dev/null && mv -f "$tp.tmp" "$tp"; then
      recorded=1
    else
      rm -f "$tp.tmp"
    fi
    # BH-5001: the row records it too; a row-only verdict is recorded there alone.
    if command -v psr_terminal_patch >/dev/null 2>&1 && psr_terminal_patch "$P" "$key" head_sha "$cur"; then
      [ "$src" = row ] && recorded=1
    fi
    if [ "$recorded" = 1 ]; then
      old="$cur"
      say "terminal $key: reap-time head was unreadable — recording $cur, not re-arming"
    else
      say "terminal $key: reap-time head was unreadable and $cur could not be recorded — not re-arming"
      return 1
    fi
  fi
  if [ -n "$cur" ] && [ "$cur" != "$old" ]; then
    say "terminal $key: remote head changed ($old -> $cur) — re-arming one attempt"
    rm -f "$tp" "${tp%.terminal}.terminal-noted" "${tp%.terminal}.terminal-alerted" "${tp%.terminal}.held"
    command -v psr_marker_clear >/dev/null 2>&1 && { psr_marker_clear "$P" "$key" terminal-noted terminal-alerted || true; }
    command -v psr_hold_clear >/dev/null 2>&1 && { psr_hold_clear "$P" ticket "$key" || true; }
    command -v psr_terminal_patch >/dev/null 2>&1 && { psr_terminal_patch "$P" "$key" clear "remote head changed ($old -> $cur)" || true; }
    pool_terminal_rearm_row "$key" "$ticket"
    return 0
  fi
  rearm_ts=$(pool_newest_rearm_at "$ticket")
  if [ -n "$rearm_ts" ] && [ -n "$created" ]; then
    rearm_at=$(date -u -d "$rearm_ts" +%s 2>/dev/null) || rearm_at=0
    created_at=$(date -u -d "$created" +%s 2>/dev/null) || created_at=0
    if [ "$rearm_at" -gt "$created_at" ] 2>/dev/null; then
      say "terminal $key: an explicit human re-arm ($rearm_ts) re-arms one attempt"
      rm -f "$tp" "${tp%.terminal}.terminal-noted" "${tp%.terminal}.terminal-alerted" "${tp%.terminal}.held"
      command -v psr_marker_clear >/dev/null 2>&1 && { psr_marker_clear "$P" "$key" terminal-noted terminal-alerted || true; }
      command -v psr_hold_clear >/dev/null 2>&1 && { psr_hold_clear "$P" ticket "$key" || true; }
      command -v psr_terminal_patch >/dev/null 2>&1 && { psr_terminal_patch "$P" "$key" clear "human re-arm ($rearm_ts)" || true; }
      pool_terminal_rearm_row "$key" "$ticket"
      return 0
    fi
  fi
  say "skipping $key: terminal head unchanged ($old)"
  return 1
}

# pool_pr_comment_once <key> <ticket-id> -> one issue comment when we first see an open PR.
#
# REST, NEVER `gh issue comment` (review round 1, Important-1). That subcommand
# resolves the issue and posts through the GraphQL `addComment` mutation — two
# calls on the 5000/hr GraphQL bucket that is chronically exhausted on the hub
# and that this whole file was moved OFF for exactly that reason (BH-709, the
# comment above pr_state_rest; bin/lib/hold.sh's header; the fleet rule
# "comments via gh api …/issues/<n>/comments -F body=@file"). An exhausted
# bucket also means the sentinel is never written, so the failing pair of calls
# repeats every tick. The body goes by FILE, the way bin/hotfix-after-deploy.sh
# posts, so it never reaches argv or a process listing.
#
# AND IT SAYS SOMETHING A CLIENT CAN USE. These boards are read by the people we
# build for; "Pool spawn skipped for BH-1016" is harness jargon and named no PR.
# The number and url were already in the PR-list body the gate just read.
