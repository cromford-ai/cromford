# shellcheck shell=bash
# bin/lib/human-facts-act.sh — the action a true fact owes (BH-11934,
# BH-11922.0), at most once per ticket and fact. Sourced, never run.
#
#   hfa_run <project> <KEY> <action> <fact> <arg> <evidence>
#     rebuild: claim the `ledgers` row human_facts / "<project> <KEY> <fact>
#     <arg>" as `started`, move the ticket to planned (the order of
#     _ub_rebuild, bin/lib/unblock/act.sh), then bin/launch-fastpath.sh, then
#     write `done` or `failed` with a detail. `done` is terminal. `failed` is
#     claimed again on the next tick.
#   rc 0  done: the ticket is planned. The detail says `launched`,
#         `planned; declined: <reason>` or `planned; fastpath rc <n>`; after a
#         decline the normal queue owns the planned ticket.
#      1  failed: the ticket did not move, or the last ledger write failed
#         (the row then stays `started`; one log line)
#      2  bad arguments or no harness root; no ledger row
#      3  not claimed: done before, or another run holds the row
#      4  the claim did not answer; no action was taken
#      5  the action is not built (`close`, or any other word); no ledger row
#
# The body is a subshell: bin/jobs-client.sh sets shell options and exports the
# secret when it is sourced, and neither may reach the caller.
# Root: ${HARNESS:-${H:-}}, never a literal (D43).

_HFA_DIR="${BASH_SOURCE[0]%/*}"
# shellcheck source=bin/lib/human-facts.sh
command -v hf_knob >/dev/null 2>&1 || . "$_HFA_DIR/human-facts.sh"

# _hfa_launch <root> <project> <KEY> — launch the planned ticket; the ledger
# detail on stdout.
_hfa_launch() {
  local out rc why max
  # Fallback 300 of the settings row human_facts.launch_timeout_s (seconds).
  max=$(hf_knob human_facts.launch_timeout_s 300 1 1800)
  out=$(timeout "$max" "$1/bin/launch-fastpath.sh" "$2" "$3" 2>/dev/null </dev/null); rc=$?
  if [ "$rc" = 0 ]; then echo launched; return; fi
  # The launcher's contract: exit 1 with the declined key on stdout, and the
  # reason in logs/<project>.log.
  if [ "$rc" = 1 ] && grep -qxF -- "$3" <<<"$out"; then
    why=$(grep -F -e "FASTPATH-DECLINED $3 " -e "DISPATCH-MODE hotfix-only:" "$1/logs/$2.log" 2>/dev/null | tail -n 1 \
      | sed -e 's/^.*FASTPATH-DECLINED [^ ]* :: //' -e 's/^.*\(DISPATCH-MODE hotfix-only\).*$/\1/')
    echo "planned; declined: ${why:-no reason logged}"; return
  fi
  echo "planned; fastpath rc $rc"
}

hfa_run() (
  root="${HARNESS:-${H:-}}"
  [ $# -eq 6 ] && [ -n "$root" ] || return 2
  p="$1" key="$2" action="$3" fact="$4" arg="$5" ev="$6"
  [[ $p =~ ^[a-z0-9][a-z0-9._-]*$ && $key =~ ^[A-Z][A-Z0-9]*-[0-9]+$ ]] || return 2
  [ -n "$action" ] && [ -n "$fact" ] && [ -n "$arg" ] && [ -n "${ev//[[:space:]]/}" ] || return 2
  [ "$action" = rebuild ] || return 5
  export HARNESS="$root"
  # shellcheck source=/dev/null
  . "$root/bin/jobs-client.sh" && . "$_HFA_DIR/jobs/lifecycle.sh" || return 4
  lkey="$p $key $fact $arg"
  # Fallback 1800 of the settings row human_facts.claim_stale_s: seconds until
  # another run may take over a row a dead run left at `started`.
  stale=$(hf_knob human_facts.claim_stale_s 1800 30 86400)
  job_ledger_claim human_facts "$lkey" started "$stale" done "$ev" >/dev/null; rc=$?
  case "$rc" in 0) ;; 3) return 3 ;; *) return 4 ;; esac
  # The route refuses a reason above 500 characters.
  body=$(lifecycle_transition "$p" "$key" planned lifecycle "${ev:0:500}" 2>/dev/null); rc=$?
  cur=$(jq -r '.current // empty' <<<"$body" 2>/dev/null)
  if [ "$rc" = 0 ] || { [ "$rc" = 9 ] && [ "$cur" = planned ]; }; then
    st=done; d=$(_hfa_launch "$root" "$p" "$key")
  else
    st=failed; d="transition rc $rc${cur:+, the phase is $cur}"
  fi
  if ! job_ledger_put human_facts "$lkey" "$st" "$d"; then
    hf_log "$p $key: the ledger write '$st' ($d) failed; the row stays started"
    return 1
  fi
  [ "$st" = done ]
)
