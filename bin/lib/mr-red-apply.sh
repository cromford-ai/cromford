#!/bin/bash
# bin/lib/mr-red-apply.sh — BH-9542 (BH-9532.3, #9542): the apply seam of Mr Red's
# migration lever (bin/staff/mr-red.d/60-migration.sh). It is the ONE place a
# migration apply path is called (BH-7563: one seam per vendor). It defines
# functions only and runs nothing on source. The callers load
# bin/jobs-client.sh, bin/lib/staff-contract.sh and bin/lib/mr-red.sh first
# (mrr_setting); the real workflow path also needs gh_rest (bin/lib/gh-rest.sh)
# and, for verify, mmh_decide (bin/lib/migration-hold.sh). jq is needed.
#
# The apply path of a project is the settings row
# staff.mr-red.apply_path.<project> (seed for cromford: `-`):
#   empty or `-`             not configured: no apply, the lever writes outcome
#                            not-configured.
#   workflow:<file.yml>      dispatch that repo workflow (inputs file, ref).
#                            The workflow has no snapshot method, so a
#                            destructive file is never applied through it.
#   anything else            bad: treated as not configured.
#
#   mra_kind <project>       prints none, workflow or bad. A project name that
#                            is not [a-z0-9._-] is bad, with no read.
#   mra_call <project> <slug> <method> <args-json>
#                            methods snapshot, snapshot_verify, apply, verify.
#                            <args-json> keys: file, ref (apply); pr, key, head
#                            (verify). An unknown method prints
#                            `mra fake: unknown method <m>` (the fake) or
#                            `mra: unknown method <m>` to stderr, rc 2.
#                            TEST MODE (HARNESS_TEST_SANDBOX=1 and MRA_FAKE=<dir>):
#                            appends `<method> <compact args>` to
#                            $MRA_FAKE/calls, prints $MRA_FAKE/<method>.out
#                            when it exists, returns the number in
#                            $MRA_FAKE/<method>.rc (default 0). The fake reads
#                            no setting and never calls gh_rest.
#                            REAL, kind workflow: apply = the dispatch, rc 3
#                            (async; the ledger tells the result later), rc 5
#                            on a 4xx answer (not sent), rc 1 on any other
#                            failure (it may have been sent); snapshot and snapshot_verify
#                            = rc 4 (unsupported); verify = mmh_decide again,
#                            rc 0 when MMH_VERDICT is applied, else rc 1.
#                            REAL, kind none or bad: rc 1, no call.
#   mra_command <project> <slug> <method> <args-json>
#                            prints the exact command line the real path runs,
#                            for a dry_run=1 row. rc 1 = kind none or bad, or
#                            an unknown method; rc 4 = the method is
#                            unsupported on this kind (the line still prints).

_MRA_METHODS=" snapshot snapshot_verify apply verify "

mra_kind() {
  local p="${1:-}" v
  [[ $p =~ ^[a-z0-9._-]{1,64}$ ]] && [[ $p != *..* ]] || { printf 'bad\n'; return 0; }
  v=$(mrr_setting "apply_path.$p" "")
  case "$v" in
    ""|-) printf 'none\n' ;;
    *) if [[ $v =~ ^workflow:[A-Za-z0-9._-]+\.ya?ml$ ]] && [[ $v != *..* ]]; then printf 'workflow\n'; else printf 'bad\n'; fi ;;
  esac
}

# _mra_file <project> — the workflow file of a workflow apply path.
_mra_file() { local v; v=$(mrr_setting "apply_path.${1:-}" ""); printf '%s\n' "${v#workflow:}"; }

# _mra_arg <args-json> <key> — one string field of the args, empty when absent.
_mra_arg() { jq -r --arg k "$2" '.[$k] // "" | tostring' <<<"${1:-}" 2>/dev/null; }

_mra_fake() {
  local m="$1" a="$2" rc=0 c
  c=$(jq -c . <<<"$a" 2>/dev/null) || c="$a"
  printf '%s %s\n' "$m" "$c" >> "$MRA_FAKE/calls"
  case "$_MRA_METHODS" in *" $m "*) ;; *) printf 'mra fake: unknown method %s\n' "$m" >&2; return 2 ;; esac
  [ -f "$MRA_FAKE/$m.out" ] && cat -- "$MRA_FAKE/$m.out"
  if [ -f "$MRA_FAKE/$m.rc" ]; then rc=$(tr -d '[:space:]' < "$MRA_FAKE/$m.rc"); [[ $rc =~ ^[0-9]{1,3}$ ]] || rc=1; fi
  return "$rc"
}

mra_call() {
  local p="${1:-}" slug="${2:-}" m="${3:-}" a="${4:-}" kind file ref pr key head
  [ -n "$a" ] || a='{}'
  if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [ -n "${MRA_FAKE:-}" ] && [ -d "$MRA_FAKE" ]; then
    _mra_fake "$m" "$a"; return $?
  fi
  case "$_MRA_METHODS" in *" $m "*) ;; *) printf 'mra: unknown method %s\n' "$m" >&2; return 2 ;; esac
  kind=$(mra_kind "$p")
  [ "$kind" = workflow ] || return 1
  [[ $slug =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
  case "$m" in
    snapshot|snapshot_verify) return 4 ;;
    apply)
      file=$(_mra_arg "$a" file); ref=$(_mra_arg "$a" ref)
      [ -n "$file" ] || return 1
      gh_rest POST "repos/$slug/actions/workflows/$(_mra_file "$p")/dispatches" \
        -f ref=main -f "inputs[file]=$file" -f "inputs[ref]=$ref" >/dev/null && return 3
      # A 4xx answer = GitHub did not start it. Anything else may have.
      [[ ${GH_REST_STATUS:-000} == 4[0-9][0-9] ]] && return 5
      return 1 ;;
    verify)
      pr=$(_mra_arg "$a" pr); key=$(_mra_arg "$a" key); head=$(_mra_arg "$a" head)
      mmh_decide "$p" "$slug" "$pr" "$key" "$head" || return 1
      [ "${MMH_VERDICT:-}" = applied ] ;;
  esac
}

mra_command() {
  local p="${1:-}" slug="${2:-}" m="${3:-}" a="${4:-}" file
  [ -n "$a" ] || a='{}'
  case "$_MRA_METHODS" in *" $m "*) ;; *) return 1 ;; esac
  [ "$(mra_kind "$p")" = workflow ] || return 1
  file=$(_mra_file "$p")
  case "$m" in
    apply)
      printf 'gh_rest POST repos/%s/actions/workflows/%s/dispatches -f ref=main -f %q -f %q\n' \
        "$slug" "$file" "inputs[file]=$(_mra_arg "$a" file)" "inputs[ref]=$(_mra_arg "$a" ref)" ;;
    verify)
      printf 'mmh_decide %q %q %q %q %q\n' "$p" "$slug" "$(_mra_arg "$a" pr)" "$(_mra_arg "$a" key)" "$(_mra_arg "$a" head)" ;;
    *)
      printf '# %s: unsupported on apply path workflow:%s (no snapshot method)\n' "$m" "$file"; return 4 ;;
  esac
}
