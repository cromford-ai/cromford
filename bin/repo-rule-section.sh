#!/bin/bash
# gh-identity: app-token
# bin/repo-rule-section.sh — keep one fleet rule section in each project repo's
# committed CLAUDE.md (BH-11260, slice C3 of BH-9925). Operator-run on the hub,
# no cron line. It never merges and never pushes to a default branch.
#
# usage: repo-rule-section.sh check <project>|--all | open <project>|--all [--push] | render [<section>] | origin-check <url> <owner/repo>
#
# THE SECTIONS are catalog/repo-rule-sections.d/<id>.conf, one file per
# section (keys: topic, heading, detect, branch, title, targets). A project is
# a target of every section whose `targets=` line names it; --all walks each
# section's targets in file order. The section text is rendered from the
# topic file only (no second copy): the topic's `stages:` front matter and its
# own `## ` heading line are dropped, and the rest goes between
#   <!-- cromford:rule-section <id> begin -->
#   <heading>
#   <one line that names the source file>
#   <the topic body>
#   <!-- cromford:rule-section <id> end -->
#
# check   read-only. One line per target: `<project> <STATE> <id>[ <why>]`,
#         from CLAUDE.md on the repo's default branch, read over REST:
#           PRESENT     one marker pair, and the text between is the render
#           STALE       one marker pair, and the text differs
#           HAND_ADDED  no markers, and a line holds the conf's `detect=` text
#           MISSING     neither
#           NO_FILE     the repo has no CLAUDE.md (HTTP 404)
#           UNREADABLE  any other answer: a non-2xx, rc 75, a body that is not
#                       JSON, a 200 with no content, a repo no token can see,
#                       or malformed markers (a begin with no end, two pairs)
#         CR bytes are dropped before the compare. rc 0 when every target is
#         PRESENT or HAND_ADDED, rc 1 otherwise, rc 2 usage.
# open    MISSING (append the section after one blank line) and STALE
#         (replace the text between the markers) only. Without --push it
#         prints `<project> DRYRUN <STATE> <id>` and the diff, from the REST
#         read, and writes nothing. With --push, per target:
#           1 refuse when an open PR has the conf's branch as its head (REST;
#             an unreadable list refuses too)
#           2 a fresh shallow clone in a mktemp dir (RRS_CLONE_URL, default
#             https://github.com/{slug}.git; {slug} is the fleet.conf repo)
#           3 the target check: `git rev-parse --show-toplevel` is the clone
#             dir, and `git remote get-url origin` names the slug (https or
#             ssh, case-blind; another repo or a `-fork` refuses)
#           4 refuse when the branch is already on the origin (ls-remote)
#           5 classify the clone's CLAUDE.md; act on MISSING or STALE only
#           6 commit with gi_git, push the branch with hold_push (lease `new`),
#             open one PR with gh_pr_create_ladder
#         Lines: `<project> PR <url>`, `NOCHANGE <STATE>`, `REFUSED <why>`,
#         `FAILED <why>`. rc 0 PR opened or nothing to do, 1 a failure (one
#         ALERTS line per project), 3 refused, 2 usage. Over several targets
#         the worst wins (1 over 3 over 0).
# render  print the section block (default: the only section).
# origin-check  rc 0 when <url> is the origin of <owner/repo>, rc 3 when not.
#         The same check step 3 runs, exposed for the operator and the tests.
set -uo pipefail

SELF=$(cd "$(dirname "$0")/.." && pwd)
export HARNESS="${HARNESS:-/root/harness}"
SECTIONS="$SELF/catalog/repo-rule-sections.d"
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$SELF/bin/lib/deployment.sh}" || exit 2  # HARNESS_REPO
# The marker text in each project's CLAUDE.md. It must never change, so it
# stays one literal here and is not derived from HARNESS_REPO.
RRS_MARK=cromford:rule-section

usage() { sed -n 's/^# usage: //p' "$0" >&2; exit 2; }
rrs_err() { echo "repo-rule-section: $*" >&2; }  # stderr, no exit; std say writes to $LOG
alert() { # alert <project> <text> — one ALERTS line; never fails the caller
  "$SELF/bin/alert-line.sh" --project "$1" "repo-rule-section: $1: $2" >/dev/null 2>&1 || true
}

# ── sections ─────────────────────────────────────────────────────────────────
conf_get() { sed -n "s/^$2=//p" "$SECTIONS/$1.conf" | head -n 1; }
section_ids() {
  local f
  for f in "$SECTIONS"/*.conf; do [ -f "$f" ] && basename "$f" .conf; done
}
section_ok() { # every key a section needs, and its topic file
  local id="$1" k
  for k in topic heading detect branch title targets; do
    [ -n "$(conf_get "$id" "$k")" ] || { rrs_err "section $id: no $k= line"; return 1; }
  done
  case "$(conf_get "$id" branch)" in
    main|master|HEAD|*' '*) rrs_err "section $id: branch= is not a PR branch"; return 1 ;;
  esac
  [ -r "$SELF/$(conf_get "$id" topic)" ] || { rrs_err "section $id: topic $(conf_get "$id" topic) is not readable"; return 1; }
}

# render <id> — the whole block, markers included, LF line ends.
render() {
  local id="$1" topic
  topic=$(conf_get "$id" topic)
  printf '<!-- %s %s begin -->\n' "$RRS_MARK" "$id"
  printf '%s\n\n' "$(conf_get "$id" heading)"
  printf 'This section is generated from `%s` in %s by `bin/repo-rule-section.sh`. Do not edit it here: change the topic file there, then an operator runs `bin/repo-rule-section.sh open --push` to update this copy.\n\n' "$topic" "$HARNESS_REPO"
  awk '
    NR == 1 && /^stages:/ { next }
    !h && /^## / { h = 1; next }
    !h && /^[[:space:]]*$/ { next }
    { h = 1; buf[++n] = $0 }
    END {
      s = 1; while (s <= n && buf[s] ~ /^[[:space:]]*$/) s++
      e = n; while (e >= s && buf[e] ~ /^[[:space:]]*$/) e--
      for (i = s; i <= e; i++) print buf[i]
    }' "$SELF/$topic" | tr -d '\r'
  printf '<!-- %s %s end -->\n' "$RRS_MARK" "$id"
}

# classify <id> <file> — STATE[ <why>] for a CLAUDE.md body already on disk.
classify() {
  local id="$1" f="$2" b e nb ne bl el want have detect
  b="<!-- $RRS_MARK $id begin -->"
  e="<!-- $RRS_MARK $id end -->"
  nb=$(tr -d '\r' < "$f" | grep -cxF -- "$b")
  ne=$(tr -d '\r' < "$f" | grep -cxF -- "$e")
  if [ "$nb" -eq 0 ] && [ "$ne" -eq 0 ]; then
    detect=$(conf_get "$id" detect)
    if tr -d '\r' < "$f" | grep -qF -- "$detect"; then echo HAND_ADDED; else echo MISSING; fi
    return 0
  fi
  bl=$(tr -d '\r' < "$f" | grep -nxF -- "$b" | head -n 1 | cut -d: -f1)
  el=$(tr -d '\r' < "$f" | grep -nxF -- "$e" | head -n 1 | cut -d: -f1)
  if [ "$nb" -ne 1 ] || [ "$ne" -ne 1 ] || [ "$bl" -ge "$el" ]; then
    echo "UNREADABLE malformed markers ($nb begin, $ne end)"
    return 0
  fi
  want=$(render "$id")
  have=$(tr -d '\r' < "$f" | sed -n "${bl},${el}p")
  if [ "$have" = "$want" ]; then echo PRESENT; else echo STALE; fi
}

# rewrite <id> <state> <in> <out> — the new file for MISSING or STALE. A file
# with CRLF line ends keeps them.
rewrite() {
  local id="$1" st="$2" in="$3" out="$4" crlf=0 blk lf bl el
  grep -q $'\r' "$in" && crlf=1
  blk=$(mktemp "${TMPDIR:-/tmp}/repo-rule-section-blk.XXXXXX") || return 1
  lf=$(mktemp "${TMPDIR:-/tmp}/repo-rule-section-lf.XXXXXX") || { rm -f "$blk"; return 1; }
  render "$id" > "$blk"
  tr -d '\r' < "$in" > "$lf"
  case "$st" in
    MISSING)
      { cat "$lf"
        [ -s "$lf" ] && [ "$(tail -c1 "$lf" | od -An -tx1 | tr -d ' ')" != 0a ] && printf '\n'
        [ -s "$lf" ] && printf '\n'
        cat "$blk"; } > "$out" ;;
    STALE)
      bl=$(grep -nxF -- "<!-- $RRS_MARK $id begin -->" "$lf" | head -n 1 | cut -d: -f1)
      el=$(grep -nxF -- "<!-- $RRS_MARK $id end -->" "$lf" | head -n 1 | cut -d: -f1)
      { [ "$bl" -gt 1 ] && head -n $((bl - 1)) "$lf"
        cat "$blk"
        tail -n +$((el + 1)) "$lf"; } > "$out" ;;
    *) rm -f "$blk" "$lf"; return 1 ;;
  esac
  rm -f "$blk" "$lf"
  if [ "$crlf" = 1 ]; then sed -i 's/$/\r/' "$out"; fi
  return 0
}

# origin_slug <url> — owner/repo of a GitHub https or ssh URL, or the last two
# path parts of any other URL (a local origin), without .git.
origin_slug() {
  local u="${1%/}" s
  s=$(sed -nE 's#^(https://([^@/]*@)?github\.com/|git@github\.com:|ssh://git@github\.com/)([^/]+/[^/]+)$#\3#p' <<<"$u")
  if [ -z "$s" ]; then
    s=$(awk -F/ 'NF >= 2 { print $(NF-1) "/" $NF }' <<<"$u")
  fi
  printf '%s\n' "${s%.git}"
}
origin_check() { # origin_check <url> <slug> — rc 0 same repo, 3 not
  local a b
  a=$(origin_slug "$1" | tr '[:upper:]' '[:lower:]')
  b=$(tr '[:upper:]' '[:lower:]' <<<"$2")
  [ -n "$a" ] && [ "$a" = "$b" ] && return 0
  return 3
}

# ── GitHub ───────────────────────────────────────────────────────────────────
load_gh() {
  # Every GitHub read here is REST (bin/lib/gh-rest.sh), never GraphQL.
  . "$SELF/bin/lib/gh-rest.sh" || { rrs_err "cannot load bin/lib/gh-rest.sh"; exit 2; }
  # The App token where this box mints one; the caller's own credential if not.
  [ -r "$SELF/bin/lib/gh-app-auth.sh" ] && . "$SELF/bin/lib/gh-app-auth.sh"
  [ -r "$SELF/bin/lib/gh-repo-token.sh" ] && . "$SELF/bin/lib/gh-repo-token.sh"
  return 0
}
arm() { command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$1" || true; }; return 0; }
disarm() { command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset; return 0; }

# read_remote <project> <slug> <out> — CLAUDE.md of the default branch into
# <out>. Sets RR_STATE to OK, NO_FILE or "UNREADABLE <why>", and RR_BRANCH.
read_remote() {
  local p="$1" slug="$2" out="$3" t rc=0
  RR_STATE="" RR_BRANCH=""
  t=$(mktemp "${TMPDIR:-/tmp}/repo-rule-section-rest.XXXXXX") || { RR_STATE="UNREADABLE no temp file"; return 0; }
  GH_REASON=backstop gh_rest GET "repos/$slug" > "$t" || rc=$?
  if [ "$rc" = 44 ]; then
    command -v gh_repo_invisible_alert >/dev/null 2>&1 \
      && gh_repo_invisible_alert repo-rule-section "$slug" "its CLAUDE.md rule section was not checked"
    RR_STATE="UNREADABLE repo $slug not visible (HTTP 404)"; rm -f "$t"; return 0
  fi
  if [ "$rc" != 0 ]; then
    RR_STATE="UNREADABLE repo read HTTP $GH_REST_STATUS${GH_REST_REASON:+ ($GH_REST_REASON)}"; rm -f "$t"; return 0
  fi
  RR_BRANCH=$(jq -er '.default_branch | select(type == "string" and length > 0)' "$t" 2>/dev/null) \
    || { RR_STATE="UNREADABLE no default branch in the repo read"; rm -f "$t"; return 0; }
  rc=0
  GH_REASON=backstop gh_rest GET "repos/$slug/contents/CLAUDE.md?ref=$RR_BRANCH" > "$t" || rc=$?
  case "$rc" in
    0) ;;
    44) RR_STATE=NO_FILE; rm -f "$t"; return 0 ;;
    *) RR_STATE="UNREADABLE CLAUDE.md read HTTP $GH_REST_STATUS${GH_REST_REASON:+ ($GH_REST_REASON)}"; rm -f "$t"; return 0 ;;
  esac
  if ! jq -e 'type == "object" and (.content | type == "string") and .encoding == "base64"' "$t" >/dev/null 2>&1; then
    RR_STATE="UNREADABLE CLAUDE.md answer has no base64 content"; rm -f "$t"; return 0
  fi
  jq -r '.content' "$t" | tr -d '\n' | base64 -d > "$out" 2>/dev/null \
    || { RR_STATE="UNREADABLE CLAUDE.md content does not decode"; rm -f "$t"; return 0; }
  rm -f "$t"
  RR_STATE=OK
  return 0
}

# ── targets ──────────────────────────────────────────────────────────────────
# pairs <project>|--all — "<id> <project>" lines, in conf then targets order.
pairs() {
  local want="$1" id p
  for id in $(section_ids); do
    section_ok "$id" || return 2
    for p in $(conf_get "$id" targets); do
      if [ "$want" = --all ] || [ "$want" = "$p" ]; then printf '%s %s\n' "$id" "$p"; fi
    done
  done
  return 0
}

slug_of() { "$SELF/bin/fleet-conf.sh" "$1" repo 2>/dev/null; }

check_one() { # check_one <id> <project> — prints the line, rc 0 good / 1 not
  local id="$1" p="$2" slug f st
  slug=$(slug_of "$p") || slug=""
  [ -n "$slug" ] || { echo "$p UNREADABLE $id no repo for $p in fleet.conf"; return 1; }
  f=$(mktemp "${TMPDIR:-/tmp}/repo-rule-section-md.XXXXXX") || { echo "$p UNREADABLE $id no temp file"; return 1; }
  arm "$slug"
  read_remote "$p" "$slug" "$f"
  disarm
  case "$RR_STATE" in
    OK) st=$(classify "$id" "$f") ;;
    *) st="$RR_STATE" ;;
  esac
  rm -f "$f"
  echo "$p ${st%% *} $id$( [ "$st" = "${st%% *}" ] || printf ' %s' "${st#* }")"
  case "${st%% *}" in PRESENT|HAND_ADDED) return 0 ;; *) return 1 ;; esac
}

# open_one <id> <project> <push 0|1> — rc 0 / 1 / 3 as the header says.
open_one() {
  local id="$1" p="$2" push="$3" slug f nf st br title rc=0 S url cl top
  slug=$(slug_of "$p") || slug=""
  [ -n "$slug" ] || { echo "$p FAILED no repo for $p in fleet.conf"; alert "$p" "no repo in fleet.conf"; return 1; }
  br=$(conf_get "$id" branch); title=$(conf_get "$id" title)

  if [ "$push" = 0 ]; then
    f=$(mktemp "${TMPDIR:-/tmp}/repo-rule-section-md.XXXXXX") || { echo "$p FAILED no temp file"; return 1; }
    arm "$slug"; read_remote "$p" "$slug" "$f"; disarm
    case "$RR_STATE" in
      OK) st=$(classify "$id" "$f") ;;
      *) st="$RR_STATE" ;;
    esac
    case "${st%% *}" in
      MISSING|STALE)
        nf="$f.new"
        rewrite "$id" "${st%% *}" "$f" "$nf" || { rm -f "$f" "$nf"; echo "$p FAILED cannot build the new file"; return 1; }
        echo "$p DRYRUN ${st%% *} $id (nothing pushed, no PR; add --push)"
        diff -u --label "a/CLAUDE.md ($slug $RR_BRANCH)" --label "b/CLAUDE.md" "$f" "$nf"
        rm -f "$f" "$nf"; return 0 ;;
      UNREADABLE) rm -f "$f"; echo "$p FAILED $st"; return 1 ;;
      *) rm -f "$f"; echo "$p NOCHANGE $st $id"; return 0 ;;
    esac
  fi

  # 1. an open PR on the branch refuses. Read into a file: the status stays here.
  S=$(mktemp -d "${TMPDIR:-/tmp}/repo-rule-section.XXXXXX") || { echo "$p FAILED no temp dir"; alert "$p" "mktemp failed"; return 1; }
  arm "$slug"
  rc=0
  gh_rest_pr_list "$slug" open "${slug%%/*}:$br" 5 > "$S/prs.json" || rc=$?
  if [ "$rc" != 0 ] || ! jq -e 'type == "array"' "$S/prs.json" >/dev/null 2>&1; then
    disarm; rm -rf "$S"
    echo "$p REFUSED cannot read the open PRs for $br (HTTP $GH_REST_STATUS${GH_REST_REASON:+ ($GH_REST_REASON)})"; return 3
  fi
  url=$(jq -r '.[0].html_url // empty' "$S/prs.json")
  if [ -n "$url" ]; then disarm; rm -rf "$S"; echo "$p REFUSED an open PR has $br as its head: $url"; return 3; fi

  # 2-3. a fresh shallow clone, and the target check before any write.
  cl="https://github.com/{slug}.git"
  [ -n "${RRS_CLONE_URL:-}" ] && cl="$RRS_CLONE_URL"
  cl="${cl//"{slug}"/$slug}"
  if ! git clone -q --depth 1 "$cl" "$S/repo" >/dev/null 2>&1; then
    disarm; rm -rf "$S"; echo "$p FAILED cannot clone $slug"; alert "$p" "cannot clone $slug; no PR opened"; return 1
  fi
  top=$(git -C "$S/repo" rev-parse --show-toplevel 2>/dev/null)
  if [ "$top" != "$(cd "$S/repo" && pwd -P)" ]; then
    disarm; rm -rf "$S"; echo "$p REFUSED the clone's toplevel is '$top', not the clone dir"; return 3
  fi
  if ! origin_check "$(git -C "$S/repo" remote get-url origin 2>/dev/null)" "$slug"; then
    disarm; rm -rf "$S"; echo "$p REFUSED the clone's origin is not $slug"; return 3
  fi
  # 4. the branch already on the origin refuses: a person deletes it or opens its PR.
  rc=0
  url=$(git -C "$S/repo" ls-remote --heads origin "refs/heads/$br" 2>/dev/null) || rc=$?
  if [ "$rc" != 0 ] || [ -n "$url" ]; then
    disarm; rm -rf "$S"
    if [ "$rc" != 0 ]; then echo "$p REFUSED cannot list the origin's branches"; else echo "$p REFUSED branch $br is already on $slug"; fi
    return 3
  fi
  RR_BRANCH=$(git -C "$S/repo" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null); RR_BRANCH="${RR_BRANCH#origin/}"
  [ -n "$RR_BRANCH" ] || RR_BRANCH=$(git -C "$S/repo" rev-parse --abbrev-ref HEAD 2>/dev/null)
  if [ -z "$RR_BRANCH" ] || [ "$RR_BRANCH" = "$br" ]; then
    disarm; rm -rf "$S"; echo "$p REFUSED cannot tell the default branch of $slug"; return 3
  fi

  # 5. classify the clone's own file.
  if [ ! -f "$S/repo/CLAUDE.md" ]; then disarm; rm -rf "$S"; echo "$p NOCHANGE NO_FILE $id"; return 0; fi
  st=$(classify "$id" "$S/repo/CLAUDE.md")
  case "${st%% *}" in
    MISSING|STALE) ;;
    UNREADABLE) disarm; rm -rf "$S"; echo "$p REFUSED $st"; return 3 ;;
    *) disarm; rm -rf "$S"; echo "$p NOCHANGE $st $id"; return 0 ;;
  esac

  # 6. write, commit, push the branch, open the PR.
  rewrite "$id" "${st%% *}" "$S/repo/CLAUDE.md" "$S/new.md" && cp "$S/new.md" "$S/repo/CLAUDE.md" \
    || { disarm; rm -rf "$S"; echo "$p FAILED cannot write the section"; alert "$p" "cannot write the section; no PR opened"; return 1; }
  # shellcheck source=lib/git-identity.sh
  . "$SELF/bin/lib/git-identity.sh" 2>/dev/null
  if ! command -v gi_git >/dev/null 2>&1 \
     || ! git -C "$S/repo" checkout -q -b "$br" \
     || ! git -C "$S/repo" add CLAUDE.md \
     || ! ( gi_export && gi_git -C "$S/repo" commit -q -m "$title" -m "Adds the rule section rendered from $(conf_get "$id" topic) in $HARNESS_REPO (BH-9925)." ); then
    disarm; rm -rf "$S"; echo "$p FAILED git commit failed"; alert "$p" "git commit failed; nothing pushed"; return 1
  fi
  . "$SELF/bin/lib/hold-push.sh" || { disarm; rm -rf "$S"; echo "$p FAILED cannot load hold-push"; alert "$p" "cannot load bin/lib/hold-push.sh; nothing pushed"; return 1; }
  # The project's tickets live on its own board, not as issues of this push (none).
  if ! hold_push "$p" none "$S/repo" origin HEAD "$br" new 2>"$S/push.err"; then
    rrs_err "$p: $(tail -n 1 "$S/push.err" 2>/dev/null)"
    disarm; rm -rf "$S"
    echo "$p FAILED push of $br refused"; alert "$p" "push of $br to $slug failed; no PR opened"; return 1
  fi
  {
    echo "Adds the \"$(conf_get "$id" heading | sed 's/^## //')\" section to this repo's \`CLAUDE.md\`."
    echo
    echo "Why: the fleet rule BH-9925 ($HARNESS_REPO#9925) binds every project repo. A build reads this repo's own \`CLAUDE.md\`, so the rule must be in it, self-contained."
    echo
    echo "Source: \`$(conf_get "$id" topic)\` in $HARNESS_REPO. The text sits between \`$RRS_MARK $id\` markers. \`bin/repo-rule-section.sh check\` reads it back; a later change to the topic opens a new PR."
    echo
    echo "Change: ${st%% *} -> PRESENT. Only \`CLAUDE.md\` changes."
    echo
    echo "🤖 Generated with [Claude Code](https://claude.com/claude-code)"
  } > "$S/body.md"
  url=$(cd "$S/repo" && gh_pr_create_ladder_safe "$slug" "$br" "$RR_BRANCH" "$title" "$S/body.md" "$S/pr.err" "")
  disarm; rm -rf "$S"
  if [ -z "$url" ]; then
    echo "$p FAILED branch $br pushed, the PR did not open"
    alert "$p" "branch $br pushed to $slug but the PR did not open; open it by hand or delete the branch"
    return 1
  fi
  echo "$p PR $url"
  return 0
}

gh_pr_create_ladder_safe() {
  # shellcheck source=lib/gh-pr-create.sh
  . "$SELF/bin/lib/gh-pr-create.sh" 2>/dev/null || return 1
  gh_pr_create_ladder "$@" 2>/dev/null
}

# ── main ─────────────────────────────────────────────────────────────────────
VERB="${1:-}"; [ $# -gt 0 ] && shift
case "$VERB" in
  render)
    [ $# -le 1 ] || usage
    id="${1:-}"
    if [ -z "$id" ]; then
      [ "$(section_ids | wc -l)" -eq 1 ] || { rrs_err "name a section: $(section_ids | tr '\n' ' ')"; exit 2; }
      id=$(section_ids)
    fi
    [ -f "$SECTIONS/$id.conf" ] && section_ok "$id" || exit 2
    render "$id"; exit 0 ;;
  origin-check)
    [ $# -eq 2 ] || usage
    origin_check "$1" "$2"; exit $? ;;
  check|open) ;;
  *) usage ;;
esac

TARGET="" PUSH=0
for a in "$@"; do
  case "$a" in
    --push) [ "$VERB" = open ] || usage; PUSH=1 ;;
    --all) [ -z "$TARGET" ] || usage; TARGET=--all ;;
    -*|"") usage ;;
    *) [ -z "$TARGET" ] || usage; TARGET="$a" ;;
  esac
done
[ -n "$TARGET" ] || usage

PAIRS=$(pairs "$TARGET") || exit 2
[ -n "$PAIRS" ] || { rrs_err "$TARGET is not a target of any section in catalog/repo-rule-sections.d/"; exit 2; }
load_gh

RC=0
# fd 3, so a git or gh call inside the loop cannot read the target list.
exec 3<<<"$PAIRS"
while read -r id p <&3; do
  if [ "$VERB" = check ]; then
    check_one "$id" "$p" || RC=1
  else
    r=0; open_one "$id" "$p" "$PUSH" || r=$?
    case "$r" in
      0) ;;
      3) [ "$RC" = 1 ] || RC=3 ;;
      *) RC=1 ;;
    esac
  fi
done
exec 3<&-
exit "$RC"
