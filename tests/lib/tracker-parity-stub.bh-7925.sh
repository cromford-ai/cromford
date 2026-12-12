#!/bin/bash
# tests/lib/tracker-parity-stub.bh-7925.sh — the offline Jira and Linear
# setups that bin/tracker-parity.sh drives the 11 contract verbs against
# (BH-7925). Sourced; defines functions, writes nothing at source time.
#
#   parity_setup_jira <root>     jira_stub_setup (tests/lib/tracker-jira-stub.sh)
#                                plus a wrapper curl first on PATH for the
#                                routes that stub does not play: the createmeta
#                                reads, POST /rest/api/3/issue (answers
#                                CROM-77) and POST /rest/api/3/issueLink
#   parity_setup_linear <root>   trk_stub_install (tests/lib/trk-linear-stub.bh-8450.sh)
#                                plus a wrapper curl for TrkTeam, TrkCreate
#                                (answers CRO-77), TrkRelate and TrkSearch
#
# Each setup works in its own <root>, so the two never share a stub state, and
# each one exports what the driver reads:
#   PARITY_PROJECT  the harness project (jproj | linproj)
#   PARITY_T        the ticket every verb but create names (it has a label)
#   PARITY_PARENT   the --parent of the create
#   PARITY_BLOCKER  the --blocked-by of the create
#   PARITY_LABEL    a label the team has and PARITY_T does not carry, so
#                   label_add then label_remove both send their write
#   PARITY_STATUS   the status transition asks for (done)
#   PARITY_SEARCH   a word in PARITY_T's title
#   PARITY_WRITES   the file the write requests land in, one per line
# Each also writes a fleet.conf line and copies bin/fleet-conf.sh, so
# tracker_waiting_on reaches the real bin/triage-gate.sh.
#
# No network. An unknown host is logged as `OFFBASE <method> <url>` in
# $PARITY_OFFBASE and the request fails (curl rc 7). PARITY_LINEAR_API (a test
# seam) moves the Linear calls to another host, which the wrapper refuses. Every fake value holds the
# word fixture or example.
# shellcheck shell=bash

_parity_here() { cd "$(dirname "${BASH_SOURCE[0]}")" && pwd; }

# _parity_fleet <root> <project> — fleet.conf and bin/fleet-conf.sh under
# <root>/h, column 4 `-` (the tracker_adapter row decides the tracker).
_parity_fleet() {
  local root="$1" p="$2" here
  here=$(_parity_here) || return 1
  mkdir -p "$root/h/bin" || return 1
  cp "$here/../../bin/fleet-conf.sh" "$root/h/bin/" || return 1
  printf '# <project> <repo> <prod> <board-api-prefix> <offset>\n%s  o/%s  https://%s.example  -  9\n' "$p" "$p" "$p" > "$root/h/fleet.conf"
  export FLEET_CONF="$root/h/fleet.conf" GH_ETAG=0
}

parity_setup_jira() {
  local root="${1:-}" here
  [ -n "$root" ] || return 1
  here=$(_parity_here) || return 1
  # shellcheck source=tests/lib/tracker-jira-stub.sh
  . "$here/tracker-jira-stub.sh" || return 1
  jira_stub_setup "$root" || return 1
  _parity_fleet "$root" jproj || return 1
  jira_set tracker_jira.jproj.status_map "done=Done;review=In Progress"
  # The created issue, as the stub serves it on the read-back (the state copy
  # wins over the fixture dir).
  jq '.key = "CROM-77" | .id = "10077" | .fields.summary = "Parity create probe" | .fields.labels = ["ai-build"]' \
    "$JIRA_STUB_FIX/issue-CROM-2.json" > "$JIRA_STUB_STATE/issue-CROM-77.json" || return 1
  mkdir -p "$root/pstub" || return 1
  export PARITY_JSTUB_CURL="$root/jstub/curl" PARITY_OFFBASE="$JIRA_STUB_STATE/requests.all"
  cat > "$root/pstub/curl" <<'SH'
#!/bin/bash
S="$JIRA_STUB_STATE"; m=GET; url=""; data=""; out=""; fmt=""; a=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    -X) m="$2"; shift ;;
    --data-binary|-d) data="${2#@}"; shift ;;
    -o) out="$2"; shift ;;
    -w) fmt="$2"; shift ;;
    -m|--max-time|--connect-timeout|-u|-H) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
emit() { # emit <code> <body>
  if [ -n "$out" ]; then printf '%s' "$2" > "$out"; else printf '%s' "$2"; fi
  [ -n "$fmt" ] && printf '%s' "$fmt" | sed "s/%{http_code}/$1/g"
  exit 0
}
case "$url" in
  "$JIRA_STUB_GW"/*) path="${url#"$JIRA_STUB_GW"}"; path="${path%%\?*}" ;;
  *) exec "$PARITY_JSTUB_CURL" "${a[@]}" ;;
esac
case "$m $path" in
  "GET /rest/api/3/issue/createmeta/CROM/issuetypes")
    printf '%s %s\n' "$m" "$path" | tee -a "$S/requests.all" >> "$S/requests"
    emit 200 '{"issueTypes":[{"id":"10001","name":"Task"}]}' ;;
  "GET /rest/api/3/issue/createmeta/CROM/issuetypes/10001")
    printf '%s %s\n' "$m" "$path" | tee -a "$S/requests.all" >> "$S/requests"
    emit 200 '{"fields":[{"fieldId":"summary"},{"fieldId":"labels"},{"fieldId":"parent"}]}' ;;
  "POST /rest/api/3/issue")
    printf '%s %s\n' "$m" "$path" | tee -a "$S/requests.all" >> "$S/requests"
    echo "create CROM-77 $(jq -r '.fields.parent.key // "-"' "$data")" >> "$S/writes"
    emit 201 '{"id":"10077","key":"CROM-77","self":"https://api.atlassian.com/ex/jira/33333333-3333-3333-3333-333333333333/rest/api/3/issue/10077"}' ;;
  "POST /rest/api/3/issueLink")
    printf '%s %s\n' "$m" "$path" | tee -a "$S/requests.all" >> "$S/requests"
    echo "link $(jq -r '[.type.name, .outwardIssue.key, .inwardIssue.key] | join(" ")' "$data")" >> "$S/writes"
    emit 201 '' ;;
esac
exec "$PARITY_JSTUB_CURL" "${a[@]}"
SH
  chmod +x "$root/pstub/curl" || return 1
  export PATH="$root/pstub:$PATH"
  export PARITY_PROJECT=jproj PARITY_T=CROM-1 PARITY_PARENT=CROM-2 PARITY_BLOCKER=CROM-3
  export PARITY_LABEL=parity-probe PARITY_STATUS=done PARITY_SEARCH=ledger
  export PARITY_WRITES="$JIRA_STUB_STATE/writes"
}

parity_setup_linear() {
  local root="${1:-}" here
  [ -n "$root" ] || return 1
  here=$(_parity_here) || return 1
  # shellcheck source=tests/lib/trk-linear-stub.bh-8450.sh
  . "$here/trk-linear-stub.bh-8450.sh" || return 1
  trk_stub_install "$root/lstub" || return 1
  mkdir -p "$root/ls" "$root/lfix" "$root/h/env" "$root/h/state" "$root/h/logs" "$root/pstub" || return 1
  # A scratch copy of the fixtures: the created issue CRO-77 is added to it.
  cp "$here/../fixtures/tracker-linear/"*.json "$root/lfix/" || return 1
  jq '.data.issue.id = "00000000-0000-0000-0000-100000000077" | .data.issue.identifier = "CRO-77" | .data.issue.title = "Parity create probe"' \
    "$root/lfix/issue-CRO-2.json" > "$root/lfix/issue-CRO-77.json" || return 1
  export TL_STATE="$root/ls" TL_FIX="$root/lfix" TL_KEY_EXPECT=lin-api-fixture-parity-7925
  export HARNESS="$root/h" HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.example JOBS_RETRIES=0 JOBS_TIMEOUT=5
  # PARITY_LINEAR_API is a test seam: a suite points it at another host to
  # prove the wrapper refuses it (OFFBASE), and the driver fails the run.
  export TRK_LINEAR_API="${PARITY_LINEAR_API:-https://linear.example/graphql}" PARITY_OFFBASE="$root/ls/offbase"
  printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$TL_KEY_EXPECT" > "$root/h/env/linproj.env"
  printf '200\n{"setting":{"key":"tracker_adapter.linproj","value":"linear"}}\n' > "$root/ls/setting-tracker_adapter.linproj"
  _parity_fleet "$root" linproj || return 1
  export PARITY_LSTUB_CURL="$root/lstub/curl"
  cat > "$root/pstub/curl" <<'SH'
#!/bin/bash
S="$TL_STATE"; F="$TL_FIX"; url=""; data=""; out=""; fmt=""; a=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --data-binary|-d) data="${2#@}"; shift ;;
    -o) out="$2"; shift ;;
    -w) fmt="$2"; shift ;;
    -X|-m|--max-time|--connect-timeout|-H) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
reply() { # reply <code> <body>
  if [ -n "$out" ]; then printf '%s' "$2" > "$out"; else printf '%s' "$2"; fi
  printf '%s' "$fmt" | sed "s/%{http_code}/$1/g"
  exit 0
}
case "$url" in
  https://jobs.example/*) exec "$PARITY_LSTUB_CURL" "${a[@]}" ;;
  https://linear.example/graphql) ;;
  *) echo "OFFBASE POST $url" >> "$S/offbase"; [ -n "$fmt" ] && printf '000'; exit 7 ;;
esac
op=$(jq -r '.query // ""' "$data" 2>/dev/null | sed -nE '1s/^(query|mutation) ([A-Za-z]+).*/\2/p')
v() { jq -r --arg k "$1" '.variables[$k] // empty' "$data"; }
case "$op" in
  TrkTeam)
    echo "w $op" >> "$S/reqs"
    reply 200 "$(jq -c '{data:{teams:{nodes:[{id:"00000000-0000-0000-0000-7ea000000001", labels:{nodes:[.data.issueLabels.nodes[] | {id, name}]}}]}}}' "$F/labels.json")" ;;
  TrkCreate)
    echo "w $op" >> "$S/reqs"; echo "w $op" >> "$S/mutations"
    reply 200 "$(jq -c '{data:{issueCreate:{success:true, issue:{id:.data.issue.id, identifier:.data.issue.identifier, url:.data.issue.url}}}}' "$F/issue-CRO-77.json")" ;;
  TrkRelate)
    echo "w $op" >> "$S/reqs"; echo "w $op" >> "$S/mutations"
    reply 200 '{"data":{"issueRelationCreate":{"success":true}}}' ;;
  TrkSearch)
    echo "w $op" >> "$S/reqs"
    q=$(v q)
    reply 200 "$(jq -sc --arg q "$q" '{data:{issues:{nodes:[.[] | .data.issue | select((.title // "") | ascii_downcase | contains($q | ascii_downcase))
                 | {identifier, title, url, updatedAt, state, labels, comments:{nodes:[], pageInfo:{hasNextPage:false}}}]}}}' "$F"/issue-*.json)" ;;
esac
exec "$PARITY_LSTUB_CURL" "${a[@]}"
SH
  chmod +x "$root/pstub/curl" || return 1
  export PATH="$root/pstub:$root/lstub:$PATH"
  export PARITY_PROJECT=linproj PARITY_T=CRO-1 PARITY_PARENT=CRO-2 PARITY_BLOCKER=CRO-3
  export PARITY_LABEL=tc-x PARITY_STATUS=done PARITY_SEARCH=ledger
  export PARITY_WRITES="$root/ls/mutations"
}
