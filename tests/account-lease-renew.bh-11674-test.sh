#!/bin/bash
# tests/account-lease-renew.bh-11674-test.sh — BH-11674: the hub renews the
# account lease of a pool machine it still tracks.
#
# THE GAP (docs/notes/2026-12-09-BH-11583-progress-stop-rule.md): a lease is
# live while its file is younger than ACCOUNT_LEASE_TTL_SECS (10,800 s). A pool
# round has no total time limit now, so a live machine outlives its lease, the
# TTL sweep drops it, and the account can get one more session than its cap.
#
# THE FEATURE UNDER TEST (bin/lib/pool-account.sh): pool_account_prune, called
# once per hub tick, first runs pool_account_renew_live. A lease file
# state/quota/leases/<account>/<mid> whose machine has a tracking file
# state/fly-pool/*/<mid>.json, and that is ACCOUNT_LEASE_RENEW_S old or older,
# is touched and re-claimed on the shared row with cap 0.
#
#   R12  env unset: the renew age is 3600 (3595 s old: not renewed; 3605: renewed)
#   R1   live machine, lease 2 h old: mtime now, 1 claim with cap 0 and the
#        lease's project and key, ttl = the TTL
#   R2   no tracking file: untouched, 0 claims
#   R3   only `<mid>x.json`: untouched       R4  only `.<mid>.snapmt`: untouched
#   R5   JSON lease (the shape pool_account_lease writes)   R6  `project key ts` line
#   R7   no tracking file, past the TTL: pruned as before
#   R8   tracking file, past the TTL: renewed, not pruned
#   R9   a lease name with characters outside [A-Za-z0-9._-]: skipped
#   R10  claim rc 2: the next live lease is touched with no second POST
#   R11  renew_s=0: no renew; renew_s >= TTL: clamped to TTL/2
#   R13  POOL_ACCOUNT_DB_LEASES=0: touched, no POST
#
# 0 network: account_lease_claim is a fake that logs its arguments. The real
# pool_account_prune is the entry point (its one caller is the fly-pool tick).
# Run: HARNESS_TEST_SANDBOX=1 bash tests/account-lease-renew.bh-11674-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

mkdir -p "$T/h"
( cd "$DIR" && scratch_install_closure bin/lib/pool-account.sh "$T/h" ) >/dev/null 2>&1
LIB="$T/h/bin/lib/pool-account.sh"
[ -r "$LIB" ] && ok || { bad "pool-account.sh did not install"; exit 1; }
# One clock anchor; every mtime below is derived from it. # determinism: ok single anchor, every stamp derived
NOW=$(date -u +%s)

# box <name> — a fresh harness state tree; prints its root.
box() { local c="$T/b-$1"; mkdir -p "$c/state/quota/leases" "$c/state/fly-pool"; echo "$c"; }
# lease <root> <acct> <mid> <age-s> [json|line]
lease() {
  mkdir -p "$1/state/quota/leases/$2"
  local f="$1/state/quota/leases/$2/$3"
  if [ "${5:-json}" = json ]; then printf '{"project":"proj-%s","ticket_key":"KEY-%s","started_at":"2026-12-11T00:00:00Z"}\n' "$3" "$3" > "$f"
  else printf 'proj-%s KEY-%s 2026-12-11T00:00:00Z\n' "$3" "$3" > "$f"; fi
  touch -d "@$(( NOW - $4 ))" "$f"
}
# track <root> <project> <file-name> — a hub tracking file.
track() { mkdir -p "$1/state/fly-pool/$2"; echo '{}' > "$1/state/fly-pool/$2/$3"; }
age() { echo $(( $(date -u +%s) - $(stat -c %Y "$1") )); }
# prune <root> [VAR=value ...] — the real pool_account_prune; claims in <root>/claims.txt.
prune() {
  local c="$1"; shift
  : > "$c/claims.txt"
  ( export HARNESS="$c" CLAIMS="$c/claims.txt" CLAIM_RC="${CLAIM_RC:-0}"
    unset ACCOUNT_LEASE_RENEW_S ACCOUNT_LEASE_TTL_SECS POOL_ACCOUNT_DB_LEASES QUOTA_DIR
    for kv in "$@"; do export "${kv?}"; done
    bash -c 'account_lease_claim() { printf "%s|%s|%s|%s|%s|%s\n" "$@" >> "$CLAIMS"; return "$CLAIM_RC"; }
      . "$1"; pool_account_prune; echo "rc=$?"' _ "$LIB" ) > "$c/run.out" 2>&1
}
claims() { grep -c . "$1/claims.txt"; }
L() { echo "$1/state/quota/leases/$2/$3"; }

# R12 + R1 + R5: defaults, a live machine, a JSON lease
C=$(box r1); lease "$C" max1 m-live 7200; track "$C" project-3 m-live.json
lease "$C" max1 m-young 3595; track "$C" project-3 m-young.json
lease "$C" max1 m-edge 3605; track "$C" project-3 m-edge.json
prune "$C"
grep -q '^rc=0$' "$C/run.out" && ok || bad "R1: pool_account_prune must return 0 (got $(cat "$C/run.out"))"
[ "$(age "$(L "$C" max1 m-live)")" -lt 60 ] && ok || bad "R1: a tracked lease 2 h old must be touched (age now $(age "$(L "$C" max1 m-live)") s)"
grep -qxF 'max1|m-live|proj-m-live|KEY-m-live|0|10800' "$C/claims.txt" && ok || bad "R1/R5: want one claim 'max1|m-live|proj-m-live|KEY-m-live|0|10800' (got: $(cat "$C/claims.txt"))"
[ "$(age "$(L "$C" max1 m-young)")" -ge 3595 ] && ! grep -q '|m-young|' "$C/claims.txt" && ok || bad "R12: with ACCOUNT_LEASE_RENEW_S unset, a lease 3595 s old must not be renewed"
grep -q '|m-edge|' "$C/claims.txt" && ok || bad "R12: with ACCOUNT_LEASE_RENEW_S unset, a lease 3605 s old must be renewed (fallback 3600)"
[ "$(claims "$C")" = 2 ] && ok || bad "R1: want 2 claims (m-live, m-edge), got $(claims "$C")"

# R2 R3 R4: the witness is exactly <mid>.json
C=$(box r2); lease "$C" max2 m-dead 7200
lease "$C" max2 m-pre 7200; track "$C" p m-prex.json
lease "$C" max2 m-dot 7200; track "$C" p .m-dot.snapmt
prune "$C"
for m in m-dead m-pre m-dot; do
  [ "$(age "$(L "$C" max2 $m)")" -ge 7000 ] && ok || bad "R2-R4: lease $m with no exact tracking file must not be touched"
done
[ "$(claims "$C")" = 0 ] && ok || bad "R2-R4: want 0 claims, got: $(cat "$C/claims.txt")"

# R6: the fallback line shape
C=$(box r6); lease "$C" max3 m-line 7200 line; track "$C" project-2 m-line.json
prune "$C"
grep -qxF 'max3|m-line|proj-m-line|KEY-m-line|0|10800' "$C/claims.txt" && ok || bad "R6: a 'project key ts' lease must claim with its project and key (got: $(cat "$C/claims.txt"))"

# R7 R8: past the TTL
C=$(box r7); lease "$C" max4 m-gone 11000; lease "$C" max4 m-long 11000; track "$C" p m-long.json
prune "$C"
[ ! -e "$(L "$C" max4 m-gone)" ] && ok || bad "R7: an untracked lease past the TTL must be pruned as before"
[ -e "$(L "$C" max4 m-long)" ] && [ "$(age "$(L "$C" max4 m-long)")" -lt 60 ] && ok || bad "R8: a tracked lease past the TTL must be renewed, not pruned"

# R9: a name with bad characters
C=$(box r9); lease "$C" max5 'm bad' 7200; track "$C" p 'm bad.json'
prune "$C"
[ "$(claims "$C")" = 0 ] && [ "$(age "$(L "$C" max5 'm bad')")" -ge 7000 ] && ok || bad "R9: a lease name with a space must be skipped (claims: $(cat "$C/claims.txt"))"

# R10: rc 2 stops the shared calls for this process
C=$(box r10); lease "$C" max6 m-a 7200; track "$C" p m-a.json; lease "$C" max6 m-b 7200; track "$C" p m-b.json
CLAIM_RC=2 prune "$C"
[ "$(claims "$C")" = 1 ] && ok || bad "R10: after a claim rc 2, no second POST in the same run (got $(claims "$C"))"
[ "$(age "$(L "$C" max6 m-b)")" -lt 60 ] && ok || bad "R10: the second live lease must still be touched"

# R11: off, and clamped
C=$(box r11); lease "$C" max7 m-x 7200; track "$C" p m-x.json
prune "$C" ACCOUNT_LEASE_RENEW_S=0
[ "$(claims "$C")" = 0 ] && [ "$(age "$(L "$C" max7 m-x)")" -ge 7000 ] && ok || bad "R11: ACCOUNT_LEASE_RENEW_S=0 must renew nothing"
C=$(box r11b); lease "$C" max7 m-y 5500; track "$C" p m-y.json
prune "$C" ACCOUNT_LEASE_RENEW_S=99999
[ "$(claims "$C")" = 1 ] && ok || bad "R11: a renew age >= the TTL must be clamped to TTL/2 (5400), so a 5500 s lease is renewed (claims $(claims "$C"))"
C=$(box r11c); lease "$C" max7 m-z 600; track "$C" p m-z.json
prune "$C" ACCOUNT_LEASE_RENEW_S=500
[ "$(claims "$C")" = 1 ] && ok || bad "R11: the env value must be read (500 s: a 600 s lease is renewed)"

# R13: the shared half off
C=$(box r13); lease "$C" max1 m-off 7200; track "$C" p m-off.json
prune "$C" POOL_ACCOUNT_DB_LEASES=0
[ "$(claims "$C")" = 0 ] && [ "$(age "$(L "$C" max1 m-off)")" -lt 60 ] && ok || bad "R13: with the shared half off, the file is touched and no POST is sent"

# The knob is registered where the fly-pool lane reads it.
K="$DIR/catalog/lanes.d/fly-pool.knobs.d/ACCOUNT_LEASE_RENEW_S.json"
[ "$(jq -r '.env + " " + (.default|tostring) + " " + .read_in' "$K" 2>/dev/null)" = "ACCOUNT_LEASE_RENEW_S 3600 bin/lib/pool-account.sh" ] && ok || bad "K1: $K must register ACCOUNT_LEASE_RENEW_S, default 3600, read_in bin/lib/pool-account.sh"

echo "account-lease-renew.bh-11674: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
