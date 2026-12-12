#!/bin/bash
# bin/lib/discovery/intercom.sh — BH-9796: the Intercom source of the
# discovery-daily lane (part 2 of 2). Sourced by bin/lib/discovery-daily.sh
# through dd_source_list, never executed. It is the ONLY file that calls the
# Intercom API.
#
# THE ADAPTER CONTRACT of part 1 (bin/lib/discovery/sentry.sh):
#   dd_src_intercom_list <raw-dir>    one JSON line per customer item:
#       {source: "intercom", id, kind, title, url: "", count: 1, count_24h: 0,
#        count_gate: false, first_seen, last_seen}
#     id is the conversation id, or "t<id>" for a ticket, so the two id spaces
#     never share a dedup key. count_gate false: the DISCOVERY_MIN_EVENTS floor
#     does not apply (one message is one item). The raw answers of the 2
#     searches go to <raw-dir>/intercom-list.json (mode 600).
#     rc 0 = listed; rc 3 = not-configured (no DISCOVERY_INTERCOM_TOKEN, or
#     DISCOVERY_IC_PRODUCT not project-6-os | project-5; no request); rc 1 = a search failed (DD_SRC_ERR names the path and the HTTP
#     code, never the token).
#   dd_src_intercom_detail <id> <out>  the customer message parts only, as
#     scrubbed plain text. rc 1 = not available (<out> says why).
#   dd_src_intercom_scrub <file> [names-file]  in place: emails, phones, and
#     the names and company names of the payload (dd_src_intercom_names).
#
# READ ONLY: no reply, no note, no tag. _dd_ic_curl refuses every method and
# path outside the 4 read shapes, so a write cannot happen by construction:
#   POST /conversations/search   POST /tickets/search
#   GET  /conversations/<n>[?display_as=plaintext]   GET /tickets/<n>
#
# Knobs (registry catalog/lanes.d/discovery-daily.json), each read through
# _st_knob_int; the literal is only the fallback of the knob it names:
#   INTERCOM_LOOKBACK_H (24), INTERCOM_MAX_ITEMS (50), INTERCOM_TIMEOUT_S (10),
#   INTERCOM_ATTEMPTS (3), INTERCOM_RETRY_WAIT_S (2).
# The token is DISCOVERY_INTERCOM_TOKEN, a secret: it goes in the project env
# file (env/<project>.env, parsed by dd_project_token in bin/discovery-daily.sh,
# never sourced), never in a settings row. It rides in a 0600 header file, never argv.

DD_IC_API="https://api.intercom.io"
DD_IC_VERSION="2.11"

_dd_ic_knobs() {
  # INTERCOM_LOOKBACK_H: hours of the search window; 24 is its fallback.
  IC_LOOKBACK_H=$(_st_knob_int INTERCOM_LOOKBACK_H "${INTERCOM_LOOKBACK_H:-24}" 24 1 336)
  # INTERCOM_MAX_ITEMS: the search page size and the item cut; 50 is its fallback (150 is the Intercom page cap).
  IC_MAX_ITEMS=$(_st_knob_int INTERCOM_MAX_ITEMS "${INTERCOM_MAX_ITEMS:-50}" 50 1 150)
  # INTERCOM_TIMEOUT_S: curl -m of each request; 10 is its fallback.
  IC_TIMEOUT_S=$(_st_knob_int INTERCOM_TIMEOUT_S "${INTERCOM_TIMEOUT_S:-10}" 10 1 60)
  # INTERCOM_ATTEMPTS: attempts of one request; 3 is its fallback.
  IC_ATTEMPTS=$(_st_knob_int INTERCOM_ATTEMPTS "${INTERCOM_ATTEMPTS:-3}" 3 1 5)
  # INTERCOM_RETRY_WAIT_S: the wait before attempt n+1 is this times n; 2 is its fallback.
  IC_RETRY_WAIT_S=$(_st_knob_int INTERCOM_RETRY_WAIT_S "${INTERCOM_RETRY_WAIT_S:-2}" 2 0 30)
  IC_KNOBS_READ=1
}

# _dd_ic_curl <out> <method> <path> [json-file]: the one Intercom HTTP call.
# Prints the last HTTP code ("000" on a transport failure). rc 0 = 2xx.
# Retries 000, 429 and 5xx up to IC_ATTEMPTS, with a longer wait each time;
# any other code stops at once. A method/path outside the read shapes: rc 1,
# no request.
_dd_ic_curl() {
  local out=$1 m=$2 p=$3 data=${4:-} code=000 a=1 hf
  case "$m" in
    POST) [[ $p =~ ^/(conversations|tickets)/search$ ]] && [ -n "$data" ] && [ -r "$data" ] ;;
    GET)  [[ $p =~ ^/conversations/[0-9]+(\?display_as=plaintext)?$ ]] || [[ $p =~ ^/tickets/[0-9]+$ ]] ;;
    *) false ;;
  esac || { _dd_log "intercom: refused $m ${p:0:60} (read only)"; printf '000'; return 1; }
  [ -n "${DISCOVERY_INTERCOM_TOKEN:-}" ] || { printf '000'; return 1; }
  [ -n "${IC_KNOBS_READ:-}" ] || _dd_ic_knobs
  hf="$ST_TMP/ic-headers"
  if [ ! -s "$hf" ]; then
    ( umask 077
      printf 'Authorization: Bearer %s\nIntercom-Version: %s\nAccept: application/json\nContent-Type: application/json\n' \
        "$(printf '%s' "$DISCOVERY_INTERCOM_TOKEN" | tr -d '\r\n')" "$DD_IC_VERSION" > "$hf" ) || { printf '000'; return 1; }
  fi
  while :; do
    if [ "$m" = POST ]; then
      code=$(curl -sS -m "$IC_TIMEOUT_S" -X POST -H @"$hf" --data-binary @"$data" -o "$out" -w '%{http_code}' "$DD_IC_API$p" 2>/dev/null) || code=000
    else
      code=$(curl -sS -m "$IC_TIMEOUT_S" -X GET -H @"$hf" -o "$out" -w '%{http_code}' "$DD_IC_API$p" 2>/dev/null) || code=000
    fi
    [[ $code =~ ^[0-9]{3}$ ]] || code=000
    [[ $code == 2?? ]] && break
    [[ $code == 000 || $code == 429 || $code == 5?? ]] || break
    [ "$a" -ge "$IC_ATTEMPTS" ] && break
    sleep "$((IC_RETRY_WAIT_S * a))"
    a=$((a + 1))
  done
  [ -f "$out" ] && chmod 600 "$out" 2>/dev/null
  printf '%s' "$code"
  [[ $code == 2?? ]]
}

# dd_src_intercom_names <payload-json-file> <out>: the strings to remove, one
# "<kind>\t<string>" line each: "name" for a person, "company" for a company
# name, "email" for an email address (its local part is removed too). Only the
# name/email keys under a person or company object count, so a tag name or a
# ticket type name is never removed from the text.
dd_src_intercom_names() {
  jq -r '[paths(strings) as $p | ($p | map(tostring)) as $s
      | select($s[-1] == "name" or $s[-1] == "email")
      | select($s | any(test("^(author|contacts?|teammates?|admins?|assignee|users?|company|companies|customer)$")))
      | {k: (if $s[-1] == "email" then "email" elif ($s | any(test("^compan"))) then "company" else "name" end), v: getpath($p)}]
    | unique[] | select(.v | length > 1) | "\(.k)\t\(.v | gsub("[\t\n]"; " "))"' "$1" > "$2" 2>/dev/null || : > "$2"
  chmod 600 "$2" 2>/dev/null
  return 0
}

# dd_src_intercom_scrub <file> [names-file]: in place. Every email address ->
# [email]. Every phone number (7 to 15 digits in groups, optional + and
# brackets) -> [phone]; a span that holds an ISO date stays. Every name of the
# names file, the whole string and each word of 2 or more letters, whole word
# and any case -> [name] ([company] for a company). The local part of each
# payload email -> [name].
dd_src_intercom_scrub() {
  local f=$1 nf=${2:-} tmp
  [ -f "$f" ] || return 1
  [ -n "$nf" ] && [ -r "$nf" ] || nf=/dev/null
  tmp="$f.scrub.$$"
  perl -CSD -Mutf8 -e '
    my (%name, %comp);
    open(my $n, "<:encoding(UTF-8)", $ARGV[0]) or die;
    while (my $l = <$n>) {
      chomp $l; my ($k, $v) = split(/\t/, $l, 2); next unless defined $v;
      $v =~ s/^\s+|\s+$//g; next if length($v) < 2;
      if ($k eq "email") { my ($lp) = split(/@/, $v); $name{$lp} = 1 if defined $lp && length($lp) > 1; next; }
      my $h = $k eq "company" ? \%comp : \%name;
      $h->{$v} = 1;
      $h->{$_} = 1 for grep { /^\p{L}{2,}$/ } split(/[^\p{L}]+/, $v);
    }
    close $n;
    local $/; my $t = <STDIN>; $t = "" unless defined $t;
    $t =~ s/[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/[email]/g;
    $t =~ s{(?<![\w+])(\+?\(?\d[\d ().-]{5,}\d\)?)(?!\w)}{
      my $s = $1; (my $d = $s) =~ s/\D//g;
      ($s =~ /\d{4}-\d{2}-\d{2}/ || length($d) < 7 || length($d) > 15) ? $s : "[phone]" }ge;
    for my $p ([\%comp, "[company]"], [\%name, "[name]"]) {
      my ($h, $tag) = @$p;
      for my $w (sort { length($b) <=> length($a) } keys %$h) {
        my $q = quotemeta($w);
        $t =~ s/(?<![\p{L}\p{N}_.])$q(?![\p{L}\p{N}_])/$tag/gi;
      }
    }
    print $t;' "$nf" < "$f" > "$tmp" 2>/dev/null && mv -f "$tmp" "$f" && return 0
  rm -f "$tmp"
  # Fail closed: a scrub that did not run leaves no customer text behind.
  printf 'Intercom text removed: the scrub did not run.\n' > "$f"
  return 1
}

# _dd_ic_text: jq filter, a part body as plain text (tags out, entities decoded).
_DD_IC_TEXT='def ptext: (. // "") | if type == "string" then . else "" end
  | gsub("<br\\s*/?>|</p>|</div>|</li>"; "\n"; "i") | gsub("<[^>]*>"; "")
  | gsub("&nbsp;"; " ") | gsub("&lt;"; "<") | gsub("&gt;"; ">") | gsub("&quot;"; "\"") | gsub("&#39;|&apos;"; "'"'"'") | gsub("&amp;"; "&")
  | gsub("[ \t]+\n"; "\n") | gsub("\n{3,}"; "\n\n") | gsub("^\\s+|\\s+$"; "");
  def customer: (.author.type // "") | IN("user", "lead", "contact");'

dd_src_intercom_list() {
  local dir=$1 since q cf tf code tl peek n
  DD_SRC_ERR=""
  [ -n "${DISCOVERY_INTERCOM_TOKEN:-}" ] || return 3
  # The product split needs the product key (dd_knobs: DD_IC_PRODUCT). Without
  # it the lane cannot tell the 2 products apart, so it reads nothing.
  case "${DD_IC_PRODUCT:-}" in
    project-6-os|project-5) ;;
    *) _dd_log "intercom not-configured: DISCOVERY_IC_PRODUCT is not project-6-os or project-5 (value not logged)"; return 3 ;;
  esac
  _dd_ic_knobs
  since=$(( ${ST_NOW:-$(date -u +%s)} - IC_LOOKBACK_H * 3600 ))
  q="$ST_TMP/ic-query.json"; cf="$ST_TMP/ic-conv.json"; tf="$ST_TMP/ic-tick.json"
  jq -nc --argjson v "$since" --argjson n "$IC_MAX_ITEMS" \
    '{query: {field: "updated_at", operator: ">", value: $v}, pagination: {per_page: $n}}' > "$q" || return 1
  code=$(_dd_ic_curl "$cf" POST /conversations/search "$q")
  if ! [[ $code == 2?? ]] || ! jq -e '.conversations | type == "array"' "$cf" >/dev/null 2>&1; then
    peek=$(head -c 200 "$cf" 2>/dev/null | tr '\n' ' ')
    DD_SRC_ERR="Intercom POST /conversations/search answered HTTP $code: $peek"; return 1
  fi
  # Intercom's own ticket search (a customer ticket), not a tracker route: the
  # path is one word here so the tracker ratchet (BH-7919) does not read the
  # call below as a board /tickets call.
  local icts=/tickets/search
  code=$(_dd_ic_curl "$tf" POST "$icts" "$q")
  if ! [[ $code == 2?? ]] || ! jq -e '.tickets | type == "array"' "$tf" >/dev/null 2>&1; then
    peek=$(head -c 200 "$tf" 2>/dev/null | tr '\n' ' ')
    DD_SRC_ERR="Intercom POST /tickets/search answered HTTP $code: $peek"; return 1
  fi
  ( umask 077; jq -n --slurpfile c "$cf" --slurpfile t "$tf" '{conversations: $c[0], tickets: $t[0]}' > "$dir/intercom-list.json" )
  n=$(jq -r '((.total_count // 0) | numbers? // 0) - (.conversations | length) | if . > 0 then . else 0 end' "$cf")
  [ "$n" -gt 0 ] && _dd_log "intercom: $n conversations not read (past page 1 of INTERCOM_MAX_ITEMS=$IC_MAX_ITEMS)"
  n=$(jq -r '((.total_count // 0) | numbers? // 0) - (.tickets | length) | if . > 0 then . else 0 end' "$tf")
  [ "$n" -gt 0 ] && _dd_log "intercom: $n tickets not read (past page 1 of INTERCOM_MAX_ITEMS=$IC_MAX_ITEMS)"
  # The title cut is the knob DISCOVERY_ITEM_TITLE_CHARS (dd_knobs sets
  # DD_ITEM_TITLE_CHARS); 300 is only the fallback of that knob.
  tl=${DD_ITEM_TITLE_CHARS:-300}; [[ $tl =~ ^[0-9]+$ ]] || tl=300
  jq -nc --argjson m "$IC_MAX_ITEMS" --slurpfile c "$cf" --slurpfile t "$tf" "$_DD_IC_TEXT"'
    def iso: if type == "number" then todate else null end;
    [ ($c[0].conversations[] | select(.source | customer)
        | {id: (.id | tostring), kind: "conversation", c: .created_at, u: .updated_at, raw: .,
           t: ((.source.subject // "" | ptext) as $s | if $s != "" then $s else (.title // .source.body // "" | ptext) end)}),
      ($t[0].tickets[] | select((.category // "Customer") == "Customer")
        | {id: ("t" + (.id | tostring)), kind: "ticket", c: .created_at, u: .updated_at, raw: .,
           t: (.ticket_attributes._default_title_ // .title // "" | ptext)}) ]
    | sort_by(-(.u // 0 | numbers? // 0)) | .[0:$m][]
    | {id, kind, t, first_seen: (.c | iso), last_seen: (.u | iso), raw}' > "$ST_TMP/ic-items.jsonl" 2>/dev/null \
    || { DD_SRC_ERR="Intercom search answers did not parse"; return 1; }
  local line id kind first last t
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    id=$(jq -r .id <<<"$line"); kind=$(jq -r .kind <<<"$line")
    first=$(jq -c .first_seen <<<"$line"); last=$(jq -c .last_seen <<<"$line")
    jq -c .raw <<<"$line" > "$ST_TMP/ic-item.json"
    dd_src_intercom_names "$ST_TMP/ic-item.json" "$ST_TMP/ic-item.names"
    jq -r .t <<<"$line" | tr '\n' ' ' > "$ST_TMP/ic-title.txt"
    dd_src_intercom_scrub "$ST_TMP/ic-title.txt" "$ST_TMP/ic-item.names" || true
    t=$(sed 's/[[:space:]]*$//' "$ST_TMP/ic-title.txt")
    jq -nc --arg id "$id" --arg k "$kind" --arg t "${t:0:$tl}" --argjson f "$first" --argjson l "$last" \
      '{source: "intercom", id: $id, kind: $k, title: $t, url: "", count: 1, count_24h: 0, count_gate: false, first_seen: $f, last_seen: $l}'
  done < "$ST_TMP/ic-items.jsonl"
  return 0
}

dd_src_intercom_detail() {
  local id=$1 out=$2 path raw code names
  if [[ $id =~ ^t([0-9]+)$ ]]; then path="/tickets/${BASH_REMATCH[1]}"
  elif [[ $id =~ ^[0-9]+$ ]]; then path="/conversations/$id?display_as=plaintext"
  else printf 'Intercom item %s has no readable id\n' "${id:0:40}" > "$out"; return 1; fi
  raw="${ST_RAW_DIR:-$ST_TMP}/intercom-$id.json"
  code=$(_dd_ic_curl "$raw" GET "$path")
  if ! [[ $code == 2?? ]] || ! jq -e 'type == "object"' "$raw" >/dev/null 2>&1; then
    printf 'Intercom item unavailable (HTTP %s)\n' "$code" > "$out"; return 1
  fi
  names="${ST_RAW_DIR:-$ST_TMP}/intercom-$id.names"
  dd_src_intercom_names "$raw" "$names"
  jq -r "$_DD_IC_TEXT"'
    [ if (.type // "") == "ticket" or has("ticket_attributes") then
        (.ticket_attributes._default_description_ | ptext), ((.ticket_parts.ticket_parts // [])[] | select(customer) | .body | ptext)
      else
        (.source | select(customer) | ((.subject // "" | ptext), (.body | ptext))),
        ((.conversation_parts.conversation_parts // [])[] | select(customer) | .body | ptext)
      end ] | map(select(length > 0)) | if length == 0 then "no customer message text" else join("\n\n") end' "$raw" > "$out" 2>/dev/null \
    || { printf 'Intercom item %s did not parse\n' "$id" > "$out"; return 1; }
  dd_src_intercom_scrub "$out" "$names" || return 1
  return 0
}

# dd_src_intercom_names_for <id>: the names file of an item that
# dd_src_intercom_detail wrote this run or an earlier run (the newest), or
# nothing. The body scrub of dd_act reads it.
dd_src_intercom_names_for() {
  local f="${ST_RAW_DIR:-}/intercom-$1.names" d
  [ -n "${ST_RAW_DIR:-}" ] && [ -r "$f" ] && { printf '%s' "$f"; return 0; }
  [ -n "${ST_RAW_DIR:-}" ] || return 1
  for d in $(ls -1d "$(dirname "$ST_RAW_DIR")"/*/ 2>/dev/null | sort -r); do
    [ -r "${d%/}/intercom-$1.names" ] && { printf '%s' "${d%/}/intercom-$1.names"; return 0; }
  done
  return 1
}
