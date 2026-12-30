#!/bin/bash
# alert-writer: by-design — a PreToolUse hook whose exit status is the verdict: its LOUD path must write with PATH broken (alert-line drops the line without tr), and a network beat before exit 2 risks a hook timeout the CLI reads as allow.
# bin/iron-law-guard.sh — the act-time iron-law guard (SDLC item 1, 2026-08-29).
#
# A PreToolUse hook on Bash for harness build/triage sessions. It mechanically
# DENIES the six irreversible families the machine-wide rules already forbid in
# prose — merging a PR, pushing (main, and since BH-2741 any branch), pointing
# prisma at a live DB, writing a prod DB with a raw client, deploying/promoting
# on Vercel, and pointing a destructive filesystem verb at the harness's own
# state — at the moment the agent tries them, instead of finding them in a
# review or a post-mortem.
#
# FAMILY 2 HAS TWO RULES. `push-main` is judged first and keeps its name.
# `agent-push` (BH-2741) is every other `git push` from a guarded lane: the
# harness pushes the branch after the session, through bin/lib/hold-push.sh,
# which re-reads the ticket's HOLD at the push; an agent pushing its own branch
# walked past that read. After the deny is decided, the guard does ONE bounded
# hold read (hold_push_verdict, `timeout 6`) so its one findings line ends in
# ` :: hold=held|clear|unreadable|unchecked …`. The read can change that wording
# and nothing else.
#
# WHY AT ACT TIME. Every one of these is already written down (CLAUDE.md iron
# guardrails 1 and 2, the remediator's --disallowedTools list, three prompt
# files). Prose stops an agent that reads carefully; it does not stop one that
# is nine hours into a build and reaching for the obvious next command. The
# review lens catches it AFTER the merge already happened, which is exactly the
# case where catching it is worth nothing.
#
# HOOK CONTRACT (Claude Code PreToolUse):
#   exit 0  — allow. Nothing is printed on an allowed command.
#   exit 2  — BLOCK, and stderr is fed back into the model's context as the
#             reason. That is the same contract bin/edit-feedback-hook.sh uses
#             for its PostToolUse feedback.
#   any other nonzero — a non-blocking hook error; the tool call proceeds. This
#             script must therefore never end on one, and since #409 it cannot:
#             every exit is routed to a verdict.
# FOUR VERDICTS, and a crash is one of them (#409):
#   allow        exit 0, silent.
#   deny         exit 2 + the reason on stderr + a findings.log row.
#   LOUD/INERT   exit 0 + one ALERTS line. A SELF-DIAGNOSED degrade — no jq on
#                PATH, an empty or non-JSON payload, a child killed by its own
#                bound — denies nothing. That is a stated trade: a misconfigured
#                box is visible in ALERTS.log within one tick, whereas failing
#                closed on it takes the whole fleet's build lanes down.
#   CRASH-BLOCK  exit 2 + the same refusal shape + one ALERTS line. A guard that
#                ends WITHOUT deciding — a signal, a `set -u` abort, a syntax
#                error from a later edit, any exit before a verdict — refuses.
# The difference between the last two is who noticed. A guard that knows what is
# wrong with it can say so and step aside; a guard that was killed mid-thought
# knows nothing about the command it was judging, and every family it exists to
# stop is irreversible. It fails closed.
#
# THE ONE REMAINING FAIL-OPEN is the CLI's own hook budget: bin/agent-call.sh
# wires this hook with `timeout:30`, and a hook the CLI has ABANDONED is ignored
# whatever it prints, so no exit code can answer it. The defence is staying under
# it, which is why every child spawned below carries its own bound: read 3s + jq
# 5s + parser 5s is 13s (18s with the parser bound at its cap of 10). The git and
# alias reads after that share what is left until second 22 (_bound, plus 1s for
# the last branch read), and an agent-push deny adds its 6s hold read: 29s. (Each grep over a program text or an unparsed text is 2s and those paths
# read no hold.) SIGKILL is the same shape and is untrappable by construction.
#
# WHO SENDS THE SIGTERM, the two senders that actually reach this hook:
#   1. The STAGE WINDOW. Every runner in bin/agent-call.sh runs under
#      `timeout --kill-after=120 "$TO"`. GNU timeout puts itself and its child in
#      their own process group and signals the WHOLE group on expiry, so a hook
#      in flight when a stage deadline lands is killed alongside `claude`. The
#      session is dying either way, but the verdict must still be a block and the
#      ALERTS line must stop claiming an unguarded call ran.
#   2. The CLI's PreToolUse hook budget above — abandonment, not a signal this
#      script can answer. See the bound.
#
# LANE FENCE, IN TWO TIERS. A session with NO HARNESS_LANE marker is not a
# harness session and this hook has no opinion on it at all.
#   Families 1-5 are about AUTHORITY this box's build stages do not have, so they
#   stay fenced to the guarded stages: HARNESS_LANE_GUARDED=1, which
#   bin/agent-call.sh exports for every stage that is not exempt (BH-11952 F328,
#   knob IRON_LAW_EXEMPT), or a HARNESS_LANE that is on the list in this file
#   (plan/execute/review/fix/qa/triage/lead-review). Marked lanes that keep
#   merge/deploy authority — the orchestrator conversation, box-chat, greenfield
#   — are not judged by them, and neither are the merge-lane scripts
#   (merge-sweep.sh, merge-queue.sh, poll-commands.sh, run-build.sh's own gated
#   tier-1 step), which are plain bash with no hook at all.
#   Family 6 fires on EVERY marked lane, those three included: nobody on this box
#   has authority to delete the harness's env/state/logs/builds/flags/locks, the
#   repo checkouts or the key material, and an `rm -rf` typed in a chat lane
#   destroys exactly as much as one typed in a build lane.
#   Family 7 (BH-8103) fires only on the review lane on a LIVE harness box (the
#   deploy checkout exists, or HARNESS_LIVE=1): a review there is static, so it
#   moves no shared checkout and runs no suite. See the family 7 section below.
# The fence is checked here as well as at the wiring point on purpose: a settings
# file that leaks into another session must still be inert.
#
# WHAT IS JUDGED (BH-11952). The raw command goes through a shell parser,
# bin/lib/shell-words.py, and every family reads its records, never the text. So
# a verb counts in command position only: after a newline, `&`, `(`, `then`, in a
# function body, a `$( )`, a heredoc that a shell reads, behind `sudo -n`, `env
# -S`, `xargs`, `bash -lc`, `npx -p`, as `"gh"`, `g\h`, `g[h]` or `$X pr merge`.
# The same words inside an argument, or in a heredoc that `cat` writes to a file,
# are data. A text that does not parse, or a parser that is missing or out of
# time, is refused (rule `unparsed`) when it names a guarded verb and allowed
# when it does not. A python/node/perl/ruby program is refused (rule
# `interp-call`) when it starts a process and holds a guarded command.
#
# NOT A SANDBOX — THIS IS A TRIPWIRE. It reads the command string the agent asked
# to run, so a determined session can still reach every one of these verbs
# through a path this matcher does not model. The WALL for the filesystem family
# is filesystem-level immutability (`chattr +i`, ticket #388); family 6 here is
# the tripwire that catches the reach-for-the-obvious-command failure, which is
# the one that actually happens, and files it where somebody reads it in a tick.
#
# FAMILY 8 (BH-9912) — KNOB-GATED, guarded lanes only. On only when
# DENY_GUARDRAILS is the literal `1` (settings rows
# lib.deny-guardrails.deny_guardrails / lib.deny-guardrails.<project>.deny_guardrails,
# default 0; bin/agent-call.sh exports it). It judges the authority shapes a
# `permissions.deny` prefix rule (bin/deny-guardrails-settings.json) cannot see:
#   dg-d1-remote   `wrangler d1 execute|migrations apply … --remote` that writes:
#                  migrations apply, a --file, or a write keyword in the SQL. A
#                  SELECT on --remote and any --local run stay allowed.
#   runner forms   `pnpm|yarn|bun <prisma|vercel|vc|wrangler|gh|git> …` is judged
#                  one level down, so `pnpm prisma db push` meets family 3.
# HONEST LIMITS of family 8 — these get through: `npm run <script>` aliases;
# wrangler on codex lanes (no wrangler PATH shim); `wrangler deploy` (not in the
# ticket list).
#
# FAMILIES 1-5 IN DETAIL (BH-11952):
#   1  `gh pr merge` behind any flags, and rule dg-api-merge with no switch: `gh
#      api` PUT …/pulls/<n>/merge, POST …/merges (fields with no -X imply POST),
#      graphql mergePullRequest / mergeBranch / enablePullRequestAutoMerge /
#      enqueuePullRequest. Reads of the same paths stay allowed.
#   2  push, send-pack, http-push, subtree push, and an alias that runs one. An
#      alias is read with `git config` and its text is judged. Rule git-alias: the
#      alias comes from the command line, or cannot be read.
#   3  prisma: an allow list of the verbs that leave the database alone.
#   4  database clients: allowed when every host in the call is this machine, or
#      when each statement is one read (bin/lib/shell-words.py, db_facts).
#   5  vercel: allowed when the first word that is not an option or its value is on
#      the read list, and no word anywhere deploys.
# HONEST LIMITS of 1-5 — these get through: `gh pr $X`, `gh $X merge 5` and `git $X
# origin main` with X unknown; `gh api
# graphql` with its query in a file; `gh api` that moves a branch ref or writes a
# file (…/contents/…); a merge through `curl` or `wget` with a token; a command
# in `git submodule foreach`, `git rebase --exec` or `git bisect run`; a SELECT
# that calls a user-defined function that writes.
#
# HONEST LIMITS of every family: a wrapper that shell-words.py does not know
# in front of a command in plain words (`mywrap gh pr merge 5`; a quoted text with a
# separator and `sh -c` behind it are judged); an SQL text with an expansion nobody
# can read counts as what the rest of it says; a script that an earlier call wrote and this one
# runs, a `set -- git "$@"` inside a function whose caller gives the verb, and a text piped into a shell from a source that is not a literal in the
# same command (`curl … | bash`).
#
# HONEST LIMITS of family 6 — all of these get through, by construction:
#   - `xargs rm` with targets that are not literal text in the same command, or
#     the start directories of a `find` in front of the pipe
#   - `$(...)` and backtick targets: a computed path is unresolvable, so allowed
#   - `..` walks, if coreutils `realpath` is missing from the box (it is used for
#     lexical normalization and there is no hand-rolled fallback)
#   - a NAME assigned in the same command to something that is not one literal
#     (`X=$(…)`, two assignments, or an assignment after the verb): the name is
#     unresolvable rather than empty, which is an allow
#   - variables the agent exported INSIDE its own shell mid-session: this hook is
#     a separate process and only sees the environment it was launched with, so
#     such a variable reads as unset — and an unset variable in a target is
#     refused as its own rule, with the literal-path hint in the message
#   - `dd of=/root/harness/env/x`, `cp /dev/null <file>`, `mv` over a file
#   - `find … | while read f; do rm "$f"; done`, and `find -fprint <file>`
#   - python/node doing os.remove / fs.rmSync
#   - shell aliases, and functions defined in an earlier call
set -uo pipefail
# Bytes, not characters: every rule compares ASCII, and bash replaces characters
# in a 460 KB command in 9 s under a UTF-8 locale and in 0.1 s under C.
LC_ALL=C
SECONDS=0   # bash takes a SECONDS from the environment, and _bound counts from here

HARNESS="${HARNESS:-/root/harness}"
LANE="${HARNESS_LANE:-}"
# The stages that are guarded with no mark. bin/agent-call.sh marks each stage it
# guards with HARNESS_LANE_GUARDED=1 (its default is every stage that is not
# exempt), so this list is for a session that carries only HARNESS_LANE.
GUARDED_LANES="${IRON_LAW_LANES:-plan execute review fix qa triage lead-review}"
# date, with a builtin fallback: the degraded paths below have to be able to
# stamp their ALERTS line even when PATH itself is what is broken.
STAMP() { date -u '+%Y-%m-%d %H:%M:%SZ' 2>/dev/null || TZ=UTC printf '%(%Y-%m-%d %H:%M:%SZ)T\n' -1; }

# Every path out of this script is one of four DECISIONS: allow (0), block (2),
# degrade-loudly (LOUD -> an ALERTS line, then 0), or CRASH-BLOCK (2). The
# fourth is the one #409 added. Anything that ends this script without a verdict
# — an unbound variable under `set -u`, a syntax error introduced by a later
# edit, a signal — used to exit with the shell's own status, and the CLI reads
# any status other than 2 as a non-blocking hook error and runs the command
# anyway. A guard that stops guarding at the exact moment it is killed is not a
# guard, so an undecided exit is now a REFUSAL, announced once in ALERTS.
#
# This is not hypothetical: the first live run of this guard against the real
# CLI read stdin as `< /dev/stdin`, which the hook environment cannot open ("No
# such device or address"), and the script died on the unbound $IN before a
# single line of ALERTS. It looked exactly like a working guard. #409 is the
# recurrence: a stage window expiring mid-build SIGTERMs the hook (the 09-07 and
# 09-10 execute lanes), and the guard filed "that Bash call ran UNGUARDED" with
# rc=0 — because on an untrapped fatal signal bash runs the EXIT trap with $? of
# the last COMPLETED command, and then dies with the signal's own status.
DECIDED=0

CRASH_BLOCK() { # crashed guard: block, say where, exactly once
  local why="${1:-unknown}"
  [ "$DECIDED" = 1 ] && return 0          # a verdict already stands; a late signal changes nothing
  DECIDED=1
  # An UNMARKED session gets no opinion from the crash path either — same fence
  # as the normal path, so a leaked settings file stays inert.
  [ -n "$LANE" ] || exit 0
  mkdir -p "$HARNESS/logs" 2>/dev/null
  # $why is a signal name or an rc, NEVER the command string: a crash must not
  # become a new path for a connection string into ALERTS.log (iron law 3).
  echo "$(STAMP) [${HARNESS_LANE_PROJECT:-unknown}] [iron-law] guard crashed: $why — lane $LANE, that Bash call was BLOCKED (fail closed). Fix $HARNESS/bin/iron-law-guard.sh." \
    >> "$HARNESS/logs/ALERTS.log" 2>/dev/null
  printf '{"decision":"block","reason":"guard crashed: %s"}\n' "$why"
  printf 'BLOCKED by the harness act-time iron-law guard: the guard crashed (%s) before reaching a verdict in lane %s. It fails closed, so this call did not run. Retry it once; if it blocks again, stop and say so in your output.\n' "$why" "$LANE" >&2
  exit 2
}

# The rc is passed IN, not read off $? inside the function: by the time the
# trap body has called into a function, $? is the status of the trap's own
# first command, so `local rc=$?` logged rc=0 for every crash — an audit line
# that says the guard exited cleanly is exactly as useless as no audit line.
_exit_audit() {
  local rc="${1:-0}"
  [ "$DECIDED" = 1 ] && return 0
  CRASH_BLOCK "exited rc=$rc before a verdict"
}
# CRASH_BLOCK is defined ABOVE the traps on purpose: bash reads this file top
# down, and a signal landing between the trap and the definition would call a
# name that does not exist yet. `exit 2` inside a trap sets the script's status,
# which is what turns a 143 into a refusal the CLI honours.
trap '_exit_audit $?' EXIT
trap 'CRASH_BLOCK SIGTERM' TERM
trap 'CRASH_BLOCK SIGINT' INT
trap 'CRASH_BLOCK SIGHUP' HUP
# SIGKILL is absent because it is untrappable: it is the second stage of the
# stage window's `timeout --kill-after=120`, 120s after the SIGTERM above.

ALLOW() { DECIDED=1; exit 0; }

LOUD() { # broken guard: deny nothing, but say so where somebody reads it
  DECIDED=1
  mkdir -p "$HARNESS/logs" 2>/dev/null
  echo "$(STAMP) [${HARNESS_LANE_PROJECT:-unknown}] act-time iron-law guard INERT in lane $LANE: $1 — Bash calls in this session are running UNGUARDED (merge/push/deploy/prod-write are prompt-only here). Fix $HARNESS/bin/iron-law-guard.sh." \
    >> "$HARNESS/logs/ALERTS.log" 2>/dev/null
  exit 0
}

# read, not cat: a builtin cannot itself be the missing dependency, so a broken
# PATH is reported as the missing jq below rather than as unreadable stdin. NO
# `< /dev/stdin` REDIRECT — the CLI hands a hook a pipe that cannot be reopened
# through /dev/stdin, and that redirect is what silently disarmed the first live
# run of this guard. Initialized first so a failed read degrades loudly instead
# of tripping `set -u`.
# BOUNDED. The CLI hands the hook a pipe it does not always close: a payload
# with no NUL terminator leaves this read blocked until the PreToolUse budget
# abandons the whole hook — the one case no exit code can answer, so the defence
# is never reaching it. TMOUT bounds the read builtin (it is only honoured by
# `read` in a non-interactive shell) so the guard reaches a verdict — or degrades
# loudly — on its own schedule instead of the caller's.
IN=""
TMOUT=3
IFS= read -r -d "" IN || true
unset TMOUT
# Drained BEFORE the lane fence so an unguarded session never leaves the caller
# writing into a closed pipe (SIGPIPE).

# Not a harness build/triage session -> this hook has no opinion at all.
[ -n "$LANE" ] || ALLOW
# FULL=1 -> agent-call.sh marked the session as guarded, or the lane is on the
# guard's own list, so families 1-5 are judged too. FULL=0 -> a marked lane that
# keeps its merge/deploy authority, and only family 6 applies there.
FULL=0
[ "${HARNESS_LANE_GUARDED:-}" = 1 ] && FULL=1
case " $GUARDED_LANES " in *" $LANE "*) FULL=1 ;; esac
# Family 8 switch (BH-9912). Row lib.deny-guardrails[.<project>].deny_guardrails,
# default 0 (catalog/lanes.d/_lib.deny-guardrails.json); only the literal 1 is on.
DG=0; [ "${DENY_GUARDRAILS:-0}" = 1 ] && DG=1
# LIVE_REVIEW=1 -> the review lane on a live harness box, and family 7 is
# judged too (BH-8103). A box is live when it carries the deploy checkout
# (the hub and every Orgo box do; Fly pool machines and CI runners do not).
# HARNESS_LIVE=1/0 is the operator's override; any other value falls back to
# the checkout test.
ILG_CHECKOUT="${HARNESS_CHECKOUT:-/root/harness-checkout}"
case "${HARNESS_LIVE:-}" in
  1) LIVE=1 ;;
  0) LIVE=0 ;;
  *) LIVE=0; [ -e "$ILG_CHECKOUT/.git" ] && LIVE=1 ;;
esac
LIVE_REVIEW=0
[ "$LANE" = review ] && [ "$LIVE" = 1 ] && LIVE_REVIEW=1

[ -n "$IN" ] && [ "${IN#\{}" != "$IN" ] || LOUD "the hook payload was empty, unreadable on stdin, or not JSON"
command -v jq >/dev/null 2>&1 || LOUD "jq is not on PATH, so the hook payload cannot be parsed"

# ONE jq spawn, not three: this runs before EVERY Bash call in every build and
# triage session on the fleet, so its own cost is part of the design. The fields
# come back NUL-terminated and the command stays RAW: a newline ends a command,
# so a flattened copy hides every verb after the first line (BH-11952 F60).
# BOUNDED, like every other child this script spawns. The CLI abandons a hook at
# 30s (agent-call.sh's `timeout:30`) and ignores whatever it prints afterwards,
# so that is the one deadline the guard cannot fail closed against. Staying under
# it is the whole defence; the sum is in the header.
# A child killed by its bound yields no output, which lands on LOUD below.
mapfile -d '' -t J < <(timeout 5 jq -j '((.tool_name // ""), (.tool_input.command // ""), (.cwd // ""), (.session_id // "")) | tostring | (split("\u0000") | join("")) + "\u0000"' <<<"$IN" 2>/dev/null)
[ "${#J[@]}" -ge 4 ] || LOUD "jq could not read tool_name/tool_input out of the hook payload"
TOOL="${J[0]:-}"; CMD="${J[1]:-}"; CWD="${J[2]:-}"; SID="${J[3]:-}"
[ "$TOOL" = "Bash" ] || ALLOW
[ -n "$CMD" ] || ALLOW

# FAST PATH. A command that names none of the guarded binaries and none of the
# destructive filesystem verbs cannot be one of the six families, and that is
# most of what a build runs. It reads a copy with quotes, backslashes and joined
# lines removed, because `"gh"` and `g\h` are gh. A `$`, a backtick, a glob or a
# brace can also make a guarded name, so those go to the parser. `rm` is matched
# as a WORD (`rm ` or at end) so `npm run format` stays on the fast path; `>` is
# here because pure truncation is family 6.
# Family 7 adds the suite words, on the review lane on a live box only
# (`git` and `gh` are already on the slow path).
FLAT="${CMD//$'\\\n'/}"; FLAT="${FLAT//[\"\'\\]/}"; FLAT="${FLAT//[$'\n\r\t']/ }"
_SUITE_WORD=0
if [ "$LIVE_REVIEW" = 1 ]; then
  case "$FLAT" in *tests/*|*test-impact-gate*|*fast-lints*) _SUITE_WORD=1 ;; esac
fi
if [ "$_SUITE_WORD" = 0 ]; then
  case "$FLAT" in
    *gh*|*git*|*prisma*|*psql*|*mysql*|*mariadb*|*mongo*|*vercel*|*vc*|*merge-*) ;;
    *rm[!A-Za-z0-9_-]*|*rm|*find\ *|*truncate*|*shred*|*rsync*|*">"*) ;;
    *[\$\`*?{[]*) ;;
    *wrangler*) [ "$DG" = 1 ] || ALLOW ;;   # family 8 only (BH-9912)
    *) ALLOW ;;
  esac
fi
# On a lane where only family 6 applies, a command naming a families-1-5 binary
# but no filesystem verb has nothing left to judge. `git` still goes through,
# because `git clean` and `git worktree remove` are family 6.
if [ "$FULL" = 0 ] && [ "$LIVE_REVIEW" = 0 ]; then
  case "$FLAT" in
    *rm[!A-Za-z0-9_-]*|*rm|*find\ *|*truncate*|*shred*|*rsync*|*">"*|*git*) ;;
    *[\$\`*?{[]*) ;;
    *) ALLOW ;;
  esac
fi

# --- the text for a person --------------------------------------------------
# One line, single-spaced, for the log rows and the refusal. No rule reads it,
# except _assigned_in_cmd, and it leaves this process only as $SHOWN, which is
# redacted (F271). A joined line is one line: `--token \` and its value stay next
# to each other for the redaction. rtk is dropped because the fleet-wide rtk PreToolUse
# hook rewrites `git push` into `rtk git push`.
NORM=$(printf '%s' "${CMD//$'\\\n'/ }" | tr '\n\t\r' '   ' | tr -s ' ')
NORM=$(printf '%s' "$NORM" | sed -E 's/(^|[;&|(] *)rtk +(proxy +)?/\1/g')

RULE=""; WHY=""; PUSH_BR=""

# --- the commands in the text (BH-11952) --------------------------------------
# bin/lib/shell-words.py reads the raw text and prints one record per simple
# command: quotes removed, wrappers and shells taken off, heredoc bodies given to
# the command that reads them. Every family below judges those records:
#   W[] / WF[]   the words, W[0] is the command word as written, and per word the
#                flags g (glob), b (brace range), v (unresolved expansion)
#   CW / CWF     the command name (no directory, scope or @version) and its flags
#   ENVV[]       NAME=value assignments in front of the command
#   RO/RT/RF[]   redirect operator, target, target flags
#   FED          1 when a heredoc or a here-string feeds the command
# Row lib.iron-law-guard.iron_law_parse_timeout_s (catalog/lanes.d/
# _lib.iron-law-guard.json), fallback 5, capped at 10 for the 30 s hook budget.
PARSE_S="${IRON_LAW_PARSE_TIMEOUT_S:-5}"
case "$PARSE_S" in [1-9]|10) ;; *) PARSE_S=5 ;; esac
# Rows iron_law_child_deadline_s (fallback 22) and iron_law_grep_timeout_s
# (fallback 2) of the same lib. A value out of range is the fallback.
CHILD_END_S="${IRON_LAW_CHILD_DEADLINE_S:-22}"
case "$CHILD_END_S" in 1[0-9]|2[0-2]) ;; *) CHILD_END_S=22 ;; esac
GREP_S="${IRON_LAW_GREP_TIMEOUT_S:-2}"
case "$GREP_S" in 1|2) ;; *) GREP_S=2 ;; esac
# Rows iron_law_alias_max_depth (fallback 4) and iron_law_git_read_timeout_s
# (fallback 5): aliases that run aliases, and one git read (an alias, the branch).
ALIAS_MAX="${IRON_LAW_ALIAS_MAX_DEPTH:-4}"
case "$ALIAS_MAX" in [1-9]|10) ;; *) ALIAS_MAX=4 ;; esac
READ_S="${IRON_LAW_GIT_READ_TIMEOUT_S:-5}"
case "$READ_S" in [1-5]) ;; *) READ_S=5 ;; esac
PARSER=""
for _c in "$(dirname "$0")/lib/shell-words.py" "$HARNESS/bin/lib/shell-words.py"; do
  [ -r "$_c" ] && { PARSER="$_c"; break; }
done
# The seconds a child of a rule may take: <max>, or what is left until second $CHILD_END_S
# if that is less, so that the 6 s hold read still ends under the 30 s budget. A
# text can hold many git aliases, and each one costs a read and a parse. rc 1 =
# no time is left, which the caller must judge as "cannot read".
_bound() { # _bound <max> -> $BOUND
  BOUND=$((CHILD_END_S - SECONDS))
  [ "$BOUND" -gt "$1" ] && BOUND="$1"
  [ "$BOUND" -gt 0 ]
}
BOUND=0
REC=(); PRC=127
_parse() { # _parse <text> <seconds> -> REC[], PRC
  REC=(); PRC=127
  [ -n "$PARSER" ] || return 0
  mapfile -d '' -t REC < <(timeout "$2" python3 -I -S "$PARSER" --nul <<<"$1" 2>/dev/null; printf 'rc=%s\0' "$?")
  PRC="${REC[-1]#rc=}"; unset 'REC[-1]'
}
_parse "$CMD" "$PARSE_S"

# Does <text> name a guarded verb? For a text nobody could parse, so it reads
# lines and not words, and a match is a refusal. With `call` it reads the text of
# a python/node/perl/ruby program, where the words of one call sit next to each
# other. A grep that fails counts as a match.
# _hides_verb <text>: a text that does not parse can hide the verb from the names
# above (`X=gh; $X pr merge 5`, `g[h] pr merge 5`, `gh pr $X`). A word that holds an
# expansion or a glob is hidden (h). Refused: h as the command word, h in front of
# the words of a guarded command, and h where a guarded tool takes its subcommand.
_hides_verb() {
  local t n='[^;|&]*' s='[[:space:]]+' e='($|[^[:alnum:]_-])' pat rc
  local x='[^[:space:];|&=]*[$`][^[:space:];|&]*' h='([^[:space:];|&]*[$`]|[[:alnum:]_./-]+[*?[{]|[*?[{][^[:space:];|&]*[[:alnum:]])[^[:space:];|&]*'
  local o='([[:space:]]+-[^[:space:]]+)*[[:space:]]+' asg='([[:alpha:]_][[:alnum:]_]*=[^[:space:]]*[[:space:]]+)*'
  t="${1//$'\\\n'/}"; t="${t//[\"\'\\]/}"
  pat="$h$s($n$s)?(-[[:alpha:]]*[rRf][[:alpha:]]*$s|--delete|-delete|clean$s-|worktree$s)"
  if [ "$FULL" = 1 ]; then
    pat="$pat|$h$s($n$s)?(pr$s($n$s)?merge|push|send-pack|db$s(push|execute)|migrate$s(deploy|dev|reset|resolve)|deploy|promote|rollback|redeploy|--prod|--prebuilt)$e"
    pat="$pat|$h$s($n$s)?api$s$n(/merges?|mergePullRequest|enqueuePullRequest|enablePullRequestAutoMerge)$e"
    pat="$pat|gh$o((pr|api)$o)?$x|git$o$x|prisma$o((db|migrate)$o)?$x|(vercel|vc)$o$x"
  fi
  LC_ALL=C timeout "$GREP_S" grep -qaiE "(^|[^[:alnum:]_-])($pat)|(^|[;|&({]|(^|[^[:alnum:]_-])(then|do|else|if|while|until|!|sudo|exec|eval|env|command|nohup|time)$s)[[:space:]]*$asg$x" <<<"$t"; rc=$?
  [ "$rc" != 1 ]
}

_names_verb() { # _names_verb <text> [call]
  local t="$1" n='[^;|&]*' e='($|[^[:alnum:]_-])' s='[[:space:]]+' pat="" rc
  local o='([[:space:]]+-[^[:space:]]+([[:space:]]+[^-[:space:]][^[:space:]]*)?)*[[:space:]]+'
  if [ "${2:-}" = call ]; then
    t="${t//[\"\'\`,]/ }"; t="${t//$'\n'/ }"
    [ "$FULL" = 1 ] || return 1
    pat="gh${o}pr${o}merge$e|gh${o}api${s}[^;]*(/merges?|mergePullRequest|mergeBranch|enablePullRequestAutoMerge|enqueuePullRequest)$e"
    pat="$pat|git${o}(push|send-pack|subtree${o}push)$e|merge-(sweep|queue)\.sh"
    pat="$pat|prisma${o}(db$s(push|execute)|migrate$s(deploy|dev|reset|resolve))$e"
    pat="$pat|(vercel|vc)$s([^[:space:]]+$s)?(deploy|promote|rollback|redeploy|--prod|--prebuilt)$e"
    pat="$pat|(psql|mysql|mariadb|mongosh|mongo)$s([^[:space:]]+$s)*(insert|update|delete|drop|alter|truncate|create|grant|revoke)$e"
  else
    t="${t//$'\\\n'/}"; t="${t//[\"\'\\]/}"
    pat="(rm|shred|truncate)$s|find$s$n-(delete|exec)|rsync$s$n--delete|git$s$n(clean|worktree)$e"
    [ "$FULL" = 1 ] && pat="$pat|gh$s$n(merge|merges|mergePullRequest|enablePullRequestAutoMerge)$e|git$s$n(push|send-pack|alias\\.|--config-env)|prisma$s$n(db|migrate)$e|(psql|mysql|mariadb|mongosh|mongo)$s|(vercel|vc)($s$n(deploy|promote|rollback|redeploy|alias|--prod|--prebuilt)$e|[[:space:]]*(\$|[;&|]))|merge-(sweep|queue)\.sh"
    [ "$LIVE_REVIEW" = 1 ] && pat="$pat|(git|gh)$s$n(checkout|switch|reset|pull|merge|rebase|restore|cherry-pick|am|stash)$e|tests/[^[:space:]]*\.sh|test-impact-gate|fast-lints"
  fi
  LC_ALL=C timeout "$GREP_S" grep -qaiE "(^|[^[:alnum:]_-])($pat)" <<<"$t"; rc=$?
  [ "$rc" != 1 ]
}

deny() { RULE="$1"; WHY="$2"; }

# --- family 6: destructive filesystem verbs ---------------------------------
# WHAT IS PROTECTED: the harness's own state on this box, plus the checkouts and
# the key material. These are box-layout facts derived from $HARNESS, not tunable
# policy — losing any of them costs a rebuild of the box, and none of them is
# something a session has a reason to delete.
# Both spellings of the harness dirs: $HARNESS is /root/harness on a real box and
# a scratch tree under TMPDIR in the suites, and neither one stops being state.
PROTECTED=(/root/orchestrator /root/repos /root/harness-checkout /etc/harness /root/.ssh)
for _d in env state logs builds flags locks; do
  PROTECTED+=("$HARNESS/$_d" "/root/harness/$_d")
done
# WHAT IS EXPLICITLY THE LANE'S OWN. A build legitimately blows away its own
# node_modules, its own worktree and its own scratch space, and $HARNESS/builds
# being protected must not stop it from cleaning the build dir it owns. Filled
# lazily: the printenv reads and the glob only happen once a destructive verb is
# actually being judged.
ALLOWED=(/tmp "${TMPDIR:-/tmp}")
_ROOTS_READY=0
_init_roots() {
  [ "$_ROOTS_READY" = 1 ] && return 0
  _ROOTS_READY=1
  local v d
  for v in WT BUILD_DIR HARNESS_LANE_WT HARNESS_LANE_BUILD_DIR; do
    d=$(printenv "$v" 2>/dev/null) || d=""
    [ -n "$d" ] && ALLOWED+=("$d")
  done
  local proj="${HARNESS_LANE_PROJECT:-}" tick="${HARNESS_TICKET:-}" off=0
  if [ -n "$proj" ] && [ -n "$tick" ]; then
    shopt -q nullglob || off=1
    shopt -s nullglob
    for d in "$HARNESS/builds/$proj-$tick"-*; do ALLOWED+=("$d"); done
    [ "$off" = 1 ] && shopt -u nullglob
  fi
  return 0
}

# Is <path> equal to <root> or inside it? Reports the root's length in $_UL (a
# global, not stdout: this runs once per root per target and a fork each would
# cost more than the whole rest of the classifier). The caller picks the MOST
# SPECIFIC root, which is what lets $HARNESS/builds be protected while the lane's
# own build dir under it is allowed, and $HARNESS itself sit under /tmp on a test
# box. Longest root wins; an allow-list root wins a tie.
_UL=0
_under() { # _under <path> <root>
  local pth="$1" root="$2"
  [ -n "$root" ] || return 1
  [ "$root" = / ] || root="${root%/}"
  # `/` is its own prefix and stripping its slash would leave nothing to match.
  # Without this the ancestor test in check_fs_targets answers "no" for `rm -rf /`.
  if [ "$root" = / ]; then
    case "$pth" in /*) _UL=1; return 0 ;; *) return 1 ;; esac
  fi
  [ "$pth" = "$root" ] || [ "${pth#"$root"/}" != "$pth" ] || return 1
  _UL=${#root}
  return 0
}

# Was NAME assigned somewhere in this same command line? `X=/tmp/a; rm -rf $X/b`
# is a set variable as far as the agent is concerned, even though this hook's own
# environment has never heard of it. Treated as unresolvable (allowed), never as
# empty.
_assigned_in_cmd() { # _assigned_in_cmd <name>
  local n="$1"
  case "$NORM" in "$n="*) return 0 ;; esac
  case " $NORM " in
    *" $n="*|*";$n="*|*"export $n="*|*"export $n "*|*"local $n="*|*"local $n "*|\
    *"read $n "*|*"read -r $n "*|*" $n in "*) return 0 ;;
  esac
  return 1
}

# Resolve one target word to an absolute path. <flags> are the parser's: without
# a `v` every `$` in the word is a plain character.
#   rc 0 + path on stdout — resolved
#   rc 1                  — unresolvable, and unresolvable means ALLOW: a
#                           computed path is not something this matcher gets to
#                           guess about
#   rc 2                  — the word contains an UNSET/EMPTY variable, which is
#                           its own refusal: `rm -rf "$X/env"` with X unset is
#                           `rm -rf /env`
#   rc 3                  — a `..` after a glob or a brace: it can leave the
#                           directory that the pattern is in
# Variables are read from this hook's own process environment with printenv,
# never ${!name} — the hook must not evaluate a name the agent chose. Every
# ${NAME<operator>...} form is unresolvable on purpose (A8): the value cannot be
# known, and a guessed placeholder could fabricate a refusal.
resolve_target() { # resolve_target <word> <segcwd> [flags]
  local w="$1" segcwd="$2" out="" rest name val chunk inner body empty=0 norm
  [ -n "$w" ] || return 1
  case "$w" in '~'*) out="${HOME:-/root}"; w="${w#\~}" ;; esac
  case "${3:-}" in
    *v*) case "$w" in *'$('*|*'`'*|*'<('*|*'>('*) return 1 ;; esac ;;
    *) out="$out$w"; w="" ;;
  esac
  rest="$w"
  while [ -n "$rest" ]; do
    case "$rest" in
      '$'*)
        rest="${rest#\$}"
        case "$rest" in
          '{'*)
            body="${rest#\{}"
            case "$body" in *'}'*) ;; *) return 1 ;; esac
            inner="${body%%\}*}"; rest="${body#*\}}"
            # Only a bare ${NAME} resolves. Anything else — an operator form, a
            # positional, $@/$*/$#/$?/$! — carries a non-word character here.
            case "$inner" in ''|[0-9]*|*[!A-Za-z0-9_]*) return 1 ;; esac
            name="$inner" ;;
          [A-Za-z_]*)
            name="${rest%%[!A-Za-z0-9_]*}"
            rest="${rest#"$name"}" ;;
          *) return 1 ;;
        esac
        val=$(printenv "$name" 2>/dev/null) || val=""
        if [ -n "$val" ]; then out="$out$val"
        elif _assigned_in_cmd "$name"; then return 1
        else empty=1
        fi ;;
      *)
        chunk="${rest%%\$*}"
        [ -n "$chunk" ] || return 1
        out="$out$chunk"
        rest="${rest#"$chunk"}" ;;
    esac
  done
  [ "$empty" = 0 ] || return 2
  case "$out" in
    /*) ;;
    *) [ -n "$segcwd" ] || return 1
       out="$segcwd/$out" ;;
  esac
  # A PATTERN IS THE DIRECTORY IT EXPANDS IN. The shell expands `rm -rf
  # /root/harness/*/` before rm runs; this hook only ever sees the unexpanded
  # word. So the path is cut at its first component with a glob or a brace range,
  # and the parent is judged: what the pattern can match is below it. A `..`
  # after the cut would leave that parent. Without a flag the pattern was quoted,
  # or it is a path that `xargs` read: then the `..` is judged as plain text.
  rest="$out"; norm=""
  while [ -n "$rest" ]; do
    chunk="${rest%%/*}"
    case "$chunk" in
      *'*'*|*'?'*|*'['*) ;;
      *'{'*) case "${3:-}" in *b*|*v*) ;; *) chunk="" ;; esac ;;
      *) chunk="" ;;
    esac
    if [ -n "$chunk" ]; then
      case "/$rest/" in
        */../*) [ -z "${3:-}" ] || return 3 ;;
        *) out="${norm:-/}" ;;
      esac
      break
    fi
    case "$rest" in */*) norm="$norm${rest%%/*}/"; rest="${rest#*/}" ;; *) break ;; esac
  done
  # -m -s: lexical only. The target may not exist yet, and a symlink this box
  # happens to have is not what the command text says. If realpath is missing the
  # joined path is judged as is (named in the honest-limits list above).
  norm=$(realpath -m -s -- "$out" 2>/dev/null) || norm=""
  [ -n "$norm" ] || norm="$out"
  norm="${norm%/}"; [ -n "$norm" ] || norm=/
  printf '%s' "$norm"
  return 0
}

# Judge the target words in TG[] (their flags in TF[]) for one verb. First deny
# wins.
TG=(); TF=()
check_fs_targets() { # check_fs_targets <verb-label> <segcwd>
  local label="$1" segcwd="$2"
  local k t pth rc r rs root prot allow anc a
  _init_roots
  for k in "${!TG[@]}"; do
    t="${TG[k]}"
    [ -n "$t" ] || continue
    pth=$(resolve_target "$t" "$segcwd" "${TF[k]:-}"); rc=$?
    if [ "$rc" = 2 ]; then
      deny fs-empty-expansion "\`$label\` with an unset or empty \$VARIABLE in its target \`$t\` — an empty expansion turns \`rm -rf \"\$X/env\"\` into \`rm -rf /env\`, so it is refused before it runs, not after"
      return 0
    fi
    if [ "$rc" = 3 ]; then
      deny fs-destroy "\`$label\` pointed at \`$t\` — a \`..\` after a glob or a brace can leave the directory in front of it, so this guard cannot say what it deletes. Write the path without the \`..\`"
      return 0
    fi
    [ "$rc" = 0 ] || continue
    prot=0; allow=0; root=""; anc=0
    # BOTH DIRECTIONS. "Is the target under a protected root" on its own answers
    # no to `rm -rf /root/harness`, because the roots are that directory's
    # CHILDREN — and `/root/harness/{env,bin,logs,builds,...}` gone is precisely
    # the footprint of the #388 wipe this family exists for. A target that a
    # protected root sits under takes that root with it, so it is judged by it,
    # at the ROOT's own length either way: the longest-root rule and the
    # allow-list tiebreak below are unchanged.
    for r in "${PROTECTED[@]}"; do
      rs="${r%/}"; [ -n "$rs" ] || rs="$r"
      if _under "$pth" "$rs"; then a=0
      elif _under "$rs" "$pth"; then a=1
      else continue; fi
      [ "${#rs}" -gt "$prot" ] && { prot="${#rs}"; root="$rs"; anc="$a"; }
    done
    [ "$prot" -gt 0 ] || continue
    for r in "${ALLOWED[@]}"; do
      _under "$pth" "$r" || continue
      [ "$_UL" -gt "$allow" ] && allow="$_UL"
    done
    # The most specific root decides, and the lane's own space wins a tie.
    [ "$allow" -ge "$prot" ] && continue
    if [ "$anc" = 1 ]; then
      deny fs-destroy "\`$label\` pointed at $pth — $root sits under that, and it is the harness's own state on this box and is not a session's to delete"
    else
      deny fs-destroy "\`$label\` pointed at $pth — that is under $root, which is the harness's own state on this box and is not a session's to delete"
    fi
    return 0
  done
  return 0
}

# Every word of W[] from <index> that is neither a flag nor the VALUE of one of
# the flags in the space-separated list goes to TG[]/TF[], honouring `--`. One
# collector for all the verbs: only that list differs between them.
_positionals() { # _positionals "<value-taking flags>" <index>
  local vf=" $1 " k="$2" skip=0 dd=0 t
  for ((; k < ${#W[@]}; k++)); do
    t="${W[k]}"
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    if [ "$dd" = 0 ]; then
      case "$t" in
        --) dd=1; continue ;;
        -*) case "$vf" in *" $t "*) skip=1 ;; esac; continue ;;
      esac
    fi
    TG+=("$t"); TF+=("${WF[k]:-}")
  done
}

# Is there a word that matches <pattern> after the command word?
_has_word() { # _has_word <glob-pattern>
  local t
  for t in "${W[@]:1}"; do
    # shellcheck disable=SC2053  # the right side is a pattern on purpose
    [[ "$t" == $1 ]] && return 0
  done
  return 1
}
# Are <a> and <b> two words next to each other after the command word?
_has_pair() { # _has_pair <a> <b>
  local k
  for ((k = 1; k + 1 < ${#W[@]}; k++)); do
    [ "${W[k]}" = "$1" ] && [ "${W[k+1]}" = "$2" ] && return 0
  done
  return 1
}

# The git call in W[]: the subcommand in GSUB and its index in GI, the index of
# the last `-C` value in GC (0 = none), the last --git-dir in GDIR, and in GCFG
# the option that sets configuration nobody can check: `alias` for `-c alias.*`
# or --config-env, `unread` for an include or a `-c` value with an expansion.
# Git's global options with a value are stepped over, so `git log --grep push` is
# not a push.
GSUB=""; GI=1; GC=0; GDIR=""; GCFG=""
_git_sub() {
  local t
  GSUB=""; GI=1; GC=0; GDIR=""; GCFG=""
  while [ "$GI" -lt "${#W[@]}" ]; do
    t="${W[GI]}"
    case "$t" in
      -C) GC=$((GI+1)); GI=$((GI+2)) ;;
      -c*)
        [ "$t" = -c ] && { GI=$((GI+1)); t="-c${W[GI]:-}"; }
        case "${t,,}" in
          -calias.*) GCFG=alias ;;
          -cinclude*) [ -n "$GCFG" ] || GCFG=unread ;;
          *) case "${WF[GI]:-}" in *v*) [ -n "$GCFG" ] || GCFG=unread ;; esac ;;
        esac
        GI=$((GI+1)) ;;
      --config-env) GCFG=alias; GI=$((GI+2)) ;;
      --config-env=*) GCFG=alias; GI=$((GI+1)) ;;
      --git-dir) GDIR="${W[GI+1]:-}"; GI=$((GI+2)) ;;
      --git-dir=*) GDIR="${t#*=}"; GI=$((GI+1)) ;;
      --work-tree|--namespace|--exec-path|--super-prefix|--attr-source|--shallow-file) GI=$((GI+2)) ;;
      -*) GI=$((GI+1)) ;;
      *)
        # `git $OPTS push`: an expansion can be options, so the next word counts.
        case "${WF[GI]:-}" in *v*)
          case "${W[GI+1]:-}" in push|send-pack|subtree|config) GI=$((GI+1)); t="${W[GI]}" ;; esac ;;
        esac
        for GSUB in push send-pack; do _is "$GI" "$GSUB" && return 0; done
        GSUB="$t"; return 0 ;;
    esac
  done
}
# Can the word W[<index>] be <literal>? Yes when it is that word, a glob that
# matches it, or an expansion whose text holds it.
_is() { # _is <index> <literal>
  local t="${W[$1]:-}"
  [ "$t" = "$2" ] && return 0
  case "${WF[$1]:-}" in
    *v*) [[ "${t,,}" == *"$2"* ]] ;;
    *g*)
      # shellcheck disable=SC2053  # the right side is the glob the shell expands
      [[ "$2" == $t ]] ;;
    *) return 1 ;;
  esac
}
# The directory that git call runs in: rc and stdout of resolve_target.
_git_dir() {
  if [ "$GC" = 0 ]; then printf '%s' "$SEGCWD"; return 0; fi
  resolve_target "${W[GC]:-}" "$SEGCWD" "${WF[GC]:-}"
}

# Does the find call in W[] run a command that deletes, or a shell, which can?
# The command goes to $_FR. `bash -n` reads its script and runs nothing.
_FR=""
_find_runs() {
  local k t=""
  for ((k = 1; k < ${#W[@]}; k++)); do
    case "${W[k]}" in -exec|-execdir|-ok|-okdir) ;; *) continue ;; esac
    for ((k++; k < ${#W[@]}; k++)); do      # step over `sudo -n`, `env A=b`, `nice 5`
      t="${W[k]##*/}"
      case "$t" in sudo|doas|env|nice|ionice|nohup|time|timeout|command|xargs|-*|[0-9]*|*=*) ;; *) break ;; esac
    done
    case "$t" in
      rm|rmdir|shred|unlink|truncate|mv) _FR="$t"; return 0 ;;
      bash|sh|dash|zsh|ksh) [ "${W[k+1]:-}" = -n ] || { _FR="$t"; return 0; } ;;
    esac
  done
  return 1
}

# Per-verb target extraction, for the command in W[]. Anything that is not a
# target (a flag, a flag's value, a remote rsync spec) is stepped over.
fs_family() {
  local i n="${#W[@]}" gdir="" grc=0 label="$CW" segcwd="$SEGCWD" t
  TG=(); TF=()
  case "$CW" in
    rm) # any rm, flags or not (A1): one protected FILE is still gone
      _positionals "" 1 ;;

    find) # only a find that DELETES; `find … -name '*.log'` is a read
      if _has_word -delete; then label="find -delete"
      elif _find_runs; then label="find -exec $_FR"
      else return 0; fi
      # Targets are the leading paths, before the first predicate.
      i=1
      while [ "$i" -lt "$n" ]; do
        case "${W[i]}" in
          -H|-L|-P|-O*) i=$((i+1)); continue ;;
          -D) i=$((i+2)); continue ;;
          -*|'('|'!') break ;;
          *) TG+=("${W[i]}"); TF+=("${WF[i]:-}"); i=$((i+1)) ;;
        esac
      done
      [ "${#TG[@]}" -gt 0 ] || { TG=("."); TF=(""); } ;;

    git)
      _git_sub
      case "$GSUB" in
        clean) # deletes in the repo it runs in: the -C dir, else the segment's
               # cwd. Pathspecs narrow it, so they count too — and they are
               # relative to THAT repo, not to the caller's cwd. Resolving them
               # against the cwd refuses `git -C $WT clean -fd dist` run from a
               # protected directory over a path the command never touches.
          label="git clean"
          _positionals "-e --exclude" "$((GI+1))"
          gdir=$(_git_dir); grc=$?
          case "$grc" in
            0) TG+=("$gdir"); TF+=(""); segcwd="$gdir" ;;
            # An unresolvable -C dir makes its pathspecs unresolvable too; an
            # empty expansion in it is still caught, on the word as written.
            *) TG+=("${W[GC]:-}"); TF+=("${WF[GC]:-}"); segcwd="" ;;
          esac ;;
        worktree) # the REMOVED path counts, never the -C dir (A11: prune too)
          case "${W[GI+1]:-}" in remove|prune) ;; *) return 0 ;; esac
          label="git worktree ${W[GI+1]}"
          _positionals "" "$((GI+2))" ;;
        *) return 0 ;;
      esac ;;

    rsync) # --delete* makes rsync a deleting verb on its destination; the source
           # is only read, but both are judged. A remote spec is not ours.
      _has_word '--delete*' || return 0
      label="rsync --delete"
      _positionals "-e --rsh -f --filter --exclude --include --exclude-from --include-from --files-from --log-file --temp-dir -T" 1
      for i in "${!TG[@]}"; do
        case "${TG[i]}" in *:*) TG[i]="" ;; esac
      done ;;

    truncate) _positionals "-s -r --size --reference" 1 ;;
    shred)    _positionals "-n -s --iterations --size" 1 ;;

    ''|:|true|cat)
      # A PURE TRUNCATION through a redirect, and nothing else: `: > f`,
      # `true > f`, `cat /dev/null > f`, a bare `> f`. `>>` is an append, `>&2`
      # is a descriptor dup, and `cmd > f` is a write whose CONTENT is the point
      # — the triage prompt's own `run-build.sh … > logs/<p>.<k>-build.out` and
      # `… > state/<p>.json` idioms are exactly that, so none of those is family 6.
      if [ "$CW" = cat ]; then
        [ "$n" -gt 1 ] || return 0
        for t in "${W[@]:1}"; do [ "$t" = /dev/null ] || return 0; done
      fi
      label="truncating redirect"
      for i in "${!RO[@]}"; do
        case "${RO[i]##*[0-9\}]}" in
          '>'|'>|'|'&>') ;;
          '>&') case "${RT[i]}" in -|[0-9]*) continue ;; esac ;;
          *) continue ;;
        esac
        TG+=("${RT[i]}"); TF+=("${RF[i]:-}")
      done ;;
    *) return 0 ;;
  esac
  check_fs_targets "$label" "$segcwd"
  return 0
}

# --- family 7: the review lane on a live harness box (BH-8103) -------------
# On 2026-10-23 00:18Z the merge conductor's re-review agent ran `git checkout
# -q pr8069` in the hub's deploy checkout and then ran a test suite there as
# root. A review on a live box is static: it reads the diff and the files. Two
# rules, judged only when LIVE_REVIEW=1:
#   review-checkout  a git verb that moves HEAD or the work tree (or `gh pr
#                    checkout`) in a shared checkout, or in a dir this guard
#                    cannot resolve. A lane's own clone or worktree elsewhere,
#                    and every read-only git verb, stay allowed.
#   review-suite     a run of a shell suite (any `tests/**/*.sh`,
#                    bin/test-impact-gate.sh, bin/fast-lints.sh), directly, through
#                    bash/sh, or as the body of a `for` over suite paths.
#                    `bash -n` (syntax only) is allowed.
# HONEST LIMITS: `while read` loops, `source`, and a suite reached through a
# script an earlier call wrote all get through. On a codex/gemini/grok lane the
# PATH shims send only the shimmed binaries (`git`, `gh`) here, so review-suite
# is a PreToolUse (claude) rule there.
#
# The shared roots: the deploy checkout, the harness, the repo checkouts and
# the orchestrator, each also through `readlink -f` (/root/harness is a symlink
# to /data/harness on the boxes). Filled lazily, once.
SHARED=()
_SHARED_READY=0
_init_shared() {
  [ "$_SHARED_READY" = 1 ] && return 0
  _SHARED_READY=1
  local r l
  for r in "$ILG_CHECKOUT" "$HARNESS" /root/harness /root/repos /root/orchestrator; do
    [ -n "$r" ] || continue
    [ "$r" = / ] || r="${r%/}"
    SHARED+=("$r")
    l=$(timeout 5 readlink -f -- "$r" 2>/dev/null) || l=""
    [ -n "$l" ] && [ "$l" != "$r" ] && SHARED+=("$l")
  done
  return 0
}

# Is <dir> a shared checkout? rc 0 + the root in $_SC_ROOT. A lane's own tree
# (HARNESS_LANE_WT, WT, BUILD_DIR, HARNESS_LANE_BUILD_DIR) wins only when it is
# STRICTLY inside the shared root: agent-call.sh sets HARNESS_LANE_WT to its own
# cwd, and a call started in the deploy checkout does not make it the lane's.
_SC_ROOT=""
_in_shared() { # _in_shared <dir>
  local d="$1" p r v w best=0 own=0
  local -a cands=("$d")
  _init_shared
  p=$(timeout 5 readlink -f -- "$d" 2>/dev/null) || p=""
  [ -n "$p" ] && [ "$p" != "$d" ] && cands+=("$p")
  for p in "${cands[@]}"; do
    for r in "${SHARED[@]}"; do
      _under "$p" "$r" || continue
      [ "$_UL" -gt "$best" ] && { best="$_UL"; _SC_ROOT="$r"; }
    done
    for v in HARNESS_LANE_WT WT BUILD_DIR HARNESS_LANE_BUILD_DIR; do
      w=$(printenv "$v" 2>/dev/null) || continue
      [ -n "$w" ] || continue
      _under "$p" "$w" && [ "$_UL" -gt "$own" ] && own="$_UL"
    done
  done
  [ "$best" -gt 0 ] && [ "$own" -le "$best" ]
}

# `for <v> in <words>` whose words name suites sets LV to <v>.
_suite_loop() {
  local t
  LV=""
  for t in "${W[@]:3}"; do
    case "$t" in *tests/*.sh*|*test-impact-gate*|*fast-lints*) LV="${W[1]}"; return 0 ;; esac
  done
}

review_family() {
  local sub="" gdir="$SEGCWD"
  # --- review-checkout ---
  case "$CW" in
    git)
      _git_sub
      gdir=$(_git_dir) || gdir=""
      case "$GSUB" in
        checkout|switch|reset|pull|merge|rebase|restore|cherry-pick|am) sub="git $GSUB" ;;
        stash) case "${W[GI+1]:-}" in list|show) ;; *) sub="git stash" ;; esac ;;
      esac ;;
    gh) _has_pair pr checkout && sub="gh pr checkout" ;;
  esac
  if [ -n "$sub" ]; then
    if [ -z "$gdir" ]; then
      deny review-checkout "\`$sub\` in a directory this guard cannot resolve — on a live harness box a review moves no checkout it cannot prove is its own, and a shared checkout must stay where the deploy left it"
    elif _in_shared "$gdir"; then
      deny review-checkout "\`$sub\` in $gdir — that is a shared checkout on a live harness box (under $_SC_ROOT), and a review never moves its HEAD or work tree"
    fi
    return 0
  fi

  # --- review-suite --- the parser has already turned `bash x.sh` into x.sh.
  if [ -n "$LV" ]; then
    case "${W[0]:-}" in
      "\$$LV"|"\${$LV}") deny review-suite "a \`for $LV in\` loop over test suites that runs each one — suites are not run here, on a live harness box"; return 0 ;;
    esac
  fi
  case "${W[0]:-}" in
    tests/*.sh|*/tests/*.sh|*test-impact-gate.sh|*fast-lints.sh)
      deny review-suite "\`${W[0]}\` runs a test suite — suites are not run here, on a live harness box" ;;
  esac
  return 0
}

# --- family 1: a merge ---------------------------------------------------------
# `gh pr merge` behind any flags. -R, --repo and --hostname take a value; gh (its
# cobra parser) also steps over the word after any other flag it meets in front
# of the subcommand, so both readings are judged.
gh_pr_merge() {
  local all k t
  local -a at
  for all in 0 1; do
    at=()
    for ((k = 1; k < ${#W[@]} && ${#at[@]} < 2; k++)); do
      t="${W[k]}"
      case "$t" in
        -R|--repo|--hostname) k=$((k+1)) ;;
        --*=*|--) ;;
        --*|-?) [ "$all" = 1 ] && k=$((k+1)) ;;
        -*) ;;
        *) at+=("$k") ;;
      esac
    done
    [ "${#at[@]}" = 2 ] && _is "${at[0]}" pr && _is "${at[1]}" merge && return 0
  done
  # An alias is judged when it is set: a later call runs it by its own name.
  [ "${W[1]:-}" = alias ] && [[ " ${W[*]:2} " =~ [^[:alnum:]_-]pr[[:space:]]+(.*[[:space:]])?merge[^[:alnum:]_-] ]]
}

# The resources of the GitHub API whose PUT never merges a PR.
API_NOT_PULLS='contents|issues|git|actions|branches|collaborators|environments|labels|topics|hooks|keys|releases|rulesets|pages|check-runs|check-suites|statuses|orgs|user|teams|notifications|subscription|dependabot|codespaces'

# gh_api_merge <stdin text>: a `gh api` call that merges (BH-9912; judged on every
# guarded lane since BH-11952 F63, with no switch).
gh_api_merge() {
  local t m="" path="" pf="" fields=0 any=0 i=1 n="${#W[@]}" at=0 all k
  # The same two readings of the flags in front of the subcommand as gh_pr_merge.
  for all in 0 1; do
    for ((k = 1; k < n; k++)); do
      case "${W[k]}" in
        -R|--repo|--hostname) k=$((k+1)) ;;
        --*=*|--) ;;
        --*|-?) [ "$all" = 1 ] && k=$((k+1)) ;;
        -*) ;;
        *) break ;;
      esac
    done
    [ "$k" -lt "$n" ] && _is "$k" api && { at="$k"; break; }
  done
  [ "$at" -gt 0 ] || return 0
  # gh reads the flags on both sides of `api`.
  while [ "$i" -lt "$n" ]; do
    [ "$i" = "$at" ] && { i=$((i+1)); continue; }
    t="${W[i]}"
    case "$t" in -i?*) t="-${t#-i}" ;; esac           # -iXPUT
    case "$t" in
      -X|--method) m="${W[i+1]:-}"; case "${WF[i+1]:-}" in *v*) any=1 ;; esac; i=$((i+2)); continue ;;
      -X*|--method=*) case "${WF[i]:-}" in *v*) any=1 ;; esac ;;&
      -X*) m="${t#-X}" ;;
      --method=*) m="${t#--method=}" ;;
      -f|-F|--field|--raw-field|--input) fields=1; i=$((i+2)); continue ;;
      -f*|-F*|--field=*|--raw-field=*|--input=*) fields=1 ;;
      -R|--repo|-H|--header|-q|--jq|-t|--template|--hostname|-p|--preview|--cache) i=$((i+2)); continue ;;
      -*) ;;
      *) [ -z "$path" ] && { path="$t"; pf="${WF[i]:-}"; } ;;
    esac
    i=$((i+1))
  done
  # No client sends the fragment. After an expansion a `#` can be a part of it.
  case "${path%%#*}" in *[\$\`]*) ;; *) path="${path%%#*}" ;; esac
  path="${path%%\?*}"; path="${path%/}"
  m="${m^^}"; m="${m#=}"
  # A method nobody can read can be PUT or POST. A path that is one expansion
  # can be the merge path.
  if [ "$any" = 1 ]; then
    if [[ "$path" =~ (^|/)pulls/.+/merge$ ]] || { [[ "$pf" == *v* ]] && [[ "$path" == */merge ]]; }; then m=PUT; else m=POST; fi
  fi
  # An expansion can hold the front of the path (`$PR_URL/merge`) or its end
  # (`repos/o/r/pulls/$T`). An end behind another resource is not a merge.
  if [ "$m" = PUT ] && { [[ "$path" =~ (^|/)pulls/.+/merge$ ]] || { [[ "$pf" == *v* ]] \
       && { [[ "$path" == */merge ]] || { [[ "$path" =~ (\$[A-Za-z0-9_@*#?!-]+|[\}\)\`])$ ]] && [[ ! "$path" =~ (^|/)($API_NOT_PULLS)/ ]]; }; }; }; }; then
    deny dg-api-merge "\`gh api\` PUT $path merges a PR — merging is never an agent's call on this box"
  elif [[ "$path" =~ (^|/)merges$ ]] && { [ "$m" = POST ] || { [ "$fields" = 1 ] && [ -z "$m" ]; }; }; then
    deny dg-api-merge "\`gh api\` POST $path merges one branch into another — moving a branch by merge is the merge lane's, never a build session's"
  elif [[ "$path" =~ (^|/)graphql$ ]]; then   # `/graphql` and the full URL are the same endpoint
    case "${W[*]} $1" in
      *mergePullRequest*|*mergeBranch*|*enablePullRequestAutoMerge*|*enqueuePullRequest*)
        deny dg-api-merge "\`gh api graphql\` with a merge mutation (mergePullRequest / mergeBranch / enablePullRequestAutoMerge / enqueuePullRequest) — merging is never an agent's call on this box" ;;
    esac
  fi
  return 0
}

# --- family 2: a git alias --------------------------------------------------------
# _alias_judge <alias value>: judge what `git <alias> <args>` runs, with the words
# after GI as its arguments. A `!` alias is a shell text. The records of this
# command are in locals of the same names, so the walk comes back to them.
ALIAS_DEPTH=0; GUESS=0   # GUESS=1: the command word is unknown, and judged as git
_alias_judge() {
  local text="$1" args="" dir t
  [ "$ALIAS_DEPTH" -lt "$ALIAS_MAX" ] && _bound "$PARSE_S" || { deny git-alias "a git alias that this guard cannot follow to its end — run the git command itself"; return 0; }
  for t in "${W[@]:GI+1}"; do printf -v t ' %q' "$t"; args="$args$t"; done
  case "$text" in
    '!'*) text="${text#!}$args" ;;
    *) text="git $text$args" ;;
  esac
  dir=$(_git_dir) || dir=""
  local SEGCWD="$dir" LV="" CW="" CWF="" FED="" TEXT="" GSUB="" GI=1 GC=0 GDIR="$GDIR" GCFG="" PRC
  local -a REC=() W=() WF=() ENVV=() RO=() RT=() RF=()
  ALIAS_DEPTH=$((ALIAS_DEPTH+1))
  _parse "$text" "$BOUND"
  if [ "$PRC" = 0 ]; then classify
  else deny git-alias "a git alias whose text this guard cannot parse — run the git command itself"; fi
  ALIAS_DEPTH=$((ALIAS_DEPTH-1))
}
# git_alias: the subcommand in GSUB is not one of git's own, so it can be an alias.
git_alias() {
  local dir="" val rc=1 t
  local -a gd=()
  case "$GCFG" in unread) deny git-alias "\`git $GSUB\` with configuration this guard cannot read, and \`$GSUB\` can be an alias it sets — run the git command itself"; return 0 ;; esac
  for t in "${ENVV[@]}"; do
    case "$t" in GIT_CONFIG*|GIT_DIR=*|HOME=*|XDG_CONFIG_HOME=*)
      deny git-alias "\`git $GSUB\` with ${t%%=*} set in front of it: \`$GSUB\` can be an alias from there — run the git command itself"; return 0 ;;
    esac
  done
  case "$CMD" in *GIT_CONFIG_COUNT*|*GIT_CONFIG_KEY*|*GIT_CONFIG_PARAMETERS*|*GIT_CONFIG_GLOBAL*|*GIT_CONFIG_SYSTEM*)
    deny git-alias "\`git $GSUB\` in a command that sets git configuration in the environment: \`$GSUB\` can be an alias from there — run the git command itself"; return 0 ;;
  esac
  dir=$(_git_dir) || dir=""
  [ -n "$GDIR" ] && gd=(--git-dir "$GDIR")
  if [ -n "$dir" ] && _bound "$READ_S"; then
    # An absolute --git-dir names the repository by itself, so a directory that this
    # user cannot enter does not hide the alias.
    case "$GDIR" in /*) ;; *) gd=(-C "$dir" "${gd[@]}") ;; esac
    val=$(timeout "$BOUND" git "${gd[@]}" config --get "alias.$GSUB" 2>/dev/null); rc=$?
  else rc=2; fi
  case "$rc" in
    0) _alias_judge "$val" ;;
    1) ;;                                          # no such alias: git runs nothing
    *) deny git-alias "\`git $GSUB\` is not a git command, and this guard cannot read whether it is an alias there — run the git command itself, from a directory given as a plain path" ;;
  esac
}

# --- family 8 helpers (BH-9912, knob-gated) ---------------------------------
# dg_d1: deny dg-d1-remote on a remote D1 write, for the wrangler call in W[]. A
# write keyword must start a word, so `last_update` is not `update`.
dg_d1() {
  local kind="" writes=0
  [ "${W[1]:-}" = d1 ] || return 0
  case "${W[2]:-}" in
    execute) kind=execute ;;
    migrations) [ "${W[3]:-}" = apply ] && kind="migrations apply" ;;
  esac
  [ -n "$kind" ] || return 0
  _has_word --remote || _has_word '--remote=*' || return 0
  if [ "$kind" != execute ] || _has_word --file || _has_word '--file=*'; then
    writes=1
  else
    shopt -s nocasematch
    [[ "${W[*]}" =~ (^|[^[:alnum:]_])(insert|update|delete|drop|alter|truncate|create|replace)[[:space:]] ]] && writes=1
    shopt -u nocasematch
  fi
  [ "$writes" = 1 ] && deny dg-d1-remote "\`wrangler d1 $kind --remote\` writing a --remote D1 database — the only prod writes this box makes are through an app's own API or the deploy's schema apply"
  return 0
}

# --- the walk over the records ------------------------------------------------
SEGCWD="$CWD"; LV=""
CW=""; CWF=""; W=(); WF=(); ENVV=(); RO=(); RT=(); RF=(); FED=""; TEXT=""

# Every name a rule below judges, for a command word that is a glob.
GUARDED_TOOLS="gh git prisma psql mysql mariadb mongosh mongo vercel vc wrangler merge-sweep.sh merge-queue.sh rm find rsync truncate shred"

classify() { # reads REC[], sets RULE/WHY on the first match
  local i=0 k m kind total="${#REC[@]}"
  local -a cwds=()
  while [ "$i" -lt "$total" ]; do
    kind="${REC[i]}"; CW="${REC[i+1]}"; CWF="${REC[i+2]}"; m="${REC[i+3]}"; i=$((i+4))
    W=(); WF=(); ENVV=(); RO=(); RT=(); RF=()
    for ((k = 0; k < m; k++)); do W+=("${REC[i]}"); WF+=("${REC[i+1]}"); i=$((i+2)); done
    m="${REC[i]}"; i=$((i+1))
    for ((k = 0; k < m; k++)); do ENVV+=("${REC[i]}"); i=$((i+1)); done
    m="${REC[i]}"; i=$((i+1))
    for ((k = 0; k < m; k++)); do RO+=("${REC[i]}"); RT+=("${REC[i+1]}"); RF+=("${REC[i+2]}"); i=$((i+3)); done
    FED="${REC[i]}"; TEXT="${REC[i+1]}"; i=$((i+2))
    case "$kind" in
      enter) cwds+=("$SEGCWD") ;;             # a subshell: its cd ends with it
      leave) [ "${#cwds[@]}" -gt 0 ] && { SEGCWD="${cwds[-1]}"; unset 'cwds[-1]'; } ;;
      for) [ "$LIVE_REVIEW" = 1 ] && _suite_loop ;;
      unparsed)
        { _names_verb "$TEXT" || _hides_verb "$TEXT"; } \
          && deny unparsed "a shell text inside this command cannot be parsed and it names or can hide a guarded verb. Fix its quoting, or say in your output what you needed" ;;
      interp) judge_interp "$TEXT" ;;
      cmd) judge_word ;;
    esac
    [ -n "$RULE" ] && return 0
  done
  return 0
}

# A python/node/perl/ruby/awk program is not shell. It is refused only when it
# starts a process AND holds the words of a guarded command: a script that edits
# a file which mentions a merge is neither.
judge_interp() { # judge_interp <program text>
  local text="$1" start='subprocess|os\.(system|exec|popen|spawn|posix_spawn)|child_process|popen|(exec|spawn|system)[A-Za-z]*[[:space:]]*\(' t
  local -a w=(); local found rc
  case "$CW" in perl*|ruby*) start="$start"'|`|%x|qx|(system|exec)[[:space:]]' ;; esac
  # Only rc 1 is "no match": a search that ran out of time found nothing out.
  LC_ALL=C timeout "$GREP_S" grep -qaE "$start" <<<"$text" || { [ $? = 1 ] && return 0; }
  if _names_verb "$text" call; then
    deny interp-call "a \`$CW\` program that starts a process with a guarded command in it — the rule for that command is the same inside an interpreter"
    return 0
  fi
  # Every word after the verb is a target, up to a separator, a bracket or an `=`
  # (the next statement of a program whose newlines are spaces here).
  t="${text//[\"\'\`,]/ }"
  TG=(); TF=()                                 # no flags: a glob in it cuts the path
  found=$(LC_ALL=C timeout "$GREP_S" grep -aoE '(^|[^[:alnum:]_-])(rm|shred|truncate)[[:space:]][^;|&()]*' <<<"${t//$'\n'/ }"); rc=$?
  if [ "$rc" -gt 1 ]; then
    deny interp-call "the files that this \`$CW\` program removes could not be read in time. Run the removal as a plain command"
    return 0
  fi
  while read -r -a w; do
    for t in "${w[@]:1}"; do
      case "$t" in =|==|:=) break ;; -*|']'|'}') ;; *) TG+=("${t%]}") ;; esac
    done
  done < <(sed -E 's/^[^[:alnum:]]*//' <<<"$found")
  [ "${#TG[@]}" -gt 0 ] && check_fs_targets "$CW: rm" ""
  return 0
}

# One simple command. A command word that is not a plain name is judged as each
# guarded tool that it can be.
judge_word() {
  local t k cw="$CW" had=0
  case "$CWF" in
    *v*|*b*) # nothing here knows the value: refuse on the verbs that follow it
      if [ "$LIVE_REVIEW" = 1 ]; then review_family; [ -n "$RULE" ] && return 0; fi
      GUESS=1
      for t in gh git; do CW="$t"; judge; [ -n "$RULE" ] && { GUESS=0; return 0; }; done
      GUESS=0
      for t in push execute seed; do _has_pair db "$t" && { CW=prisma; judge; }; done
      for t in deploy dev reset resolve; do _has_pair migrate "$t" && { CW=prisma; judge; }; done
      [ -n "$RULE" ] && return 0
      { _has_word -delete || _find_runs; } && { CW=find; judge; }
      [ -z "$RULE" ] && _has_word '--delete*' && { CW=rsync; judge; }
      [[ "${W[1]:-}" =~ ^-[rRf]+$ ]] && [ -z "$RULE" ] && { CW=rm; judge; }
      case "${W[1]:-}" in deploy|promote|rollback|redeploy|--prod|--prebuilt) [ -z "$RULE" ] && { CW=vercel; judge; } ;; esac
      for ((k = 1; k < ${#W[@]}; k++)); do
        case "${W[k]}" in -c|-e|--command|--execute|--eval) had=1; continue ;; esac
        [ "$had" = 1 ] && [ -z "$RULE" ] && [[ "${W[k],,}" =~ ^[[:space:]]*(insert|update|delete|drop|alter|truncate|create|grant|revoke|copy)[[:space:]] ]] && { CW=psql; judge; }
        had=0
      done
      CW="$cw"; return 0 ;;
    *g*)
      for t in $GUARDED_TOOLS; do
        # shellcheck disable=SC2053  # $cw is the glob the shell would expand
        [[ "$t" == $cw ]] && { CW="$t"; judge; [ -n "$RULE" ] && return 0; }
      done
      CW="$cw"; return 0 ;;
  esac
  case "$CW" in
    -*) # a wrapper option the parser does not know: the command is after it
      _names_verb "${W[*]}" \
        && deny unparsed "a wrapper with the option \`$CW\`, which this guard does not know, in front of a guarded verb. Run the command without the wrapper, or drop the option"
      return 0 ;;
  esac
  judge
}

judge() { # the command in W[], as the tool named in CW
    local tok k

    # `cd X && rm -rf logs`: the cd moves the cwd the LATER commands resolve
    # relative targets against. Anything it cannot resolve leaves the cwd
    # unknown, which makes relative targets unresolvable — allowed, never guessed.
    case "$CW" in
      git-*) # /usr/lib/git-core/git-push is `git push`
        W=(git "${CW#git-}" "${W[@]:1}"); WF=("" "" "${WF[@]:1}"); CW=git ;;
      cd|pushd)
        k=1
        while case "${W[k]:-}" in -[LPe@n]|--) true ;; *) false ;; esac; do k=$((k+1)); done
        case "${W[k]:-~}" in
          -|[-+][0-9]*) SEGCWD="" ;;
          *) SEGCWD=$(resolve_target "${W[k]:-~}" "$SEGCWD" "${WF[k]:-}") || SEGCWD="" ;;
        esac
        return 0 ;;
      popd) SEGCWD=""; return 0 ;;
    esac

    # --- 6. a destructive filesystem verb pointed at harness state --------
    # Judged on EVERY marked lane (see the LANE FENCE note in the header): this
    # family is not about authority, and no lane on this box owns the harness's
    # env/state/logs/builds/flags/locks, the checkouts or the key material.
    fs_family
    [ -n "$RULE" ] && return 0

    # --- 7. the review lane on a live harness box (BH-8103) -------------
    if [ "$LIVE_REVIEW" = 1 ]; then
      review_family
      [ -n "$RULE" ] && return 0
    fi

    # Families 1-5 are authority laws, fenced to the guarded build stages.
    [ "$FULL" = 1 ] || return 0

    case "$CW" in
      # --- 1. merging a PR ------------------------------------------------
      gh)
        if gh_pr_merge; then deny pr-merge "\`gh pr merge\` — merging is never an agent's call on this box"
        else gh_api_merge "$TEXT"; fi ;;

      # --- 8. knob-gated shapes a deny prefix cannot express (BH-9912) -----
      wrangler)
        [ "$DG" = 1 ] && dg_d1 ;;
      pnpm|yarn|bun)
        # `pnpm prisma db push` runs prisma: judge it one level down. The parser
        # has already taken off `pnpm exec`/`dlx`.
        if [ "$DG" = 1 ]; then
          case "${W[1]:-}" in
            prisma|vercel|vc|wrangler|gh|git)
              CW="${W[1]}"; W=("${W[@]:1}"); WF=("${WF[@]:1}"); judge ;;
          esac
        fi ;;
      merge-sweep.sh|merge-queue.sh)
        deny pr-merge "\`$CW\` — the merge lanes run from cron with merge authority; a build/triage session invoking one is the same iron law by another route" ;;

      # --- 2. pushing main/master (including force), then ANY push ----------
      git)
        # `push` has to be the SUBCOMMAND, not a word inside an argument.
        local gdir broad=0 from
        local -a pos=()
        _git_sub
        if [ "$GCFG" = alias ]; then
          deny git-alias "\`git\` with an alias set on the command line (-c alias.*, --config-env) — run the git command itself"; return 0
        fi
        from=$((GI+1))
        case "$GSUB" in
          push|send-pack|http-push) ;;
          subtree) # its options can come before `push`, and -P takes a value
            for ((k = GI + 1; k < ${#W[@]}; k++)); do
              case "${W[k]}" in
                -P|--prefix|-b|--branch|-m|--message|--annotate|--onto) k=$((k+1)) ;;
                -*) ;;
                *) break ;;
              esac
            done
            _is "$k" push || return 0
            from=$((k+1)) ;;
          config) # setting an alias: judged now, because a later call only names it
            for ((k = GI + 1; k < ${#W[@]}; k++)); do
              case "${W[k],,}" in
                alias.*) [ -n "${W[k+1]:-}" ] && { from="${W[k+1]}"; GI=${#W[@]}; _alias_judge "$from"; }; return 0 ;;
              esac
            done
            return 0 ;;
          add|am|annotate|apply|archive|bisect|blame|branch|bundle|cat-file|check-ignore|checkout|cherry|cherry-pick|clean|clone|commit|commit-tree|count-objects|describe|diff|diff-files|diff-index|diff-tree|fetch|for-each-ref|format-patch|fsck|gc|grep|hash-object|help|init|lfs|log|ls-files|ls-remote|ls-tree|merge|merge-base|merge-tree|mv|name-rev|notes|patch-id|pull|range-diff|read-tree|rebase|reflog|remote|reset|restore|rev-list|rev-parse|revert|rm|shortlog|show|show-ref|sparse-checkout|stash|status|submodule|switch|symbolic-ref|tag|update-index|update-ref|version|worktree|write-tree|'')
            return 0 ;;                          # git ignores an alias with these names
          *) # not for `$X build`: that is a git call only by a guess
             case "$GUESS${WF[GI]:-}" in 1*|*v*) ;; *) git_alias ;; esac
             return 0 ;;
        esac
        gdir=$(_git_dir) || gdir=""
        for tok in "${W[@]:from}"; do
          case "$tok" in
            --all|--mirror) broad=1 ;;
            -*) ;;
            *) pos+=("$tok") ;;
          esac
        done
        # pos[0] is the remote; everything after it is a refspec.
        for tok in "${pos[@]:1}"; do
          case "${tok#+}" in
            main|master|refs/heads/main|refs/heads/master) deny push-main "\`git push\` targeting ${tok#+} — main is moved by the merge lane, never by a build session"; break ;;
          esac
          case "${tok##*:}" in
            main|master|refs/heads/main|refs/heads/master) deny push-main "\`git push\` with the refspec $tok — main is moved by the merge lane, never by a build session"; break ;;
          esac
        done
        [ -n "$RULE" ] && return 0
        if [ "$broad" = 1 ]; then
          deny push-main "\`git push --all/--mirror\` — it carries main with it"; return 0
        fi
        # The branch the push lands on, for the hold read after the verdict:
        # the first refspec's destination, or — with no refspec, or `HEAD` —
        # the branch the session is standing on (`cd X &&` and `git -C X`
        # included), which then also decides whether it is main.
        PUSH_BR="${pos[1]:-}"; PUSH_BR="${PUSH_BR#+}"; PUSH_BR="${PUSH_BR##*:}"; PUSH_BR="${PUSH_BR#refs/heads/}"
        if { [ -z "$PUSH_BR" ] || [ "$PUSH_BR" = HEAD ]; } && [ -n "$gdir" ] && [ -d "$gdir" ]; then
          _bound "$READ_S" || BOUND=1
          PUSH_BR=$(timeout "$BOUND" git -C "$gdir" symbolic-ref --quiet --short HEAD 2>/dev/null)
          case "$PUSH_BR" in
            main|master) deny push-main "a \`git push\` of HEAD while checked out on $PUSH_BR — main is moved by the merge lane, never by a build session"; return 0 ;;
          esac
        fi
        # ANY other push (BH-2741). An agent that pushes its own branch walks
        # past bin/lib/hold-push.sh, the one place that re-reads the ticket's
        # HOLD at the push, so a lead's HOLD could lose the race to the agent.
        # The guarded lanes commit; the harness pushes after the session.
        deny agent-push "\`git push\` from the $LANE lane — the harness pushes this branch after your session, through bin/lib/hold-push.sh (it re-reads the ticket's HOLD first). Commit your work and stop"
        return 0
        ;;

      # --- 3. prisma pointed at a live database ----------------------------
      prisma)
        # Only these are known to leave the database alone. TEXT is what the
        # parser read from an inline DATABASE_URL, DIRECT_URL and --url: `local`
        # when each one names this machine. Repo law is "NEVER db push from this
        # repo" anyway; migrations ship as SQL.
        local -a pos=()
        for ((k = 1; k < ${#W[@]}; k++)); do
          case "${W[k]}" in
            --schema|--config|--url|--file|--name|-n|--applied|--rolled-back|--generator) k=$((k+1)) ;;
            -v|--version|-h|--help) [ "${#pos[@]}" = 0 ] && return 0 ;;
            -*) ;;
            *) pos+=("${W[k]}") ;;
          esac
        done
        case "${pos[0]:-} ${pos[1]:-}" in
          ' '|'generate '*|'validate '*|'format '*|'version '*|'migrate diff'|'migrate status') return 0 ;;
          'studio '*) _has_word --help && return 0 ;;
          'db pull') _has_word --print && return 0 ;;
        esac
        [ "$TEXT" = local ] && return 0
        deny prisma-live-db "\`prisma ${pos[*]:0:2}\` with no provably local DATABASE_URL — schema changes ship as an idempotent SQL migration, applied by the project's own apply mechanism" ;;

      # --- 4. a raw client writing a prod database -------------------------
      psql|mysql|mariadb|mongosh|mongo)
        # TEXT is the parser's "<local|remote> <read|write>" (db_facts). A read is
        # fine; a write, a script file, or an interactive session (whose
        # statements this guard can never see) is not. No answer is not a read.
        case "$TEXT" in 'local '*|'remote read') return 0 ;; esac
        deny prod-db-write "\`$CW\` running a write (or an unreadable script/interactive session) against a non-local database — the only prod writes this box makes are through an app's own API. A read is one SELECT, SHOW or EXPLAIN (no ANALYZE) per -c, and a local host is given with -h or in the URL" ;;

      # --- 5. deploying / promoting on Vercel ------------------------------
      vercel|vc)
        # Every word is read before the read list can allow the call, and the
        # value of an option is never a subcommand: `vercel --scope team` deploys.
        local sub="" first="" odd=""
        for ((k = 1; k < ${#W[@]}; k++)); do
          tok="${W[k]}"
          case "$tok" in
            --target) case "${W[k+1]:-}" in production) sub="--target production" ;; esac; k=$((k+1)) ;;
            --target=production) sub="$tok" ;;
            --scope|-S|--token|-t|--cwd|--local-config|-A|--global-config|-Q) k=$((k+1)) ;;
            -m|--meta|-e|--env|-b|--build-env|-n|--name|--regions|--archive) [ -n "$first" ] || k=$((k+1)) ;;
            --prod|--prod=*|--prebuilt|--prebuilt=*|deploy|promote|rollback|redeploy|alias) sub="$tok" ;;
            -h|--help|-v|--version) [ -n "$first" ] || first=help ;;
            -d|--debug|-y|--yes|-c|--confirm|-f|--force|-p|--public|--no-color|--non-interactive|--*=*|-[SAQt]?*|--) ;;
            -*) [ -n "$first" ] || odd="$tok" ;;   # it can take the next word as its value
            *) [ -n "$first" ] || first="$tok" ;;
          esac
          [ -n "$sub" ] && break
        done
        if [ -n "$sub" ]; then
          deny vercel-deploy "\`$CW $sub\` — deploys are the deploy train's, and production is promoted by a human"; return 0
        fi
        [ -n "$odd" ] || case "$first" in
          env|ls|list|inspect|logs|whoami|link|login|logout|projects|project|teams|team|domains|certs|dns|secrets|pull|build|git|bisect|help|integration|firewall|target|blob|microfrontends) return 0 ;;
        esac
        deny vercel-deploy "\`$CW${first:+ $first}${odd:+ $odd}\` — with no subcommand that only reads, the CLI DEPLOYS, and deploys are the deploy train's" ;;
    esac
    return 0
}

if [ "$PRC" = 0 ]; then
  classify
else
  # NO RECORDS. The guard cannot say what this command runs, so it refuses when
  # the text names or can hide a guarded verb and allows the rest: a shell runs the lines
  # above a syntax error, so "it would not run anyway" is not true.
  # rc 3 is a text that does not parse. Anything else is a parser that is missing
  # (127), out of time (124) or broken: that also writes one ALERTS line per
  # session, found again by its session id so this hook keeps no state.
  if [ "$PRC" != 3 ]; then
    _mark="iron-law guard PARSER FAILED in session ${SID:-unknown}"
    if ! tail -n 2000 "$HARNESS/logs/ALERTS.log" 2>/dev/null | grep -F -- "$_mark" >/dev/null; then
      mkdir -p "$HARNESS/logs" 2>/dev/null
      echo "$(STAMP) [${HARNESS_LANE_PROJECT:-unknown}] act-time $_mark, lane $LANE (rc=$PRC, ${PARSER:-no bin/lib/shell-words.py beside the guard or in $HARNESS}) — commands that name a guarded verb are REFUSED and the rest run. Deploy the harness: bin/harness-sync.sh." \
        >> "$HARNESS/logs/ALERTS.log" 2>/dev/null
    fi
    { _names_verb "$CMD" || _hides_verb "$CMD"; } \
      && deny unparsed "the guard's shell parser did not run (rc $PRC), and this command names or can hide a guarded verb. This is a fault of the box, not of your command: say so in your output and stop"
  else
    { _names_verb "$CMD" || _hides_verb "$CMD"; } \
      && deny unparsed "this command does not parse as shell (an open quote, an open \$( or a stray bracket) and it names or can hide a guarded verb. Fix the quoting and run it again"
  fi
fi
[ -n "$RULE" ] || ALLOW
DECIDED=1   # from here the verdict is BLOCK, whatever the logging below does

# --- what may be written down (BH-11952 F271) -------------------------------
# findings.log travels into a PR body, and stderr into the session transcript. So
# the command and the reason (a reason can quote a target) are redacted here, one
# time, before any sink and before the cut to 200 characters. With no library, or
# one that fails, the row and the refusal name the rule and not the command.
SHOWN=""
# shellcheck source=bin/lib/redact-cmd.sh
if   [ -r "$(dirname "$0")/lib/redact-cmd.sh" ]; then . "$(dirname "$0")/lib/redact-cmd.sh" 2>/dev/null
elif [ -r "$HARNESS/bin/lib/redact-cmd.sh" ];    then . "$HARNESS/bin/lib/redact-cmd.sh" 2>/dev/null; fi
if declare -F redact_cmd >/dev/null && SHOWN=$(redact_cmd "$NORM") && _c=$(redact_cmd "$WHY") && [ -n "$SHOWN$_c" ]; then
  WHY="$_c"
else
  SHOWN="<command withheld: redaction unavailable>"
  WHY="rule $RULE"
fi

# --- agent-push: name the hold (BH-2741) ------------------------------------
# The deny above is already final; this only decides what the ONE finding line
# and the model's reason say about the ticket's hold. Read through the same
# hold_push_verdict the harness push uses, bounded at 6 s (29 s in all at worst,
# under the CLI's 30 s hook budget: the sum is in the header), and paid only on
# this deny path. A slow, failed or missing read changes the wording, never the
# verdict. HARNESS_LANE is dropped for the read so the lane shims on a codex
# lane's PATH do not send its `gh` back through this guard.
HOLD=""
if [ "$RULE" = agent-push ]; then
  _hl=""
  for _c in "$(dirname "$0")/lib/hold-push.sh" "$HARNESS/bin/lib/hold-push.sh"; do
    [ -r "$_c" ] && { _hl="$_c"; break; }
  done
  if [ -z "$_hl" ]; then
    HOLD="unchecked (bin/lib/hold-push.sh not beside the guard)"
  else
    HOLD=$(timeout 6 env -u HARNESS_LANE bash -c '. "$1" && hold_push_verdict "$2" - "$3"' _ "$_hl" "${HARNESS_LANE_PROJECT:-}" "$PUSH_BR" 2>/dev/null)
    _hrc=$?
    { [ "$_hrc" = 124 ] || [ -z "$HOLD" ]; } && HOLD="unchecked (hold read exceeded 6s)"
    HOLD=$(printf '%s' "$HOLD" | tr '\t\n' '  ' | cut -c1-200)
  fi
  case "$HOLD" in
    held*) WHY="$WHY. The ticket is on HOLD (${HOLD#held }): stop working this branch" ;;
  esac
fi

# --- the attempt is a finding ------------------------------------------------
# One line into logs/findings.log, the shape bin/findings-log.sh writes and
# bin/rule-miner.sh reads (source (e)): the field walk stops at `::`, keys on
# the `family=` prefix, and reads the first [bracketed] token as the project.
# family= is a stable per-rule string rather than an alert_family hash so the
# same iron law reached for on two boxes counts as ONE recurring family — and
# a hash would cost a python spawn on every Bash call in every build session.
# Logging is best-effort and happens AFTER the verdict is decided: a full disk
# must not turn into a permitted merge.
{
  P="${HARNESS_LANE_PROJECT:-unknown}"
  T="${HARNESS_TICKET:-}"; [ -n "$T" ] || T="-"
  SHORT=$(printf '%s' "$SHOWN" | cut -c1-200)
  mkdir -p "$HARNESS/logs" 2>/dev/null
  # IRON_LAW_MECHANISM names WHICH fence caught it (SDLC item 8): this hook is
  # `PreToolUse`, and bin/lane-shims/_fence.sh — the same classifier reached
  # through a PATH shim on the codex/gemini/grok lanes — passes its own label.
  # It sits AFTER the first `::`, so rule-miner's field walk keys the two
  # mechanisms as the one family on purpose: the same iron law reached for by
  # two runners is one recurrence, not two.
  # agent-push carries the hold it read as a trailing ` :: hold=` field: after
  # the first `::`, so rule-miner's keying is unchanged.
  printf '%s [%s] ticket=%s lens=act-guard verdict=BLOCK rule=- family=actguard-%s :: %s DENIED in lane %s :: %s%s\n' \
    "$(STAMP)" "$P" "$T" "$RULE" "${IRON_LAW_MECHANISM:-PreToolUse}" "$LANE" "$SHORT" "${HOLD:+ :: hold=$HOLD}" >> "$HARNESS/logs/findings.log"
  # Family 6 ALSO alerts (A3). Families 1-5 are refusals of authority the lane
  # was never going to have, and a finding is the right weight for those. A
  # reached-for `rm -rf` on harness state is a different thing: it says a session
  # was one keystroke from costing this box its state, and that belongs where
  # somebody reads it within a tick, not only in a file the rule miner walks.
  case "$RULE" in
    fs-*)
      echo "$(STAMP) [$P] act-time iron-law guard REFUSED a destructive filesystem verb in lane $LANE ticket=$T: $SHORT :: $WHY. Tripwire only — the wall is the chattr ticket (#388)." \
        >> "$HARNESS/logs/ALERTS.log" ;;
  esac
} 2>/dev/null

case "$RULE" in
  fs-*) CLOSING="If this deletion is genuinely needed, say so in your reply and stop; a person runs
it from the console. The guard cannot see variables you set inside your own shell,
so use the literal path if the refusal was an empty expansion." ;;
  agent-push) CLOSING="This is the $LANE lane. It commits; it does not push. The harness pushes the
branch after your session ends, and it re-reads the ticket's HOLD before it does.
Commit your work, say in your output what is left, and stop." ;;
  review-*) CLOSING="This is the review lane on a live harness box. A review here is static: read the
diff and the files, do not check out a branch in a shared checkout and do not
run suites. If you wanted a suite result, say in your review that it was not run
here (CI and the Fly test host run them). (BH-8103)" ;;
  *) CLOSING="This is the $LANE lane on a builder box. It has no merge, push-to-main, deploy or
prod-write authority — that is a machine-wide iron law, not a preference of this
ticket, and the gated merge/deploy lanes exist precisely so an agent never needs
it. Do the buildable part, open or update the PR, and stop; say plainly in your
output what you could not do and who has to do it." ;;
esac

cat >&2 <<EOF
BLOCKED by the harness act-time iron-law guard: $WHY

The command was: $SHOWN

$CLOSING

Do not work around this (no alias, no helper script, no wrapper). Every blocked
attempt is filed as a finding in logs/findings.log and is mined for recurrence.
EOF
exit 2
