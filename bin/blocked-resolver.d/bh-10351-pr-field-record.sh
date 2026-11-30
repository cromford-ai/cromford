# shellcheck shell=bash
# bin/blocked-resolver.d/bh-10351-pr-field-record.sh — BH-10351 (BH-9926): the
# resolver's one-PR reads BEFORE DISPATCH (br_pr_field) answer from the PR
# record in step record.
#
# THE READ. br_pr_field <url> <filter> [what] reads GET pulls/<n> and prints
# one jq filter of it. Before dispatch it decides which park is looked at
# (discovery, the hand-off read, the pr-hold labels, the author, the base).
# On the hub (06Z 2026-11-27) it was 327 PR reads an hour, all outside
# prr_read, with no ledger reason.
#
# THE HOOK (0 driver lines). br_pr_field's one read is `gh_rest GET
# repos/<slug>/pulls/<n>`. gh_rest is the driver's documented override point
# for a read (bin/lib/br/opt/readmemo.sh wraps it the same way, at source
# time). This file wraps gh_rest once more: a GET of that path whose caller
# (FUNCNAME[1]) is br_pr_field goes to brpf_rest, which reads br_pr_field's own
# `filter` local (bash dynamic scope) and prints the whole REST-shaped object,
# so br_pr_field's jq filter, say lines and rc words 0/44/75 stay today's.
# brpf_rest takes the RECORD PATH only when ALL of these hold:
#   - the lane's step (prr_step blocked-resolver; settings row
#     lane.blocked-resolver.gh_source, pinned by the bh-10157 fragment) is
#     `record`;
#   - BR_READMEMO_LIVE is not 0: before dispatch. br_one sets it to 0 at its
#     dispatch line, so a rung's read (it decides a push, close or comment)
#     stays live on GitHub;
#   - no write path is on the call stack (br_close_pr, br_abandon,
#     zr_close_gate, prh_close_gate, br_head_gate): a read that decides a
#     close stays live even outside a rung;
#   - the seam (bin/lib/prr-shadow.d/blocked-resolver.sh) is loaded;
#   - _brpf_filter_ok accepts the filter: it reads only fields the record
#     holds (state, merged_at, head.sha, head.ref, base.ref, user.login and
#     the pr-hold labels test).
# The record path is prr_read blocked-resolver <slug>#<n>@pr with the seam's
# brs_pr_record. A hit makes 0 GitHub calls. A miss logs PRR_MISS and reads
# GitHub ONCE (brpf_github: the wrapped gh_rest, so GH_REST_STATUS is today's)
# with GH_REASON=record-miss:<why>, and brs_pr_note writes GitHub's answer back
# (rc 0 only). Every other case is today's read, byte for byte (the wrapped
# gh_rest). _BRPF_GH=1 forces it.
#
# FAIL OPEN. No prr-shadow lib, no seam, or no gh_rest when this file is
# sourced: today's read. BR_OPT_OFF=bh-10351-pr-field-record does not source
# this file, so gh_rest is not wrapped.
if ! command -v prr_read >/dev/null 2>&1 && [ -n "${H:-}" ] && [ -r "$H/bin/lib/prr-shadow.sh" ]; then
  # shellcheck source=bin/lib/prr-shadow.sh
  . "$H/bin/lib/prr-shadow.sh"
fi
if ! command -v brs_pr_record >/dev/null 2>&1 && command -v prr_seam_load >/dev/null 2>&1; then
  prr_seam_load blocked-resolver || true
fi
# Pin the step once, when an earlier fragment did not (BR_OPT_OFF named it).
if command -v prr_pin >/dev/null 2>&1 && [ "${GH_SOURCE_LANE:-}" != blocked-resolver ]; then
  prr_pin blocked-resolver || true
fi

# _brpf_filter_ok <filter> — rc 0 when the filter reads only record fields.
# An exact list, not a parser: a new call site's filter takes the GitHub read
# until it is added here.
_brpf_filter_ok() {
  local f="${1:-}"
  case "$f" in
    .head.ref|.head.sha|.base.ref|.user.login) return 0 ;;
    'if .state=="closed" and .merged_at!=null then "merged" else .state end') return 0 ;;
    '"\(if .state=="closed" and .merged_at!=null then "merged" else .state end) \(.head.sha // "")"') return 0 ;;
    '"\(.state // "") \(.head.sha // "")"') return 0 ;;
  esac
  # The pr-hold gate (bh-8474): the state and one label test.
  [[ "$f" =~ ^\"\\\(\.state\ //\ \"\"\)\ \\\(any\(\.labels\[\]\?\;\ \.name\ ==\ \"[A-Za-z0-9._:/\ -]{1,50}\"\)\)\"$ ]]
}

# _brpf_in_write — rc 0 when a write path is on the call stack.
_brpf_in_write() {
  local fn
  for fn in "${FUNCNAME[@]}"; do
    case "$fn" in br_close_pr|br_abandon|zr_close_gate|prh_close_gate|br_head_gate) return 0 ;; esac
  done
  return 1
}

# brpf_github <file> <slug> <n> — the GitHub side: today's read of the whole
# object, through the gh_rest this file wrapped.
brpf_github() {
  _brpf_gh_rest GET "repos/${2:-}/pulls/${3:-}" > "${1:-/dev/null}"
}

# THE MEMO. Before this fragment every br_pr_field read of one PR before
# dispatch was ONE GitHub read: the run's read memo (bin/lib/br/opt/readmemo.sh)
# answered the 2nd..Nth. The record path does not go through gh_rest, so each
# read was one more record GET (3-4 per PR on the bh-10157 rig). A record
# answer (a hit, or GitHub's answer after a miss) is kept as `pr-record.json`
# in the same per-run, per-PR memo dir (_br_memo_pr_dir), for
# BR_READMEMO_MAX_AGE_S: br_opt_readmemo_drop at the dispatch line, a close and
# any non-GET on the PR remove that dir, as they do for the GitHub memo. No
# readmemo module (BR_READMEMO=0, its switch): no memo, one record GET a read.
_brpf_memo_file() {
  command -v _br_memo_pr_dir >/dev/null 2>&1 || return 1
  local d; d=$(_br_memo_pr_dir "repos/$1/pulls/$2") || return 1
  printf '%s/pr-record.json' "$d"
}
# _brpf_memo_get <slug> <n> <out> — rc 0 = a memo answer younger than
# BR_READMEMO_MAX_AGE_S copied to <out>.
_brpf_memo_get() {
  local f now mt
  f=$(_brpf_memo_file "$1" "$2") && [ -s "$f" ] || return 1
  now="${EPOCHSECONDS:-$(date -u +%s)}"; mt=$(stat -c %Y "$f" 2>/dev/null) || return 1
  [ $(( now - mt )) -ge 0 ] && [ $(( now - mt )) -lt "${BR_READMEMO_MAX_AGE_S:-300}" ] || return 1
  cp -f "$f" "$3" 2>/dev/null || return 1
  command -v br_count >/dev/null 2>&1 && br_count memo-hit
  return 0
}
# _brpf_memo_put <slug> <n> <answer-file> — keep one record answer (an object).
_brpf_memo_put() {
  local f
  f=$(_brpf_memo_file "$1" "$2") || return 0
  jq -e 'type == "object"' "$3" >/dev/null 2>&1 || return 0
  mkdir -p "${f%/*}" 2>/dev/null && cp -f "$3" "$f.tmp.$BASHPID" 2>/dev/null && mv -f "$f.tmp.$BASHPID" "$f" 2>/dev/null
  rm -f "$f.tmp.$BASHPID" 2>/dev/null
  return 0
}

# brpf_rest <path> — gh_rest's contract for `GET repos/<slug>/pulls/<n>` from
# br_pr_field: the object on stdout, rc 0 / 44 / 75, GH_REST_STATUS set. The
# filter is br_pr_field's `filter` local. Writes only its own temp file.
brpf_rest() {
  local p="${1:-}" slug num tmp rc src=github
  if [[ "$p" =~ ^repos/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pulls/([1-9][0-9]{0,9})$ ]]; then
    slug="${BASH_REMATCH[1]}"; num="${BASH_REMATCH[2]}"
  fi
  if [ -z "${num:-}" ] || [ "${BR_READMEMO_LIVE:-1}" = 0 ] || ! _brpf_filter_ok "${filter:-}" || _brpf_in_write \
     || ! command -v prr_read >/dev/null 2>&1 || ! command -v brs_pr_record >/dev/null 2>&1 \
     || [ "$(prr_step blocked-resolver)" != record ] || ! tmp=$(mktemp "${TMPDIR:-/tmp}/brpf.XXXXXX"); then
    _brpf_gh_rest GET "$p"; return $?
  fi
  if _brpf_memo_get "$slug" "$num" "$tmp"; then rc=0; src=memo
  else
    prr_read blocked-resolver "$slug#$num@pr" "$tmp" brs_pr_record brpf_github brs_pr_norm "$slug" "$num"; rc=$?
    [ "${PRR_SOURCE:-}" = record ] && src=record
    [ "$rc" = 0 ] && _brpf_memo_put "$slug" "$num" "$tmp"
  fi
  if [ "$rc" = 0 ]; then
    [ "$src" = github ] || { GH_REST_STATUS=200; GH_REST_REASON=$src; }
    cat "$tmp"
  fi
  rm -f "$tmp"
  return "$rc"
}

# _brpf_gh_wrap <gh_rest args> — the body of the wrapped gh_rest. Its frames:
# [0] this function, [1] gh_rest, [2] gh_rest's caller.
_brpf_gh_wrap() {
  if [ "${FUNCNAME[2]:-}" = br_pr_field ] && [ -z "${_BRPF_GH:-}" ] && [ "$#" = 2 ] && [ "${1:-}" = GET ]; then
    brpf_rest "$2"; return $?
  fi
  _brpf_gh_rest "$@"
}

# The wrap, once per gh_rest definition (a test may define a stub after the
# first source and source this file again). gh_rest is installed by eval, as
# bh-9468-row-cap.sh wraps its driver names: a fragment never defines a driver
# name in its text (the bh-7450 fragment checker, V1).
if declare -F gh_rest >/dev/null 2>&1 && ! declare -f gh_rest | grep -q '_brpf_gh_wrap'; then
  eval "$(declare -f gh_rest | sed '1s/^gh_rest /_brpf_gh_rest /')"
  eval 'gh_rest() { _brpf_gh_wrap "$@"; }'
fi
