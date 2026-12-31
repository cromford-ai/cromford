#!/bin/bash
# bin/lib/comment-trust.sh — MAY THIS COMMENT'S AUTHOR GIVE AN INSTRUCTION?
# (BH-11957, F116 and F119). Sourced, never executed. No set -e, no exit.
#
# Anyone with a GitHub account can comment on a public repo, so a word such as
# RESUME counts only from a person who can write to the repo or from our own
# App. One rule, read by bin/lib/hold.sh and every later reader.
#
#   CT_JQ_DEF   jq text, with $apps = harness_self_apps_json:
#     ct_ours($apps)     our own App wrote it (hs_ours, bin/lib/harness-self.sh).
#                        Ask it first: our App's comments carry association NONE.
#     ct_trusted($apps)  ours; or a person whose author_association is OWNER,
#                        MEMBER or COLLABORATOR; or an in-app board row its
#                        adapter marked `trust: "tracker"` (the tracker's own
#                        project access is the check). A row with an html_url or
#                        an issue_url is GitHub's, and its `trust` counts for
#                        nothing. A bot that is not ours is never trusted. An
#                        absent association is not trusted.
#     ct_ambiguous       a person whose association cannot settle it: absent (a
#                        stored row from before the column) or CONTRIBUTOR (what
#                        GitHub tells an App token about a private member).
#   ct_can_write <owner/repo> <login>   the permission read that settles an
#     ambiguous author. rc 0 ONLY for admin, maintain or write. Any other word,
#     a bad slug or login: rc 1. A failed or empty read: rc 2, so a caller can
#     tell "may not" from "not known". Neither is ever trusted. The twin
#     bg_reviewer_can_write (bin/lib/block-gate.sh) answers rc 0 on a failed
#     read on purpose: there the question is who may BLOCK.
#   ct_app_comment <comment-json>       the shell form of ct_ours.
#
# Loading harness-self.sh resolves a knob in a subshell. hold.sh runs on every
# thread and seldom needs the App list, so it sources this file with CT_LAZY=1:
# CT_JQ_DEF then stays empty until ct_load. CT_JQ_RULES is the same text without
# hs_ours. A jq program over an empty CT_JQ_DEF does not compile, so a reader
# whose load failed trusts nobody.
# shellcheck disable=SC2034  # CT_JQ_RULES and CT_JQ_DEF are read by the sourcing libs
CT_JQ_RULES='
  def ct_ours($apps): hs_ours($apps);
  def ct_person: ((((.user // {}).type // "") | tostring | ascii_downcase) != "bot")
    and ((((.user // {}).login // "") | tostring | ascii_downcase | endswith("[bot]")) | not);
  def ct_assoc: (.author_association // "") | tostring | ascii_upcase;
  def ct_trusted($apps): ct_ours($apps)
    or (ct_person and (ct_assoc | IN("OWNER", "MEMBER", "COLLABORATOR")))
    or (.trust == "tracker" and .html_url == null and .issue_url == null and ct_person);
  def ct_ambiguous: ct_person and (ct_assoc | IN("", "CONTRIBUTOR"));
'

# ct_load — set CT_JQ_DEF. rc 1 when bin/lib/harness-self.sh does not load.
ct_load() {
  [ -n "${CT_JQ_DEF:-}" ] && return 0
  if [ -z "${HARNESS_SELF_JQ_DEF:-}" ] || ! command -v harness_self_apps_json >/dev/null 2>&1; then
    # shellcheck source=bin/lib/harness-self.sh
    . "${BASH_SOURCE[0]%/*}/harness-self.sh" >/dev/null 2>&1 || return 1
  fi
  [ -n "${HARNESS_SELF_JQ_DEF:-}" ] || return 1
  CT_JQ_DEF="$HARNESS_SELF_JQ_DEF$CT_JQ_RULES"
}

ct_app_comment() {
  local apps
  ct_load || return 1
  apps=$(harness_self_apps_json 2>/dev/null) || return 1
  printf '%s' "${1:-}" | jq -e --argjson apps "${apps:-[]}" "$CT_JQ_DEF"' type == "object" and ct_ours($apps)' >/dev/null 2>&1 || return 1
}

# With BG_PERM_MEMO_DIR set, the word is kept in the same file and form as
# bg_reviewer_can_write keeps it: one read per (repo, login) for both. A failed
# or empty read is never stored.
ct_can_write() {
  local slug="${1:-}" login="${2:-}" p="" f="" g=gh
  [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "$login" =~ ^[A-Za-z0-9-]{1,39}$ ]] || return 1
  if [ -n "${BG_PERM_MEMO_DIR:-}" ]; then
    f="$BG_PERM_MEMO_DIR/$(printf '%s.%s' "${slug//\//_}" "$login" | tr -cd 'A-Za-z0-9._-')"
    [ -s "$f" ] && p=$(head -c 32 "$f" 2>/dev/null)
  fi
  if [ -z "$p" ]; then
    # hold__gh (bin/lib/hold.sh) is gh with the pool's per-read cut.
    command -v hold__gh >/dev/null 2>&1 && g=hold__gh
    p=$("$g" api -X GET "repos/$slug/collaborators/$login/permission" -q '.permission // empty' 2>/dev/null </dev/null) || return 2
    if [ -n "$f" ] && [ -n "$p" ]; then
      mkdir -p "$BG_PERM_MEMO_DIR" 2>/dev/null && printf '%s' "$p" > "$f.$$" 2>/dev/null && mv -f "$f.$$" "$f" 2>/dev/null
      rm -f "$f.$$" 2>/dev/null
    fi
  fi
  case "$p" in admin|maintain|write) return 0 ;; "") return 2 ;; esac
  return 1
}

[ "${CT_LAZY:-0}" = 1 ] || ct_load || true
