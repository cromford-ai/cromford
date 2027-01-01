pool_spawn_decision() {
  local JF="${1:-}" KEY="${2:-}" TICKET="${3:-}" v _pr_rc _pr_ref _pr_why _psd_sentinel _psd_ss _psd_ssrc _psd_t0 _psd_sb _psd_sgrc
  # 0. A REBASE ROW IS NOT A TICKET, AND ALL FOUR GATES BELOW READ IT AS ONE
  # (review round 1, BLOCK-1). bin/merge-conductor.sh enqueues its pool rebases
  # as `RB-<pr>-<head8>` rows whose ticket_id is the PR NUMBER
  # (mc_pool_rebase_key in bin/lib/merge-conductor-lib.sh; the row is written by
  # bin/fly-dispatch.sh). Every gate here then asks the wrong question of it:
  #   HOLD      hold_check reads that number as an ISSUE, and hold_classify
  #             answers `held label-absent` for anything without the `ai-build`
  #             label — which no harness PR carries. Proven against the real
  #             library: `hold_check example-org/cromford 1127` -> `held
  #             label-absent`. Every pool rebase would be skipped on every tick
  #             with its queue file left in place, no machine would ever spawn,
  #             and the conductor would fail the rebase at
  #             MC_REBASE_POOL_TIMEOUT_SECS: the merge lane stalled fleet-wide.
  #   open PR   an open PR is the POINT of a rebase, not a reason to refuse one
  #             — and the comment would land on that PR as noise.
  #   terminal  the terminal file is keyed on a ticket's branch and its
  #             push-rejected reason; a rebase row has neither.
  #   cap       its refusal DELETES the queue file without failing the row, so
  #             the conductor's view of the row and the pool's would disagree
  #             (and the RB key already carries the head it is rebasing, so a
  #             repeat is a new key, not a re-spawn of this one).
  # The reap side already special-cases RB-* for the same reason (the
  # BUILD_DEFERRED arm below). A rebase row spawns exactly as it did before
  # BH-1075; bin/merge-conductor.sh owns that lane's timeout and its retries.
  # An RR-<pr>-<head8> re-review row (BH-7635) is the same kind of row for the
  # same reasons: a conductor read of an open PR, never a ticket.
  case "$KEY" in
    # BH-7643: a rebase of a closed or merged PR gets no machine (the row is
    # closed and its file removed). This covers the reuse handoff too.
    RB-*) if command -v pool_rb_close_if_pr_closed >/dev/null 2>&1 \
             && pool_rb_close_if_pr_closed "$JF" "$KEY" "$TICKET"; then return 1; fi
          say "$KEY: rebase row — the ticket spawn gates do not apply"; return 0 ;;
    RR-*) say "$KEY: re-review row — the ticket spawn gates do not apply"; return 0 ;;
    LR-*) say "$KEY: lead-review row — the ticket spawn gates do not apply"; return 0 ;;
    # A console preview row (BH-8030): a build of one PR head for the hub's
    # console preview lane, which owns its retries. Never a ticket.
    CP-*) say "$KEY: console preview row — the ticket spawn gates do not apply"; return 0 ;;
    # An onboard gate row (BH-10544): the builder steps once for a newly
    # onboarded repo, for bin/onboard-canary.sh. Never a ticket.
    OG-*) say "$KEY: onboard gate row — the ticket spawn gates do not apply"; return 0 ;;
    # A fix-round row (BH-8065): one blocked-resolver round the project box
    # placed on the pool; the box's stale re-offer owns its retries.
    # BH-12116: a round of a merged or closed PR gets no machine. rc 1 = spawn.
    FXR-*-*) if command -v pool_fxr_close_if_pr_closed >/dev/null 2>&1; then
               pool_fxr_close_if_pr_closed "$JF" "$KEY"; [ $? = 1 ] || return 1
             fi
             say "$KEY: fix-round row — the ticket spawn gates do not apply"; return 0 ;;
  esac
  if [ "${_POOL_ROWS_DECIDED:-0}" -ge 1 ] && pool_tick_budget_spent; then
    [ -n "${_POOL_BUDGET_SAID:-}" ] || say "tick budget of ${POOL_TICK_BUDGET_S:-600}s spent for $P: no more rows are decided this tick, the lock is released at the end"
    _POOL_BUDGET_SAID=1; return 1
  fi
  _POOL_ROWS_DECIDED=$(( ${_POOL_ROWS_DECIDED:-0} + 1 ))
  # >>> execute-empty stop (BH-5911)
  # 0b. A key whose execute stage ended EXECUTE_EMPTY POOL_EXECUTE_EMPTY_MAX
  # times (2) in POOL_EXECUTE_EMPTY_WINDOW_S (24 h) is not relaunched: it gets
  # ONE NEEDS_HUMAN ask with the last stop reason (bin/lib/execute-empty.sh).
  # The row stays queued, like the HOLD arm; the window rolling lifts it. It
  # sits ABOVE pool_gates_applicable on purpose: it reads only the hub's own
  # build records, so it needs no repo slug and no GitHub, and a project whose
  # spawn gates are inactive must not loop either.
  if command -v ee_stop_check >/dev/null 2>&1 && ! ee_stop_check "$P" "$KEY" "$TICKET"; then
    return 1
  fi
  # <<< execute-empty stop
  # >>> plan-blocked stop (BH-8309, BH-8733)
  # 0a. A key whose ticket phase is plan_blocked is not relaunched into the
  # same stop, and neither is a key in abandoned, ejected or in_queue: the
  # pool cannot move those phases, their exits have other owners
  # (bin/lib/plan-blocked-stop.sh). One phase read; the row stays queued.
  # Above pool_gates_applicable because it reads only the coordination DB, so
  # a project whose spawn gates are inactive must not loop either; above the
  # HOLD gate and the cap, so a refusal costs no spawn-cap count.
  if command -v pbs_stop_check >/dev/null 2>&1 && ! pbs_stop_check "$P" "$KEY" "$TICKET" "$JF"; then
    return 1
  fi
  # <<< plan-blocked stop
  # 0c. A SIBLING PART WAITS FOR ITS SIBLING (BH-6374). bin/sibling-serial.sh
  # answers rc 3 and one SIBLING_SERIAL line when a part (TK-142.2) shares a
  # planned file with a sibling in flight, an open sibling PR, or a lower
  # sibling queued. The row stays queued: no QROW write, no deferral count, no
  # alert. It reads only hub state, so it sits above pool_gates_applicable.
  # A line that ends ` stackable base=<branch>` (one open sibling PR is the only
  # blocker) on a row with no stack_base yet is requeued ONCE with that
  # stack_base instead (C1): the next tick builds it on the BH-1174 STACK path,
  # and check skips the PR the row stacks on (SIBLING_STACK_BASE).
  # BH-6979: with scheduler.mode=enforce the scheduler's ready set decides
  # first (bin/lib/sched-gate.sh). A wait (verdict no or unknown, or not in the
  # set) holds the row like a SIBLING_SERIAL wait: no machine, no QROW write,
  # no deferral count. A ready verdict spawns without asking sibling-serial:
  # the scheduler already read its data. Any pass (not enforced, in flight, an
  # unusable set) falls through to today's sibling-serial check.
  _psd_sgrc=2
  if command -v sched_gate >/dev/null 2>&1; then
    sched_gate "$P" "$KEY" >/dev/null 2>>"$LOG"; _psd_sgrc=$?
  fi
  if [ "$_psd_sgrc" = 3 ]; then
    say "$SCHED_LINE — no machine spawned; re-checked next tick"; return 1
  elif [ "$_psd_sgrc" = 0 ]; then
    say "$SCHED_LINE — sibling-serial not consulted (scheduler.mode=enforce)"
  elif [ -x "$HARNESS/bin/sibling-serial.sh" ]; then
    _psd_sb=$(jq -r '.stack_base // ""' "$JF" 2>/dev/null); case "$_psd_sb" in *[!A-Za-z0-9._/-]*) _psd_sb="" ;; esac
    pool_cheap_list "$KEY" "$JF"
    _psd_ss=$(HARNESS="$HARNESS" SIBLING_QDIR="$QDIR" SIBLING_STACK_BASE="$_psd_sb" "$HARNESS/bin/sibling-serial.sh" check "$P" "$KEY" 2>>"$LOG"); _psd_ssrc=$?
    if [ "$_psd_ssrc" = 3 ] && [ -n "$_psd_ss" ]; then
      if [ -z "$_psd_sb" ] && [[ "$_psd_ss" =~ \ stackable\ base=([A-Za-z0-9._/-]+)$ ]]; then
        pool_sibling_stack "$JF" "$KEY" "$TICKET" "${BASH_REMATCH[1]}" "$(printf '%s\n' "$_psd_ss" | awk '{print $5}')"
        return 1
      fi
      say "$_psd_ss — no machine spawned; re-checked next tick"; return 1
    fi
    case "$_psd_ss" in SIBLING_SERIAL_RELEASED*) say "$_psd_ss" ;; esac
  fi
  if ! pool_gates_applicable; then
    [ -n "${_POOL_GATES_SAID:-}" ] || {
      # NOT "pool $P: ..." — that exact prefix is the per-tick throughput line
      # tests/pool-autoscale-test.sh reads back with `grep -o 'pool <p>: .*'`,
      # and a second line wearing it would shadow the one that reports depth.
      say "$P spawn gates inactive: no repo slug, a gh client that cannot reach GitHub, or a repo no credential can see (that one also writes an ALERTS line naming the rungs) — HOLD/open-PR/terminal/cap checks not applied"
      _POOL_GATES_SAID=1
    }
    # The ticket lock needs no GitHub, so it is asked here too (BH-10141).
    if command -v pool_ticket_lock_gate >/dev/null 2>&1; then pool_ticket_lock_gate "$KEY" || return 1; fi
    # Ticket custody (BH-10647): after the lock. config/fly-pool.d/3250-bh-10647-custody-claim.sh.
    if command -v pool_lease_gate >/dev/null 2>&1; then pool_lease_gate "$KEY" || return 1; fi
    return 0
  fi
  # 0b. A ROW WAITING ON A NAMED BLOCKER (BH-5967): held with no machine until
  # the blocker is done, then released in the same tick. Before the HOLD read,
  # because a held row needs no other read.
  pool_after_gate "$JF" "$KEY" "$TICKET" || return 1
  # 0b2. A row older than POOL_TICKET_LIVE_AGE_S reads its board ticket first
  # (BH-9922): an archived, done, paused or deleted ticket gets no machine.
  if command -v pool_ticket_live_gate >/dev/null 2>&1 && ! pool_ticket_live_gate "$JF" "$KEY" "$TICKET" spawn; then return 1; fi
  # >>> defer-after stop (BH-8880)
  # 0d. A key whose newest hub record is BUILD_DEFERRED `After: <KEY>` or
  # OVERLAP_DEFER on another key with an open PR gets no machine
  # (bin/lib/defer-after-stop.sh): the machine would only stand down again.
  # The row stays queued. Below pool_gates_applicable because it reads the
  # open-PR list; above the HOLD gate and the cap, so a refusal costs no
  # spawn-cap count.
  if command -v dfs_stop_check >/dev/null 2>&1 && ! dfs_stop_check "$P" "$KEY" "$TICKET"; then
    return 1
  fi
  # <<< defer-after stop
  # 1. HOLD gate (skip and retry next tick; leave the queue file). A cached
  # held verdict whose listing key did not change answers without a read
  # (BH-6549); it takes the same held arm below as a fresh one.
  if command -v pool_hold_cache_lookup >/dev/null 2>&1 && pool_hold_cache_lookup "$TICKET"; then
    v="$_PHC_V"
  else
    _psd_t0=$SECONDS
    pool_hold_read "$TICKET"; v="$_PHR_V"
    _PHC_READ_S=$((_PHC_READ_S + SECONDS - _psd_t0))
    command -v pool_hold_cache_store >/dev/null 2>&1 && pool_hold_cache_store "$TICKET" "$v"
  fi
  case "$v" in
    held*)
      # A HOLD THAT CAN NEVER LIFT ITSELF PARKS THE ROW (review round 2, Nit-1).
      # hold_classify answers `held<TAB>closed` for a ticket that is no longer
      # open and `held<TAB>label-absent` for one whose ai-build label is gone.
      # Neither is a "come back next tick" condition the way a HOLD comment is:
      # nothing about the pool's own state will ever change them, so the retry
      # arm below reads two REST calls per row per tick for ever and nothing
      # says why the ticket never builds. Before BH-1075 such a row spawned and
      # was refused on the box, which at least closed it. Park it instead — the
      # row is failed with the reason, the queue file goes, and re-opening or
      # re-labelling the ticket is what enqueues it again.
      case "$v" in
        *"	closed"|*"	label-absent")
          say "skipping $KEY: ${v#held	} — parking the row (nothing here can lift that)"
          QROW failed "$KEY" "ticket ${TICKET:-?} is ${v#held	} — pool row parked, not retried"
          rm -f "$JF"
          # The row is failed, not held: it must not keep counting as held on
          # the fleet page after its queue file is gone (BH-1461).
          pool_hold_clear "$KEY" || true
          return 1 ;;
      esac
      say "skipping $KEY: HOLD ($v)"
      # THE SKIP IS EVIDENCE, NOT A GATE (BH-1461): mark the row for the fleet
      # page and say it on the ticket once. Never allowed to change the answer
      # above — a failed POST still leaves the row held and retried next tick.
      pool_hold_marked "$KEY" "$TICKET" "$v" || true
      return 1 ;;
    unreadable*)
      # NEITHER pool_hold_marked NOR pool_hold_clear, on purpose: a read that
      # did not answer says nothing about the ticket, so a `<KEY>.held` left by
      # an earlier tick is KEPT as the last known state. Clearing it here would
      # let a rate-limited read quietly empty the fleet page's held count, and
      # marking here would invent a hold GitHub never confirmed.
      say "skipping $KEY: hold check unreadable ($v) — will retry"
      return 1 ;;
    *)
      # CLEAR. A row that was held and is not any more must stop being counted
      # as held on the fleet page, and must be able to speak again if re-held.
      # A terminal key keeps its hold (review of 72b69292): pool_terminal_noted
      # owns that hold, and the terminal gate below lifts it on a re-arm.
      # Clearing it here deleted and re-wrote the hold row on every tick.
      [ -f "$(pool_terminal_path "$KEY")" ] || pool_hold_clear "$KEY" || true ;;
  esac
  # >>> assign gate (BH-8921)
  # 1b. A hosted-board ticket can lose its builder agent after the enqueue (BH-8921).
  if command -v assign_refused >/dev/null 2>&1 && BIN="$HARNESS/bin" assign_refused "$P" "$TICKET" "$KEY"; then
    say "skipping $KEY: not assigned to a builder agent — it stays queued"
    return 1
  fi
  # <<< assign gate
  # 2. Existing open PR for this branch: comment once and park the queue file.
  pr_exists_for_key_rest "$KEY"
  _pr_rc=$?
  # >>> stack foreign rebuild (BH-9598)
  # THE STOP DRAFT IS NOT A BUILT PR. The stack-foreign stop (bin/lib/rb/pr.sh:
  # the branch carried an open parent's commits) leaves a draft on ticket/<key>
  # whose body has `<!-- stack-foreign-stop: <KEY> `. dfs_stop_check ran above
  # and let the row through, so the parent is merged or closed, or the wait
  # limit passed: rebuild on main. The rebuild opens ticket/<key>-rN and closes
  # the draft. The gate reads the PR itself, not the newest build record: a
  # rebuild can write a newer record (all slots busy, an After deferral) before
  # its PR opens (lead review r7). Any other open PR keeps the arm below.
  if [ "$_pr_rc" -eq 0 ] && [ "${_POOL_PR_STOP[$KEY]:-}" = 1 ]; then
    say "$KEY: the open PR is the stack-foreign stop draft — rebuilding on main"
    _pr_rc=1
  fi
  # <<< stack foreign rebuild (BH-9598)
  _pr_ref=""
  if [ "$_pr_rc" -eq 1 ]; then
    # 2b. AN OPEN PR ON ANOTHER BRANCH OF THE KEY (BH-10730): `ticket/<key>-r4`
    # from another harness, `-mac`, `-local`. Same exit as the exact hit. An
    # unreadable list fails OPEN: the exact read above already answered.
    pool_pr_other_for_key "$KEY" "$JF"
    case $? in
      0) _pr_ref="$_POOL_PR_REF"; _pr_rc=0 ;;
      2) say "$KEY: wide PR check unreadable — spawning as before" ;;
      # 3: the bulk listing was off or failed this tick; its line says why.
    esac
  fi
  if [ "$_pr_rc" -eq 0 ]; then
    if [ -n "$_pr_ref" ]; then
      say "SKIP $KEY open PR #${_POOL_PR_NUM[$KEY]} ($_pr_ref)"
      _pr_why="$_pr_ref (#${_POOL_PR_NUM[$KEY]})"
    else
      say "skipping $KEY: open PR exists"
      _pr_why="ticket/$(printf '%s' "$KEY" | tr '[:upper:]' '[:lower:]')"
    fi
    pool_pr_comment_once "$KEY" "$TICKET" "$_pr_ref"
    # THE LEDGER ROW CLOSES WITH THE QUEUE FILE (review round 2, Important-3).
    # Deleting the file while the row stayed `claimed` left the two views of one
    # row disagreeing: the ledger watchdog eventually requeues the abandoned
    # claim, the gate refuses it again and deletes it again, for ever. `failed`
    # with the reason is the honest state — the build did not happen and will
    # not until that PR is merged or closed — and bin/blocked-resolver.sh, which
    # reads failed rows, can say so on the ticket.
    QROW failed "$KEY" "an open PR already exists for $_pr_why — no build started"
    rm -f "$JF"
    return 1
  elif [ "$_pr_rc" -eq 2 ]; then
    # Only a read that got NO HTTP answer (a timeout, a dead client) is the
    # load shape. An affirmative 403/429/5xx keeps the row waiting, as before.
    if [ "${_POOL_PR_UNREADABLE_CODE:-none}" = none ] && pool_row_is_new_build "$JF" "$KEY"; then
      say "$KEY: PR check unreadable, but this is a new build (attempt 0, no spawn record, no terminal) — no PR read needed, spawning"
    else
      say "skipping $KEY: PR check unreadable — will retry"
      return 1
    fi
  fi
  # 3. Terminal push-rejected state. Re-arm if the remote head changed or an
  # explicit human re-arm appeared.
  if ! pool_terminal_check "$KEY" "$TICKET"; then
    # NOT SILENTLY (BH-5006): .held, the row closed failed, one page, one note.
    pool_terminal_noted "$KEY" "$TICKET" || true
    # THE QUEUE FILE STAYS (review round 1, Important-2). Deleting it made the
    # re-arm unreachable through the pool's own state: nothing in this file
    # re-creates a queue file, so "a changed head re-arms one attempt" could
    # only ever fire if the ledger watchdog happened to requeue the still-
    # `claimed` row first — a gap this build had declared open rather than
    # closed. Keeping the row is what lets the NEXT tick read the new head and
    # re-arm on its own. It costs nothing: the row is skipped on the same two
    # cached reads every tick, exactly like the HOLD arm above, and never
    # reaches a machine — next_job_or_destroy's reuse handoff runs this same
    # decision before it hands a row to a reaped machine.
    return 1
  fi
  # 3b. A live After: hold spawns no machine (BH-5912). A key that stood down
  # behind a sibling would only boot, read the same hold in the pre-plan gate
  # (bin/lib/rb/gates.sh, `# >>> overlap not-before`) and defer again. The same
  # bin/plan-after.sh check answers here: with no local marker it reads the
  # key's `overlap_defer` fleet row, then the sibling's claims and open PR.
  # Only a key that has deferred can hold one, so a fresh row is not asked.
  # Only rc 3 with output skips; any other answer spawns, as before. The row
  # stays queued (the HOLD arm's shape), with no QROW and no ALERTS line: a wait
  # on a sibling is normal. Before the cap on purpose: a held key must not log
  # or page a cap. A hotfix row is never held (BH-6292: a hotfix is never
  # deferred). The machine's gates.sh skips the same hold on HOTFIX=1, so a key
  # labelled hotfix after its defer spawns now.
  local _psd_d _psd_pa _psd_parc
  _psd_d=$(jq -r '.deferrals // 0' "$JF" 2>/dev/null)
  case "$_psd_d" in ''|*[!0-9]*) _psd_d=0 ;; esac
  if [ "$_psd_d" -gt 0 ] && job_is_hot "$JF"; then
    say "$KEY is a hotfix: After: hold not checked — a hotfix is never deferred"
  elif [ "$_psd_d" -gt 0 ] && [ -x "$HARNESS/bin/plan-after.sh" ]; then
    _psd_pa=$(HARNESS="$HARNESS" "$HARNESS/bin/plan-after.sh" check "$P" "$KEY" 2>/dev/null); _psd_parc=$?
    if [ "$_psd_parc" = 3 ] && [ -n "$_psd_pa" ]; then
      say "skipping $KEY: After: ${_psd_pa#AFTER } — no machine spawned; re-checked next tick"
      return 1
    fi
  fi
  # 4. Per-key spawn cap: a TIMED RETRY, never a park (BH-4859).
  # THE ROW STAYS QUEUED. This arm used to close the row `failed … deferred to a
  # human` and delete the queue file, and nothing read that reason again:
  # bin/blocked-resolver.sh only picks up `died N times` / `deferred N times`,
  # and a resolver hand-off would re-enqueue the SAME key into the same cap. The
  # cap check is already a window timer, so the row simply waits for it, the
  # same shape as the HOLD and terminal arms above: rows-only re-materialises it
  # next tick, flag-off keeps the file. The ladder still ends: only machines
  # that really got their job count (spawn_one un-records every infra exit), and
  # builds that die or defer have their own owned terminals.
  if ! pool_spawn_cap_check "$KEY"; then
    local _psd_at _psd_when _psd_n
    _psd_at=$(pool_spawn_cap_next_at "$KEY")
    if [ -n "$_psd_at" ]; then _psd_when="after $(date -u -d "@$_psd_at" '+%H:%MZ' 2>/dev/null || date -u -r "$_psd_at" '+%H:%MZ')"
    else _psd_when="when the window rolls"; fi
    _psd_n=$(pool_spawn_cap_count "$KEY")
    say "skipping $KEY: spawn cap reached ($_psd_n of ${POOL_SPAWN_CAP:-2} in ${POOL_SPAWN_CAP_WINDOW:-86400}s) — retried $_psd_when, when the oldest counted spawn leaves the window"
    # THE SENTINEL IS READ, NOT JUST WRITTEN: one page per key per cap episode,
    # not one per tick. The log line above is the per-tick diagnostic. The file
    # name `.defer-to-human` is LEGACY (BH-4859): hub boxes hold live ones, and
    # renaming it would re-page every key mid-episode.
    local sentinel; sentinel="$(pool_terminal_path "$KEY")"; sentinel="${sentinel%.terminal}.defer-to-human"
    if ! { [ -f "$sentinel" ] || { command -v psr_marker_has >/dev/null 2>&1 && psr_marker_has "$KEY" cap-wait "$sentinel"; }; }; then
      HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" "[pool/$P] $KEY: POOL_SPAWN_CAP_WAIT — spawn cap of ${POOL_SPAWN_CAP:-2} in ${POOL_SPAWN_CAP_WINDOW:-86400}s reached; row stays queued and spawns again $_psd_when"
      : > "$sentinel"
      command -v psr_marker_put >/dev/null 2>&1 && { psr_marker_put "$P" "$KEY" cap-wait "" || true; }
    fi
    return 1
  fi
  # Under the cap again — the window rolled, or an operator cleared the spawn
  # log. Drop the page sentinel so the NEXT cap trip is a fresh interrupt: a
  # sentinel that is only ever written silences this key for the life of the
  # box, which is a page that stops arriving rather than a page sent once.
  _psd_sentinel="$(pool_terminal_path "$KEY")"
  rm -f "${_psd_sentinel%.terminal}.defer-to-human"
  command -v psr_marker_clear >/dev/null 2>&1 && { psr_marker_clear "$P" "$KEY" cap-wait || true; }
  # 5. Who added the label (BH-6957): the builder's own trigger-actor gate,
  # asked before a machine is spent. After the cap on purpose: a capped or held
  # row costs no events read. bin/lib/pool-actor-gate.sh owns the answer.
  if command -v pool_actor_gate >/dev/null 2>&1; then pool_actor_gate "$JF" "$KEY" "$TICKET" || return 1; fi
  # 6. The cross-harness ticket lock (BH-10141): another holder's lock is a
  # SKIP line and the row stays queued; an outage spawns. LAST on purpose: a
  # held, capped or refused row takes no lease. bin/lib/pool-ticket-lock.sh.
  if command -v pool_ticket_lock_gate >/dev/null 2>&1; then pool_ticket_lock_gate "$KEY" || return 1; fi
  # 7. Ticket custody (BH-10647): LAST, so a held, capped or refused row takes
  # no lease. A held lease (a Mac session, triage) is a LEASE_HELD line and the
  # row stays queued. config/fly-pool.d/3250-bh-10647-custody-claim.sh.
  if command -v pool_lease_gate >/dev/null 2>&1; then pool_lease_gate "$KEY" || return 1; fi
  return 0
}
