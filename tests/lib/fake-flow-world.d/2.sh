# tests/lib/fake-flow-world.d/2.sh: fake-world additions for the trigger (#9957).
# owner: BH-9924.2
#   ffw_underuse <h> <p> <since-epoch>   state/pool-underuse/<p>.json {since}
#   ffw_last_pass <h> <p> <epoch>        state/flow-agent/<p>/last-pass
#   ffw_pool_tick <p> <tick_at> <decisions-json>   the pool_tick_summary row
#                                        GET /api/pool/status answers
ffw_underuse() { mkdir -p "$1/state/pool-underuse"; printf '{"since":%s}\n' "$3" > "$1/state/pool-underuse/$2.json"; }
ffw_last_pass() { mkdir -p "$1/state/flow-agent/$2"; printf '%s\n' "$3" > "$1/state/flow-agent/$2/last-pass"; }
ffw_pool_tick() {
  ffw_sql "INSERT INTO pool_tick_summary (project, reported_at, summary_json, updated_at) VALUES (?,?,?,?)
           ON CONFLICT(project) DO UPDATE SET summary_json=excluded.summary_json, reported_at=excluded.reported_at, updated_at=excluded.updated_at" \
    "$1" "$2" "$(jq -nc --arg at "$2" --argjson d "$3" '{tick: "ok", last_tick: {at: $at}, decisions: $d}')" "$2" >/dev/null
}
