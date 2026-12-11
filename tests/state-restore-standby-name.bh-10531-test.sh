#!/bin/bash
# tests/state-restore-standby-name.bh-10531-test.sh — the `of` field of the
# standby report bin/state-restore.sh --standby POSTs to the watchdog's
# /api/standby/<self> (BH-10531 item 6, child BH-10531.5).
#
# The watchdog's failoverTick compares that `of` with the lease holder, which is
# a box NAME (box-hub). The installer's cron passes the hub ID as <box>,
# so a report that says `of: <box>` never matches and no standby is ever
# eligible. The report now names the hub by the first word of
# <live>/state/standby-of when that word is [a-z0-9-]+, else <box>. The
# watermark keeps the bucket id, so the up-to-date check still matches.
#
# Same rig as tests/state-restore-standby.bh-401-test.sh (copied, not sourced):
# a fake S3 behind an `aws s3api` stand-in, a curl stand-in that records the
# POST body, and the REAL bin/state-backup.sh making the hub's object.
#
# What is proved here:
#   N1  standby-of "box-hub hub-fixture-id" (the installer's format):
#       report of = box-hub; watermark of = hub-fixture-id; the next
#       run is `up to date` and reports of = box-hub again;
#   N2  no standby-of: report of = hub-fixture-id;
#   N3  standby-of whose first word is not [a-z0-9-]+ ("Bad_Name!"): report
#       of = hub-fixture-id.
# Run from anywhere: tests/state-restore-standby-name.bh-10531-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

NOW1=1789514400             # 2026-09-15T23:20:00Z
TS1=20260915T232000Z
HUBID=hub-fixture-id
HUBNAME=box-hub

mkdir -p "$T/fakebin"
touch "$T/curl.log"

if ! command -v age >/dev/null 2>&1; then
  cat > "$T/fakebin/age" <<'SH'
#!/bin/bash
if [ "${1:-}" = "-d" ]; then
  shift; ID=""; FILE=""
  while [ $# -gt 0 ]; do
    case "$1" in -i) ID="${2:-}"; shift 2 ;; -*) shift ;; *) FILE="$1"; shift ;; esac
  done
  if [ -n "$ID" ] && ! grep -qx 'stand-in-key-material-not-a-real-identity' "$ID" 2>/dev/null; then
    echo "age: no identity matched any of the recipients" >&2; exit 1
  fi
  if [ -n "$FILE" ]; then exec base64 -d -- "$FILE"; fi
  exec base64 -d
fi
exec base64
SH
  chmod +x "$T/fakebin/age"
fi
if ! command -v age-keygen >/dev/null 2>&1; then
  cat > "$T/fakebin/age-keygen" <<'SH'
#!/bin/bash
OUT=""
while [ $# -gt 0 ]; do case "$1" in -o) OUT="${2:-}"; shift 2 ;; *) shift ;; esac; done
[ -n "$OUT" ] && printf 'stand-in-key-material-not-a-real-identity\n' > "$OUT"
printf 'Public key: age1standin-recipient-not-a-real-key\n' >&2
SH
  chmod +x "$T/fakebin/age-keygen"
fi
if ! command -v zstd >/dev/null 2>&1; then
  printf '#!/bin/bash\nexec cat\n' > "$T/fakebin/zstd"
  chmod +x "$T/fakebin/zstd"
fi
printf '#!/bin/bash\necho "*/15 * * * * true"\n' > "$T/fakebin/crontab"
printf '#!/bin/bash\necho 0000000000000000000000000000000000000000\n' > "$T/fakebin/git"
chmod +x "$T/fakebin/crontab" "$T/fakebin/git"

# curl stand-in: argv to $T/curl.log, the --data body to $T/curl.body (last
# call wins). No network.
cat > "$T/fakebin/curl" <<SH
#!/bin/bash
printf '%s\n' "\$@" >> "$T/curl.log"; echo >> "$T/curl.log"
while [ \$# -gt 0 ]; do
  case "\$1" in --data) printf '%s\n' "\${2:-}" > "$T/curl.body"; shift 2 ;; *) shift ;; esac
done
exit 0
SH
chmod +x "$T/fakebin/curl"

cat > "$T/fakebin/aws" <<SH
#!/bin/bash
S3ROOT="$T/s3"; S3META="$T/s3meta"
mkdir -p "\$S3ROOT" "\$S3META"
printf '%s\n' "\$*" >> "\$S3ROOT/calls.log"
VERB=""
if [ "\${1:-}" = s3api ]; then VERB="\${2:-}"; shift 2; fi
BUCKET=""; KEY=""; BODY=""; PREFIX=""; META=""; OUTFILE=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    --bucket) BUCKET="\$2"; shift 2 ;;
    --key) KEY="\$2"; shift 2 ;;
    --body) BODY="\$2"; shift 2 ;;
    --prefix) PREFIX="\$2"; shift 2 ;;
    --metadata) META="\$2"; shift 2 ;;
    --endpoint-url|--output|--region|--continuation-token) shift 2 ;;
    --*) shift ;;
    *) OUTFILE="\$1"; shift ;;
  esac
done
case "\$VERB" in
  put-object)
    mkdir -p "\$(dirname "\$S3ROOT/\$BUCKET/\$KEY")" "\$(dirname "\$S3META/\$BUCKET/\$KEY")"
    cp "\$BODY" "\$S3ROOT/\$BUCKET/\$KEY" || exit 253
    printf '%s\n' "\${META#sha256=}" > "\$S3META/\$BUCKET/\$KEY"
    printf '{"ETag":"stub"}\n' ;;
  head-object)
    [ -f "\$S3ROOT/\$BUCKET/\$KEY" ] || exit 254
    printf '{"ContentLength":%s,"Metadata":{"sha256":"%s"}}\n' \
      "\$(stat -c%s "\$S3ROOT/\$BUCKET/\$KEY")" "\$(cat "\$S3META/\$BUCKET/\$KEY" 2>/dev/null)" ;;
  list-objects-v2)
    [ -d "\$S3ROOT/\$BUCKET" ] || { printf '{"Contents":[]}\n'; exit 0; }
    find "\$S3ROOT/\$BUCKET" -type f -printf '%s\t%P\n' \
      | awk -F'\t' -v p="\$PREFIX" 'index(\$2, p) == 1' | LC_ALL=C sort -k2 \
      | jq -R -n -c '{Contents: [inputs | split("\t") | {Key: .[1], Size: (.[0] | tonumber)}]}' ;;
  get-object)
    [ -f "\$S3ROOT/\$BUCKET/\$KEY" ] || exit 254
    cp "\$S3ROOT/\$BUCKET/\$KEY" "\$OUTFILE" || exit 253
    printf '{"ContentLength":%s}\n' "\$(stat -c%s "\$OUTFILE")" ;;
  *) exit 252 ;;
esac
SH
chmod +x "$T/fakebin/aws"

AGEPUB=$(PATH="$T/fakebin:$PATH" age-keygen -o "$T/age.key" 2>&1 | sed -n 's/^Public key: //p')
[ -n "$AGEPUB" ] && ok || bad "setup: age-keygen gave no public key"

# ── the hub (bucket prefix = its box-id) and its object ─────────────────────
S3ENV=$(printf 'BACKUP_S3_ENDPOINT=https://s3.test.invalid\nBACKUP_S3_BUCKET=bkt\nBACKUP_S3_ACCESS_KEY_ID=akid-fixture-10531\nBACKUP_S3_SECRET_ACCESS_KEY=sak-fixture-10531\n')
mkdir -p "$T/hub/env" "$T/hub/state" "$T/hub/logs" "$T/hub-orch" "$T/checkout" "$T/s3"
{ printf '%s\n' "$S3ENV"; printf 'BACKUP_AGE_RECIPIENT=%s\n' "$AGEPUB"; } > "$T/hub/env/global.env"
printf '%s\n' "$HUBID" > "$T/hub/state/box-id"
printf '%s\n' "$HUBNAME" > "$T/hub/state/box-name"
printf '{"hub":"state"}\n' > "$T/hub/state/x.json"
printf 'orchestrator payload\n' > "$T/hub-orch/o.txt"
env PATH="$T/fakebin:$PATH" HARNESS_ROOT="$T/hub" HARNESS_CHECKOUT="$T/checkout" \
    ORCHESTRATOR_DIR="$T/hub-orch" ETC_HARNESS_ENV="$T/no-such-etc" BACKUP_NOW="$NOW1" \
    bash "$DIR/bin/state-backup.sh" > "$T/backup.out" 2>&1
BRC=$?
[ "$BRC" -eq 0 ] && ok || bad "setup: bin/state-backup.sh exited $BRC ($(tail -3 "$T/backup.out"))"
[ -f "$T/s3/bkt/$HUBID/$TS1.tar.zst" ] && ok || bad "setup: no object at $HUBID/$TS1.tar.zst"

# ── the standby ─────────────────────────────────────────────────────────────
SB="$T/sb"
mkdir -p "$SB/env"
printf '%s\n' "$S3ENV" > "$SB/env/global.env"
printf 'wdsecret-fixture-10531\n' > "$SB/env/.watchdog-secret"

mklive() { # mklive <live> <orch>
  mkdir -p "$1/logs" "$1/flags" "$1/state" "$1/env" "$2"
  printf 'standby-box\n' > "$1/state/box-id"
}
# state/standby-of exactly as bin/standby-install.sh writes it.
SBFMT=$(sed -n "s/^printf '\\([^']*\\)' \"\\\$HUB_NAME\" \"\\\$HUB_ID\".*/\\1/p" "$DIR/bin/standby-install.sh")
[ -n "$SBFMT" ] && ok || bad "setup: bin/standby-install.sh no longer writes state/standby-of as printf '<fmt>' \"\$HUB_NAME\" \"\$HUB_ID\""
sbof() { # sbof <file> <hub-name> <hub-id>
  # shellcheck disable=SC2059  # the format IS the installer's
  printf "$SBFMT" "$2" "$3" > "$1"
}
# The production entry point, as the installer's cron drives it: <box> = hub id.
rs() { # rs <live> <orch>
  rm -f "$T/curl.body"
  env -u HARNESS_SECRET -u JOBS_URL PATH="$T/fakebin:$PATH" HARNESS_ROOT="$SB" ETC_HARNESS_ENV="$T/no-such-etc" \
      BOX_NAME=standby-box WATCHDOG_URL=https://wd.test.invalid \
      bash "$DIR/bin/state-restore.sh" "$HUBID" latest --apply --standby --identity "$T/age.key" \
      --live "$1" --orchestrator-live "$2" > "$T/rs.out" 2>&1
}
body_of() { jq -r '.of // "<none>"' "$T/curl.body" 2>/dev/null || echo "<no body>"; }

# ── N1: standby-of names the hub; the report says its name ──────────────────
mklive "$T/l1" "$T/o1"
sbof "$T/l1/state/standby-of" "$HUBNAME" "$HUBID"
rs "$T/l1" "$T/o1"; RC=$?
[ "$RC" -eq 0 ] && ok || bad "N1: the stream run exited $RC ($(tail -5 "$T/rs.out"))"
[ "$(body_of)" = "$HUBNAME" ] && ok || bad "N1: report of = $(body_of), want $HUBNAME"
[ "$(jq -c '[.snapshot,.ok]' "$T/curl.body" 2>/dev/null)" = "[\"$TS1\",true]" ] \
  && ok || bad "N1: report body is $(cat "$T/curl.body" 2>/dev/null)"
[ "$(jq -r .of "$T/l1/state/standby-stream.json" 2>/dev/null)" = "$HUBID" ] \
  && ok || bad "N1: watermark of = $(jq -r .of "$T/l1/state/standby-stream.json" 2>/dev/null), want the bucket id $HUBID"
# a second run on the same snapshot is up to date and reports the name again
rs "$T/l1" "$T/o1"; RC=$?
[ "$RC" -eq 0 ] && grep -qx "up to date $TS1" "$T/rs.out" \
  && ok || bad "N1: the re-run is not up to date (rc $RC): $(cat "$T/rs.out")"
[ "$(body_of)" = "$HUBNAME" ] && ok || bad "N1: up-to-date report of = $(body_of), want $HUBNAME"

# ── N2: no standby-of keeps <box> ───────────────────────────────────────────
mklive "$T/l2" "$T/o2"
rs "$T/l2" "$T/o2"; RC=$?
[ "$RC" -eq 0 ] && ok || bad "N2: the stream run exited $RC ($(tail -5 "$T/rs.out"))"
[ "$(body_of)" = "$HUBID" ] && ok || bad "N2: report of = $(body_of), want $HUBID"

# ── N3: a first word that is not [a-z0-9-]+ keeps <box> ─────────────────────
mklive "$T/l3" "$T/o3"
printf 'Bad_Name! %s\n' "$HUBID" > "$T/l3/state/standby-of"
rs "$T/l3" "$T/o3"; RC=$?
[ "$RC" -eq 0 ] && ok || bad "N3: the stream run exited $RC ($(tail -5 "$T/rs.out"))"
[ "$(body_of)" = "$HUBID" ] && ok || bad "N3: report of = $(body_of), want $HUBID"

echo "state-restore-standby-name: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
