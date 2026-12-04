# pool_spawn_decision <job-file> <key> <ticket-id> -> rc 0 spawn, 1 skip.
# pool_sibling_stack <jf> <key> <ticket> <branch> <sibling> — gate 0c's stack
# arm (BH-6374). Requeue the row with stack_base=<branch>, its attempt, counts
# and hotfix flag kept, then add stack_base to the queue file. Says the stack
# line only when both the requeue and the rewrite worked. An abandoned ticket
# (QROW rc 1) is closed by QROW and its file is left as it is.
pool_sibling_stack() {
  local jf="$1" k="$2" t="$3" b="$4" s="$5" att d x hf meta
  att=$(jq -r '.attempt // 0' "$jf" 2>/dev/null); case "$att" in ''|*[!0-9]*) att=0 ;; esac
  d=$(jq -r '.deferrals // 0' "$jf" 2>/dev/null); case "$d" in ''|*[!0-9]*) d=0 ;; esac
  x=$(jq -r '.deaths // 0' "$jf" 2>/dev/null); case "$x" in ''|*[!0-9]*) x=0 ;; esac
  hf=$(jq -r '.hotfix // false' "$jf" 2>/dev/null)
  meta=$(jq -nc --argjson d "$d" --argjson x "$x" --arg sb "$b" --arg hf "$hf" \
    '{deferrals:$d,deaths:$x,stack_base:$sb} + (if $hf == "true" then {hotfix:true} else {} end)')
  if QROW requeue "$k" "sibling stack on $b (BH-6374)" "$att" "$meta" "$t"; then
    if jq --arg sb "$b" '. + {stack_base:$sb}' "$jf" > "$jf.sib.$$" 2>/dev/null && mv -f "$jf.sib.$$" "$jf"; then
      say "SIBLING_SERIAL $k stacks on $b (open PR of $s) — requeued with stack_base; spawns next tick"
      return 0
    fi
    rm -f "$jf.sib.$$"
    say "SIBLING_SERIAL $k: requeued with stack_base=$b but the queue file $jf could not be rewritten — re-checked next tick"
    return 1
  fi
  say "SIBLING_SERIAL $k: not stacked on $b — the ticket was abandoned by an operator, the row is closed and the queue file is left"
  return 1
}

