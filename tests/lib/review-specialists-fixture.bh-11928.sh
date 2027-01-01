#!/bin/bash
# tests/lib/review-specialists-fixture.bh-11928.sh — the layer the BH-11928 suites
# add on top of tests/lib/lead-worklist-fixture.bh-4956.sh and
# tests/lib/lead-gates-fixture.bh-5875.sh. Sourced after both, never run.
# rsf_setup (after lwf_setup and lgf_setup):
#   - starts the REAL jobs worker (tests/lib/review-plan-worker.bh-11928.mjs);
#     rc 3 when node:sqlite is missing;
#   - a curl in front of the fixture's: /api/review-plan* goes to that worker.
#     Each call is one line of $T/log/rp. $FX/rp.fail = 500, rp.fail1 = one 500; $FX/rp.none = 404 (a worker with no such route);
#   - a gh in front of the fixture's: GET pulls/<n> answers body $FX/prbody.<n>
#     and head.ref $FX/ref.<n> when prbody.<n> exists; GET issues/<n> answers
#     $FX/issue.<n> (absent = 404), $FX/issuefail = 500. POST pulls/<n>/reviews
#     logs `<n> <event>` to $T/log/reviews and keeps the body in $T/log/review-body;
#   - a job artifact PUT is kept as $T/art/<job>.<kind>. GET answers the kept lens_*
#     ones, and the lead report too when $FX/art.report exists (without it a second
#     run of one job key in a case would replay the first run's report);
#   - the spend of today: stage review-access is the lwf fixture's ($FX/spend.usd,
#     spend.fail); any other review-* stage is $FX/spend.<stage> (absent = 0, FAIL = 500);
#   - $FX/ladder.<role> (`<model> <runner>` lines) is that role's model route.
# rsf_reset: the seeded rules again, and no plan, tier or cost row.
# rsf_plan <pr> <head>: rs_plan in a shell that loads what bin/lead-review.sh
#   loads before it (the jobs client, gh-rest). RC = its rc, $T/plan.log = its log.
# Helpers: rsf_sql, rsf_get, rsf_row <head> <lens> <column>, rsf_rows <head>,
# rsf_rule <key> <value>, rsf_tier <pr> <head> <tier>, rsf_pr <pr> <head> [issue].

rsf_setup() {
  local i real
  real="$RSF_CURL"
  : > "$T/rp.log"; mkdir -p "$T/art"
  node "$LWF_SRC/tests/lib/review-plan-worker.bh-11928.mjs" "$T/rp.log" > "$T/rp.port" 2> "$T/rp.err" &
  RSF_PID=$!
  for i in $(seq 1 200); do
    [ -s "$T/rp.port" ] && break
    kill -0 "$RSF_PID" 2>/dev/null || break
    sleep 0.1
  done
  if [ ! -s "$T/rp.port" ]; then wait "$RSF_PID"; return $?; fi
  RSF_URL="http://127.0.0.1:$(cat "$T/rp.port")"
  mv "$T/fakebin/curl" "$T/fakebin/curl.lgf"
  cat > "$T/fakebin/curl" <<EOS
#!/bin/bash
url=""; args=()
for a in "\$@"; do
  case "\$a" in https://jobs.test/*) url="\$a"; a="$RSF_URL\${a#https://jobs.test}" ;; esac
  args+=("\$a")
done
case "\$url" in
  https://jobs.test/api/review-plan*)
    printf '%s\n' "\${url#https://jobs.test}" >> "$T/log/rp"
    [ -e "$FX/rp.fail1" ] && { rm -f "$FX/rp.fail1"; printf '{"error":"fixture outage"}\n500'; exit 0; }
    [ -e "$FX/rp.fail" ] && { printf '{"error":"fixture outage"}\n500'; exit 0; }
    [ -e "$FX/rp.none" ] && { printf '{"error":"unknown endpoint"}\n404'; exit 0; }
    exec "$real" "\${args[@]}" ;;
  https://jobs.test/api/jobs/*/artifacts)
    j="\${url#https://jobs.test/api/jobs/}"; j="\${j%/artifacts}"; m=GET; b=""; prev=""
    for a in "\$@"; do case "\$prev" in -X) m="\$a" ;; --data-binary) b="\$a" ;; esac; prev="\$a"; done
    if [ "\$m" = PUT ]; then
      case "\$b" in @*) b=\$(cat "\${b#@}") ;; esac
      printf '%s' "\$b" > "$T/art/\$j.\$(jq -r .artifact_kind <<<"\$b")"
    else
      set -- "$T/art/\$j".lens_*; [ ! -e "$FX/art.report" ] || set -- "\$@" "$T/art/\$j.lead_review_report"
      cat "\$@" 2>/dev/null | jq -sc '{artifacts:.}'; printf 200; exit 0
    fi ;;
  https://jobs.test/api/metrics/llm-spend*stage=review-*)
    st="\${url##*stage=}"; st="\${st%%&*}"
    if [ "\$st" != review-access ]; then
      u=\$(cat "$FX/spend.\$st" 2>/dev/null || echo 0)
      [ "\$u" != FAIL ] || { printf '{"error":"fixture outage"}\n500'; exit 0; }
      printf '{"usd":%s}\n200' "\$u"; exit 0
    fi ;;
  https://jobs.test/api/model-routes/*)
    r="\${url##*/}"; r="\${r%%\?*}"
    if [ -r "$FX/ladder.\$r" ]; then
      jq -Rnc '{source:"hub", ladder:([inputs | split(" ")] | to_entries | map({position:.key, model:.value[0], runner:.value[1]}))}' "$FX/ladder.\$r"
      printf 200; exit 0
    fi ;;
esac
exec "$T/fakebin/curl.lgf" "\$@"
EOS
  mv "$T/fakebin/gh" "$T/fakebin/gh.lgf"
  cat > "$T/fakebin/gh" <<EOS
#!/bin/bash
a="\$*"
if [[ "\$a" =~ GET\ repos/[^/]+/[^/]+/issues/([0-9]+)(\ |\$) ]]; then
  n="\${BASH_REMATCH[1]}"; printf '%s\n' "\$a" >> "$T/log/gh"
  if [ -e "$FX/issuefail" ]; then printf 'HTTP/2 500\r\n\r\n{"message":"fixture outage"}'; exit 1; fi
  if [ ! -r "$FX/issue.\$n" ]; then printf 'HTTP/2 404\r\n\r\n{"message":"Not Found"}'; exit 1; fi
  printf 'HTTP/2 200\r\n\r\n'; cat "$FX/issue.\$n"; exit 0
fi
if [[ "\$a" =~ GET\ repos/[^/]+/[^/]+/pulls/([0-9]+)(\ |\$) ]] && [ -r "$FX/prbody.\${BASH_REMATCH[1]}" ]; then
  n="\${BASH_REMATCH[1]}"; printf '%s\n' "\$a" >> "$T/log/gh"
  printf 'HTTP/2 200\r\n\r\n'
  jq -nc --arg s "\$(cat "$FX/head.\$n")" --rawfile b "$FX/prbody.\$n" --arg r "\$(cat "$FX/ref.\$n" 2>/dev/null)" \
    '{state:"open", head:{sha:\$s, ref:\$r}, base:{ref:"main"}, user:{login:"cromford[bot]"}, labels:[], title:"t", body:\$b}'
  exit 0
fi
if [[ "\$a" =~ -X\ POST\ repos/[^/]+/[^/]+/pulls/([0-9]+)/reviews ]]; then
  n="\${BASH_REMATCH[1]}"; ev=""
  for x in "\$@"; do
    case "\$x" in event=*) ev="\${x#event=}" ;; body=@*) cat "\${x#body=@}" > "$T/log/review-body" ;; body=*) printf '%s' "\${x#body=}" > "$T/log/review-body" ;; esac
  done
  printf '%s %s\n' "\$n" "\$ev" >> "$T/log/reviews"; printf 'HTTP/2 200\r\n\r\n{"id":1}'; exit 0
fi
if [[ "\$a" =~ GET\ repos/[^/]+/[^/]+/pulls/[0-9]+/reviews ]]; then printf 'HTTP/2 200\r\n\r\n[]'; exit 0; fi
exec "$T/fakebin/gh.lgf" "\$@"
EOS
  chmod +x "$T/fakebin/curl" "$T/fakebin/gh"
  rsf_sql "CREATE TABLE rsf_seed AS SELECT * FROM settings WHERE key LIKE 'review.specialist%'"
}
rsf_stop() { [ -n "${RSF_PID:-}" ] && kill "$RSF_PID" 2>/dev/null; return 0; }
rsf_sql() { local o; o=$("$RSF_CURL" -sS -X POST --data-binary "$1" "$RSF_URL/__sql"); [ "$o" = '{"ok":true}' ] || bad "fixture SQL: $o"; }
rsf_get() { "$RSF_CURL" -sS -X POST --data-binary "$1" "$RSF_URL/__get"; }
rsf_reset() {
  lgf_reset "${1:-none}"
  rsf_sql "DELETE FROM review_plan; DELETE FROM risk_tiers; DELETE FROM cost_rows;
    DELETE FROM settings WHERE key LIKE 'review.specialist%'; INSERT INTO settings SELECT * FROM rsf_seed;"
  : > "$T/rp.log"; scratch_rm "$T/art"; mkdir -p "$T/art"
}
rsf_rule() { rsf_sql "INSERT INTO settings (key,value,note,actor,updated_at) VALUES ('$1','$2','fixture rule','test','2026-12-28T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value"; }
rsf_tier() { rsf_sql "INSERT INTO risk_tiers (repo,pr,head_sha,tier,mode,created_at) VALUES ('$BH',$1,'$2','$3','shadow','2026-12-28T00:00:00Z')"; }
rsf_pr() {
  echo "$2" > "$FX/head.$1"; echo "ticket/bh-55" > "$FX/ref.$1"
  printf 'What changed.\n%s\n' "${3:+Closes #$3}" > "$FX/prbody.$1"
}
rsf_row() { rsf_get "SELECT $3 AS v FROM review_plan WHERE head_sha='$1' AND lens='$2'" | jq -r '.[0] | if . == null then "NOROW" else (.v // "null" | tostring) end'; }
rsf_rows() { rsf_get "SELECT COUNT(*) AS n FROM review_plan WHERE head_sha='$1'" | jq -r '.[0].n'; }
rsf_plan() {
  RC=0
  ( cd "$T" && HARNESS="$H" FLEET_CONF="$H/fleet.conf" bash -c '
      log() { printf "%s\n" "$*"; }
      . "$HARNESS/bin/jobs-client.sh"; . "$HARNESS/bin/lib/gh-rest.sh"
      . "$HARNESS/bin/lib/review-specialists.sh" || exit 97
      rs_plan "$1" "$2" "$3" cromford' _ "$BH" "$1" "$2" ) > "$T/plan.log" 2>&1 || RC=$?
}
