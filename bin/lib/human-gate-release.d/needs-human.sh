# shellcheck shell=bash
# bin/lib/human-gate-release.d/needs-human.sh — the needs-human human-gate
# release (BH-9581). hg_release needs-human <project> <KEY> <answer> calls
# hgr_needs_human. The gate comes from bin/needs-human-hold.sh step 8.
#
# THE EXISTING RELEASE PATH. There is no bin/needs-human-release* script. A
# needs-human pause lifts on a `HUMAN-STEP-DONE:` comment directly over the
# NEEDS-HUMAN: marker on the ticket thread (bin/lib/hold.sh hold_classify), and
# bin/lib/needs-human/release.sh nh_release_evidence carries that comment into
# the next build. For a person's `done: <what>` answer on the console or the
# thread, this seam posts that comment as the App, tagged
# `<!-- hg-done:g-<id> -->`. The two readers hear a tagged done ONLY from an
# App in HARNESS_SELF_APPS, and the tag is posted only here, only for a person's
# explicit answer (HG_ANSWERED_BY console or reply, HG_ANSWERER set).
#
# hgr_needs_human <project> <KEY> <answer>
#   rc 0  the default ("keep the builds paused" / "keep the step on the
#         ticket") or `hold`: a no-op. Or: the done is posted (or the thread
#         already has one) and the gate is closed (a failed close is one stderr
#         line, still rc 0: the pause is lifted).
#   rc 1  the thread is unreadable or the POST failed: nothing posted, no close.
#   rc 2  a bad key.
#   rc 4  refused: hg_release_allowed refused, or the answer source is not
#         console / reply, or no HG_ANSWERER.
#   rc 5  no thread channel (a product board, or no repo slug).
#   rc 6  the answer is not a done answer (`1`, the recommended text, `done`
#         with no text): one stderr line that names the form. Nothing posted.
#
# A done answer: `done: <what>` or `human-step-done: <what>`, any case, with
# text after the colon. The text is flattened (_hg_one), any token masked (the
# prefixes of bin/needs-human-hold.sh step 5) and cut to HGR_NH_WHAT_MAX chars.

# Field validation, not a knob: one comment line, the same class as the
# answer route's ANSWER_MAX (worker/jobs/src/routes/human-gates-answer.js).
HGR_NH_WHAT_MAX=500
# The token mask of bin/needs-human-hold.sh step 5 (one seam function per
# file, tests/human-gate-format.bh-9559-test.sh F9, so it is a sed program).
HGR_NH_MASK='s/(^|[^A-Za-z0-9_])(gh[pousr]_|github_pat_|sk-)[A-Za-z0-9_-]{16,}/\1\2[masked]/g'

hgr_needs_human() {
  local p="${1:-}" key="${2:-}" ans="${3:-}" rc one what root slug bp n ev body gid via c
  # Both default answers are a no-op whatever the answer source: check the
  # go-live default before the guard that refuses an empty HG_ANSWERED_BY.
  hg_release_allowed needs-human "keep the step on the ticket" "$ans" 2>/dev/null; [ $? = 1 ] && return 0
  hg_release_allowed needs-human "keep the builds paused" "$ans"; rc=$?
  [ "$rc" = 1 ] && return 0
  [ "$rc" = 0 ] || return "$rc"
  [[ "$key" =~ ^[A-Z]+-[0-9]+$ ]] || { echo "hgr_needs_human: refused key '$key' (want PREFIX-<n>)" >&2; return 2; }
  case "${HG_ANSWERED_BY:-}" in
    console) via="console" ;;
    reply) via="ticket thread" ;;
    *) echo "hgr_needs_human: $p $key: refused: only a person's console or thread answer releases a pause (HG_ANSWERED_BY='${HG_ANSWERED_BY:-}')" >&2; return 4 ;;
  esac
  [ -n "${HG_ANSWERER:-}" ] || { echo "hgr_needs_human: $p $key: refused: no HG_ANSWERER" >&2; return 4; }
  one=$(_hg_one "$ans")
  shopt -s nocasematch
  if [[ "$one" =~ ^(done|human-step-done)[[:space:]]*:[[:space:]]*([^[:space:]].*)$ ]]; then
    what=${BASH_REMATCH[2]}; shopt -u nocasematch
  else
    shopt -u nocasematch
    echo "hgr_needs_human: $p $key: not a done answer; do the step, then answer: Gate g-${HG_GATE_ID:-<id>} done: <what you did>" >&2
    return 6
  fi
  what=$(printf '%s' "$what" | sed -E "$HGR_NH_MASK" | cut -c1-"$HGR_NH_WHAT_MAX")
  gid=${HG_GATE_ID:-0}; [[ "$gid" =~ ^[0-9]+$ ]] || gid=0
  # The thread: an issues board ("-") with an owner/repo slug.
  root=$(_hg_root)
  [ -n "$root" ] && [ -x "$root/bin/fleet-conf.sh" ] || { echo "hgr_needs_human: $p $key: no bin/fleet-conf.sh (no HARNESS root)" >&2; return 5; }
  # The board prefix through the tracker seam (BH-7919 ratchet).
  # shellcheck source=bin/lib/tracker.sh
  command -v tracker_board_prefix >/dev/null 2>&1 || . "$root/bin/lib/tracker.sh" 2>/dev/null || true
  bp=$(HARNESS="$root" tracker_board_prefix "$p" 2>/dev/null) || bp=""
  slug=$("$root/bin/fleet-conf.sh" "$p" repo 2>/dev/null) || slug=""
  if [ "$bp" != "-" ] || [[ ! "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "hgr_needs_human: $p $key: no ticket thread to post on (board prefix '$bp', repo '$slug')" >&2
    return 5
  fi
  n=${key##*-}
  # Read the thread once. A done already there (a person's, or an earlier
  # tagged one) lifted the pause: post nothing.
  command -v gh_rest >/dev/null 2>&1 || . "$root/bin/lib/gh-rest.sh" 2>/dev/null
  command -v nh_release_evidence >/dev/null 2>&1 || . "$root/bin/lib/needs-human/release.sh" 2>/dev/null
  command -v nh_release_evidence >/dev/null 2>&1 || { echo "hgr_needs_human: $p $key: no bin/lib/needs-human/release.sh" >&2; return 1; }
  ev=$(nh_release_evidence "$slug" "$n") || { echo "hgr_needs_human: $p $key: thread $slug#$n unreadable; nothing posted, the gate stays open" >&2; return 1; }
  if [ -z "$ev" ]; then
    body=$(printf 'HUMAN-STEP-DONE: %s\n\n%s answered gate g-%s through the %s.\n<!-- hg-done:g-%s -->' \
      "$what" "$(_hg_one "$HG_ANSWERER" | sed -E "$HGR_NH_MASK")" "$gid" "$via" "$gid")
    # The post goes through the GitHub Issues adapter (BH-7919 seam), as the
    # App; the App token is dropped again right after (gh_auth_reset).
    # shellcheck source=bin/lib/tracker/github-issues.sh
    command -v trk_gh_comment >/dev/null 2>&1 || . "$root/bin/lib/tracker/github-issues.sh" 2>/dev/null
    command -v trk_gh_comment >/dev/null 2>&1 || { echo "hgr_needs_human: $p $key: no bin/lib/tracker/github-issues.sh; nothing posted, the gate stays open" >&2; return 1; }
    command -v gh_auth_for >/dev/null 2>&1 || . "$root/bin/lib/gh-app-auth.sh" 2>/dev/null
    local bf prc=0
    bf=$(mktemp "${TMPDIR:-/tmp}/hgr-nh.XXXXXX") || { echo "hgr_needs_human: $p $key: no temp file; nothing posted, the gate stays open" >&2; return 1; }
    printf '%s' "$body" > "$bf"
    command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$slug" || true; }
    TRK_SLUG="$slug" trk_gh_comment "$n" "$bf" >/dev/null 2>&1 || prc=$?
    command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset
    rm -f "$bf"
    [ "$prc" = 0 ] || { echo "hgr_needs_human: $p $key: POST to $slug#$n failed; nothing posted, the gate stays open" >&2; return 1; }
  fi
  # The gate closes only after the done is on the thread.
  c=$(_hg_client) || c=""
  if [ -z "$c" ] || ! "$c" human-gate-close "$(jq -nc --arg r "$p" --arg k "$key" \
       --arg w "HUMAN-STEP-DONE posted for $(_hg_one "$HG_ANSWERER") (g-$gid)" \
       '{repo: $r, key: $k, lane: "needs-human", why: $w}')" >/dev/null 2>&1; then
    echo "hgr_needs_human: $p $key: the done is on the thread, but POST /api/human-gates/close failed; the gate stays open until its default" >&2
  fi
  return 0
}
