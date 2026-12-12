#!/bin/bash
# bin/lib/discovery/rules.sh — BH-9795: the questions and the decision table
# of the discovery-daily lane, in ONE file. The model answers the questions; it
# never gives a verdict. This table decides.
#
#   dd_rules_questions [source]          the questions, as prompt text
#   dd_rules_decide <reply> <cands> [source] [product]   prints ONE of:
#       ticket | comment <n> | noise known-benign | noise not-own-code | invalid
#       and for source intercom (BH-9796) also: idea | noise other-product |
#       noise billing | noise account | noise how-to | noise unclear
#     <reply> is the model's JSON object {answers: {...}, draft: {...}};
#     <cands> is the JSON array of the candidate ticket numbers; <source> is
#     the item's source, default sentry (the part-1 table, unchanged);
#     <product> is the project's product key (DISCOVERY_IC_PRODUCT), read
#     only for source intercom.
#
# The product table (intercom only): product -> own answer key, other key.
#   project-6-os -> in_project-6_os, in_project-5
#   project-5    -> in_project-5, in_project-6_os
#
# Answers are trimmed and lowercased once. Sentry rows, first match wins:
#   1. a missing or off-type answer                 -> invalid
#   2. known_benign = yes                           -> noise known-benign
#   3. same_ticket > 0 and one of the candidates    -> comment <same_ticket>
#   4. own_code = no and user_impact != yes         -> noise not-own-code
#   5. draft.title or draft.cause empty             -> invalid
#   6. otherwise                                    -> ticket
# Intercom rows (BH-9796), first match wins:
#   1. a missing or off-type answer, or a product
#      not in the product table                     -> invalid
#   2. other = yes and own != yes                   -> noise other-product
#   3. topic = billing | account | how_to | unclear -> noise billing |
#                                  noise account | noise how-to | noise unclear
#   4. same_ticket > 0 and one of the candidates    -> comment <same_ticket>
#   5. reports_error = yes                          -> ticket (a bug; draft
#                                  title and cause must be set, else invalid)
#   6. asks_feature = yes                           -> idea (the same draft rule)
#   7. otherwise                                    -> noise unclear
# A same_ticket that is not a candidate reads as 0: the model cannot pick a
# ticket outside the list. Any other key of the reply (a "verdict", a
# "labels") is ignored: the labels of a filed issue come from code.

dd_rules_questions() {
  if [ "${1:-sentry}" = intercom ]; then
    cat <<'Q'
Answer each question in the `answers` object:
- reports_error (yes|no|unknown): Does the customer report an error or a wrong result?
- asks_feature (yes|no|unknown): Does the customer ask for a feature that does not exist?
- in_project-6_os (yes|no|unknown): Is the problem in the project-6 OS web app?
- in_project-5 (yes|no|unknown): Is the problem in the project-5 scan or the project-5 desktop app?
- topic (billing|account|how_to|product|unclear): Is the message mainly about billing, the customer's account, how to use a feature, the behavior of the product, or is it unclear?
- same_ticket (integer): Which candidate ticket number describes the same problem? 0 when none.
Then write the `draft` object: title, cause, evidence, proposed_fix, acceptance_tests (a list).
Q
    return 0
  fi
  cat <<'Q'
Answer each question in the `answers` object:
- known_benign (yes|no): Is this a known harmless class: a client network abort, a cancelled request, a browser extension, a bot or crawler, or an expected 4xx answer?
- user_impact (yes|no|unknown): Does a user of the product see a failure: an error page, a failed save, a lost write or a broken flow?
- own_code (yes|no|unknown): Is the top in-app frame in this project's own code, not a vendor SDK or a third-party script?
- same_ticket (integer): Which candidate ticket number describes the same problem? 0 when none.
Then write the `draft` object: title, cause, evidence, proposed_fix, acceptance_tests (a list).
Q
}

dd_rules_decide() {
  local reply=$1 cands=${2:-[]} src=${3:-sentry} prod=${4:-} out
  if [ "$src" = intercom ]; then
    out=$(jq -r --argjson c "$cands" --arg p "$prod" '
    def norm: if type == "string" then (gsub("^\\s+|\\s+$"; "") | ascii_downcase) else . end;
    def text: (. // "") | if type == "string" then gsub("^\\s+|\\s+$"; "") else "" end;
    def drafted: (.draft | type) == "object" and (.draft.title | text) != "" and (.draft.cause | text) != "";
    def products: {"project-6-os": ["in_project-6_os", "in_project-5"], "project-5": ["in_project-5", "in_project-6_os"]};
    if type != "object" or (.answers | type) != "object" or (products | has($p) | not) then "invalid"
    else
      (.answers.reports_error | norm) as $re | (.answers.asks_feature | norm) as $af
      | (.answers.topic | norm) as $tp | .answers.same_ticket as $st
      | (.answers[products[$p][0]] | norm) as $own | (.answers[products[$p][1]] | norm) as $oth
      | if ($re | IN("yes", "no", "unknown") | not) or ($af | IN("yes", "no", "unknown") | not)
           or ($own | IN("yes", "no", "unknown") | not) or ($oth | IN("yes", "no", "unknown") | not)
           or ($tp | IN("billing", "account", "how_to", "product", "unclear") | not)
           or ($st | type) != "number" or $st < 0 or $st != ($st | floor) then "invalid"
        elif $oth == "yes" and $own != "yes" then "noise other-product"
        elif $tp == "billing" then "noise billing"
        elif $tp == "account" then "noise account"
        elif $tp == "how_to" then "noise how-to"
        elif $tp == "unclear" then "noise unclear"
        elif $st > 0 and ($c | index($st)) != null then "comment \($st)"
        elif $re == "yes" then (if drafted then "ticket" else "invalid" end)
        elif $af == "yes" then (if drafted then "idea" else "invalid" end)
        else "noise unclear" end
    end' <<<"$reply" 2>/dev/null) || out=invalid
    printf '%s\n' "${out:-invalid}"
    return 0
  fi
  out=$(jq -r --argjson c "$cands" '
    def norm: if type == "string" then (gsub("^\\s+|\\s+$"; "") | ascii_downcase) else . end;
    def text: (. // "") | if type == "string" then gsub("^\\s+|\\s+$"; "") else "" end;
    if type != "object" or (.answers | type) != "object" then "invalid"
    else
      (.answers.known_benign | norm) as $kb | (.answers.user_impact | norm) as $ui
      | (.answers.own_code | norm) as $oc | .answers.same_ticket as $st
      | if ($kb | IN("yes", "no") | not) or ($ui | IN("yes", "no", "unknown") | not)
           or ($oc | IN("yes", "no", "unknown") | not)
           or ($st | type) != "number" or $st < 0 or $st != ($st | floor) then "invalid"
        elif $kb == "yes" then "noise known-benign"
        elif $st > 0 and ($c | index($st)) != null then "comment \($st)"
        elif $oc == "no" and $ui != "yes" then "noise not-own-code"
        elif (.draft | type) != "object" or (.draft.title | text) == "" or (.draft.cause | text) == "" then "invalid"
        else "ticket" end
    end' <<<"$reply" 2>/dev/null) || out=invalid
  printf '%s\n' "${out:-invalid}"
}
