# BH-7190: this project's own cap row, `lane.fly-pool.<project>.pool_spawn_cap_per_key`
# (the lane-knob key form, bin/lib/lane-gate.sh _lg_setting_key). It wins over the
# fleet-wide row, so one project can run "never wait" while the rest keep the
# fleet value. Prints digits, or nothing for no row, a junk value or an illegal key.
pool_spawn_cap_project_row() {
  local k v
  k=$(printf 'lane.fly-pool.%s.pool_spawn_cap_per_key' "${P:-}" | tr '[:upper:]' '[:lower:]')
  case "$k" in *[!a-z0-9_.-]*) return 0 ;; esac
  [ "${#k}" -le 64 ] || return 0
  v=$("$HARNESS/bin/jobs-client.sh" setting-get "$k" 2>/dev/null) || v=""
  v=$(printf '%s' "$v" | tr -d '[:space:]')
  case "$v" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s\n' "$v"
}

# Load cap/window for this tick. Defaults: 2 / 86400.
pool_spawn_cap_load() {
  local v w
  v=$(pool_spawn_cap_project_row)
  [ -n "$v" ] || v=$("$HARNESS/bin/jobs-client.sh" setting-get pool_spawn_cap_per_key 2>/dev/null) || v=""
  case "$v" in ''|*[!0-9]*) v="${POOL_SPAWN_CAP_PER_KEY:-}" ;; esac
  case "$v" in ''|*[!0-9]*) v=2 ;; esac
  w=$("$HARNESS/bin/jobs-client.sh" setting-get pool_spawn_cap_window_s 2>/dev/null) || w=""
  case "$w" in ''|*[!0-9]*) w="${POOL_SPAWN_CAP_WINDOW_S:-}" ;; esac
  case "$w" in ''|*[!0-9]*) w=86400 ;; esac
  POOL_SPAWN_CAP=$v; POOL_SPAWN_CAP_WINDOW=$w
}

# pool_spawn_cap_check <key> -> rc 0 if under cap, 1 if cap reached.
pool_spawn_cap_check() {
  local key="${1:-}" now window limit f n ts nd
  f="$(pool_terminal_path "$key")"; f="${f%.terminal}.spawns"
  limit=${POOL_SPAWN_CAP:-2}; window=${POOL_SPAWN_CAP_WINDOW:-86400}
  now=$(date +%s)
  n=0
  if [ -f "$f" ]; then
    while read -r ts; do
      [ -n "$ts" ] || continue
      case "$ts" in *[!0-9]*) continue ;; esac
      [ "$((now - ts))" -le "$window" ] && n=$((n+1))
    done < "$f"
  fi
  # BH-5001: the rows count too, and the LARGER count decides. A row write that
  # failed in an outage leaves the DB short, and an undercount is a machine, so
  # the file can only raise the count; on a rebuilt hub with no file the rows
  # alone decide. rc 2 (no answer) leaves the file's count, as before.
  if command -v psr_spawn_count >/dev/null 2>&1 && nd=$(psr_spawn_count "$key" "$((now - window))"); then
    [ "$nd" -gt "$n" ] && n=$nd
  fi
  [ "$n" -lt "$limit" ]
}

# pool_spawn_cap_next_at <key> -> the epoch at which the key's in-window spawn
# count drops below the cap again (BH-4859): the in-window entries sorted
# oldest first, entry n-cap+1 plus the window plus one second, because
# pool_spawn_cap_check still counts an entry at exactly ts + window. Prints nothing when the key is
# not over the cap, so a caller says "when the window rolls" instead of a time.
pool_spawn_cap_next_at() {
  local key="${1:-}" now window limit f
  f="$(pool_terminal_path "$key")"; f="${f%.terminal}.spawns"
  [ -f "$f" ] || return 0
  limit=${POOL_SPAWN_CAP:-2}; window=${POOL_SPAWN_CAP_WINDOW:-86400}
  now=$(date +%s)
  awk -v now="$now" -v w="$window" '/^[0-9]+$/ && now - $0 <= w' "$f" | sort -n \
    | awk -v lim="$limit" -v w="$window" '{ t[NR] = $0 } END { k = NR - lim + 1; if (lim > 0 && k >= 1) print t[k] + w + 1 }'
}

# pool_spawn_cap_count <key> -> how many of the key's spawns are in the window.
pool_spawn_cap_count() {
  local f now
  f="$(pool_terminal_path "${1:-}")"; f="${f%.terminal}.spawns"
  [ -f "$f" ] || { echo 0; return 0; }
  now=$(date +%s)
  awk -v now="$now" -v w="${POOL_SPAWN_CAP_WINDOW:-86400}" '/^[0-9]+$/ && now - $0 <= w { n++ } END { print n + 0 }' "$f"
}

# pool_spawn_cap_record <key> -> append this attempt's epoch timestamp, and
# print it. BH-1279: the printed value is what the caller carries onto the
# machine json (spawn_cap_ts), so a reap that later learns the claim was
# REFUSED — never ran — can remove exactly this line with
# pool_spawn_cap_unrecord instead of a refusal counting the same as a real
# build forever.
pool_spawn_cap_record() { # <key> [machine]
  local key="${1:-}" f now
  f="$(pool_terminal_path "$key")"; f="${f%.terminal}.spawns"
  mkdir -p "$PDIR"
  now=$(date +%s)
  printf '%s\n' "$now" >> "$f"
  # BH-5001: the same line as a pool_spawns row. The machine is known only on
  # the reuse handoff; a spawn records before `fly machine run` has an id.
  command -v psr_spawn_add >/dev/null 2>&1 && { psr_spawn_add "$P" "$key" "$now" "${2:-}" >/dev/null 2>&1 || true; }
  printf '%s\n' "$now"
}

# pool_spawn_cap_unrecord <key> <ts> -> remove ONE entry equal to <ts> (the
# LAST matching line, in case two spawns landed in the same second) from the
# key's .spawns log.
#
# BH-1279: a claim REFUSED by job_open (RESULT "BUILD_DEFERRED REFUSED <scope>
# :: <reason>" — a phase-6 concurrency rule, a pause, or a stale retry, never
# an ordinary deferral) never started real work, so it must not count against
# POOL_SPAWN_CAP_PER_KEY. Before this fix every entry into spawn_one recorded
# unconditionally (BH-1075's own rule — a cap that only counted the attempts
# that worked could not bound a loop of attempts that did not), so a
# fleet-wide concurrency rule refusing every claim converted into per-key
# POOL_DEFER_TO_HUMAN parking within two ticks: 17 keys parked twice on
# 2026-09-21 alone. Only pool_spawn_cap_record ever wrote this line, on the
# SAME machine this reap is looking at, so removing exactly its own timestamp
# back out undoes exactly the one entry that spawn added — an ordinary
# deferral (busy slot, file overlap, push-rejected) still counts, because that
# machine genuinely ran.
pool_spawn_cap_unrecord() {
  local key="${1:-}" ts="${2:-}" f
  [ -n "$ts" ] || return 0
  case "$ts" in *[!0-9]*) return 0 ;; esac
  f="$(pool_terminal_path "$key")"; f="${f%.terminal}.spawns"
  if [ -f "$f" ]; then
    awk -v t="$ts" '
      $0 == t { last = NR }
      { line[NR] = $0 }
      END { for (i = 1; i <= NR; i++) if (i != last) print line[i] }
    ' "$f" > "$f.bh1279.$$" && mv "$f.bh1279.$$" "$f"
  fi
  # BH-5001: and ONE matching row, on whichever hub recorded it.
  command -v psr_spawn_remove >/dev/null 2>&1 && { psr_spawn_remove "$P" "$key" "$ts" || true; }
  return 0
}

