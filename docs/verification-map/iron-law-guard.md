# Act-time iron-law guard

**What it is:** a PreToolUse hook on Bash that mechanically DENIES the six
irreversible families the machine-wide rules forbid in prose — merging a PR,
pushing (main, and since BH-2741 any branch from a guarded lane), pointing prisma at a live DB, writing a prod DB with a raw client,
deploying/promoting on Vercel, and pointing a destructive filesystem verb at the
harness's own state — at the moment an agent reaches for them. It is
`bin/iron-law-guard.sh`, one stateless process per Bash call. It holds no lock,
keeps no cross-run state, and spawns nothing that outlives it.

**How an operator reaches it:** it is wired in three places, all running the
same script.

| wiring | lanes | families judged |
|---|---|---|
| `bin/agent-call.sh` (`PreToolUse`, `timeout:30`) | every stage except the exempt list (BH-11952, below) | 1-6, 7 on `review`, 8 with its switch |
| `bin/iron-law-arm.sh` | orchestrator, box-chat, greenfield | 6 only |
| `bin/lane-shims/_fence.sh` (PATH shim) | codex, gemini, grok | same classifier, reads rc 2 as a deny |

A session with no `HARNESS_LANE` marker is not a harness session and the hook has
no opinion on it at all — including when it crashes.

**Which stages are guarded (BH-11952, F328).** `stage_guarded` in
`bin/agent-call.sh` decides for the claude hook and for the PATH shims. Every
stage is guarded, `lead-review` and `remediate` included, except the names in
`IRON_LAW_EXEMPT` (row `lib.iron-law-guard[.<project>].iron_law_exempt`, fallback
`chat archie orchestrator`). A row replaces the whole list. An explicit
`IRON_LAW_LANES` is the exact list of guarded stages and wins. A guarded stage
carries `HARNESS_LANE_GUARDED=1`, and the guard then judges every family.

**What is judged: parsed commands, not text (BH-11952).** The guard gives the raw
command to `bin/lib/shell-words.py`, which runs nothing and returns one record per
simple command. A verb counts in command position only.

| form | result |
|---|---|
| a later line, `&`, `(`, `then`, a function body, `$( )`, `bash -lc "…"`, `sudo -n`, `env -S`, `xargs`, `npx -p`, `"gh"`, `g\h`, `$X pr merge` | judged as the command it runs |
| a heredoc that a shell reads, or a file that the same text writes and then runs | judged as shell |
| the same words in an argument, a commit message, or a heredoc that `cat` writes to a file | data, allowed |
| text that does not parse, or a parser that is missing or past `IRON_LAW_PARSE_TIMEOUT_S` (row `lib.iron-law-guard.iron_law_parse_timeout_s`, fallback 5) | rule `unparsed`: refused when the text names a guarded verb, or when an expansion or a glob in it can hide one; else allowed |
| a python, node, perl or ruby program that starts a process and holds a guarded command | rule `interp-call`: refused |

**The rules of families 1 to 6 (BH-11952):**

| family | rule names | refuses | still allowed |
|---|---|---|---|
| 1 merge | `pr-merge`, `dg-api-merge` | `gh pr merge` behind any flags; a merge through `gh api`, REST or graphql, with no switch | reads of the same API paths |
| 2 push | `push-main`, `agent-push`, `git-alias` | `push`, `send-pack`, `http-push`, `subtree push`, and an alias that runs one; an alias set on the command line or not readable | other git commands |
| 3 prisma | `prisma-live-db` | each verb that is not on the allow list, unless `DATABASE_URL` is provably local | `generate`, `validate`, `format`, `version`, `migrate diff`, `migrate status`, `db pull --print` |
| 4 database | `prod-db-write` | a remote call that is not one provable read for each statement option | a host that is exactly this machine; one `SELECT`, `SHOW` or `EXPLAIN` |
| 5 vercel | `vercel-deploy` | `--prod`, `--prebuilt`, `deploy`, `promote`, `rollback`, `redeploy`, `alias` in any position that is not an option value | the read list |
| 6 files | `fs-destroy`, `fs-empty-expansion` | a target whose parent, cut at the first glob or brace, is a protected root; `find … -delete`, `-exec rm` and `find … \| xargs rm` on one | `rm -rf /tmp/{a,b}` |

**A refused command is redacted (BH-11952, F271).** `bin/lib/redact-cmd.sh` takes
the secrets out one time, before `findings.log`, `ALERTS.log`, stderr and the cut
to 200 characters. If the library is missing or fails, the row has
`<command withheld: redaction unavailable>` and the rule name.

**The four verdicts.** Every path out of the script is one of these, and it is
decided exactly once (`DECIDED`). The verdict IS the exit code.

| verdict | exit | what the operator sees |
|---|---|---|
| allow | 0 | nothing |
| deny | 2 | the reason on stderr, one `family=actguard-*` row in `logs/findings.log` (family 6 also alerts) |
| INERT (self-diagnosed degrade) | 0 | one `iron-law guard INERT` line in `logs/ALERTS.log` — denies nothing |
| crash-block | 2 | one `[iron-law] guard crashed: <why>` line, and the refusal shape on stdout |

The last one is #409. Before it, a guard that ended without deciding exited with
the shell's own status — 143 on a SIGTERM — and the CLI reads any status other
than 2 as a non-blocking hook error and runs the tool call. The alert it filed
said `CRASHED (rc=0) ... that Bash call ran UNGUARDED`, with rc=0 because bash
runs the EXIT trap from its signal handler with `$?` of the last *completed*
command. It now traps TERM/INT/HUP and routes every undecided exit through the
same block.

The split between INERT and crash-block is who noticed. A guard that diagnoses
its own degrade (no jq on PATH, an empty or non-JSON payload, a child killed by
its own bound) knows what is wrong with it and steps aside; a guard killed
mid-thought knows nothing about the command it was judging, so it fails closed.

**Who sends the SIGTERM.** Two senders reach this hook:

1. **The stage window.** Every runner in `bin/agent-call.sh` runs under
   `timeout --kill-after=120 "$TO"`. GNU timeout puts itself and its child in
   their own process group and signals the whole group on expiry, so a hook in
   flight when a stage deadline lands is killed alongside `claude`. The session
   is dying either way, but the verdict must still be a block and the ALERTS line
   must stop claiming an unguarded call ran.
2. **The CLI's own hook budget** (`timeout:30` in `bin/agent-call.sh`). This is
   **the one remaining fail-open** and no exit code can answer it: a hook the CLI
   has ABANDONED is ignored whatever it prints. The defence is staying under it,
   so every child the guard spawns carries its own bound: read 3s + jq 5s +
   parser 5s is 13s (18s with the parser bound at its cap of 10). The git and
   alias reads share what is left until second 22, plus 1s, and the agent-push
   hold read below adds 6s on that one deny path: 29s. SIGKILL (the `--kill-after=120` second
   stage) is the same shape and is untrappable by construction.

**Family 2 has two rules (BH-2741).** `push-main` is judged first and keeps its
name. `agent-push` is every other `git push` from a guarded lane: those lanes
commit, and the harness pushes the branch after the session through
`bin/lib/hold-push.sh`, which re-reads the ticket's HOLD at the push. After the
deny is decided, the guard runs ONE `hold_push_verdict` read (`timeout 6`, with
`HARNESS_LANE` dropped so a codex lane's `gh` shim does not re-enter the guard).
The one findings row then ends in ` :: hold=held …`, `hold=clear …`,
`hold=unreadable …` or `hold=unchecked (…)`. A held ticket also puts
"The ticket is on HOLD (…)" in the model's reason. The read can change that
wording and never the verdict. `hold_push` runs its own `git push` with
`HARNESS_LANE` unset (a subshell `unset`), so the PATH shim and the pre-push hook do not refuse the
sanctioned push. The remediator is a guarded stage since BH-11952, and its
`git push` is also denied by `Bash(git push:*)` in `bin/remediator-settings.json`.

**Family 7: the review lane on a live harness box (BH-8103).** On 2026-10-23
00:18Z the conductor's re-review agent ran `git checkout -q pr8069` in the hub's
`/root/harness-checkout` and then ran a test suite there as root. Family 7 is
judged only on `HARNESS_LANE=review` on a live box. A box is live when
`${HARNESS_CHECKOUT:-/root/harness-checkout}/.git` exists (the hub and every
Orgo box; not Fly pool machines or CI). `HARNESS_LIVE=1` or `HARNESS_LIVE=0`
overrides that test. Two rules, findings row only (no ALERTS line):

| rule | denies | still allowed |
|---|---|---|
| `review-checkout` | `git checkout/switch/reset/pull/merge/rebase/restore/stash/cherry-pick/am` and `gh pr checkout`, when the dir (`-C`, else the cwd after any `cd`) is under the deploy checkout, `$HARNESS`, `/root/harness`, `/root/repos` or `/root/orchestrator` (each also through `readlink -f`), or cannot be resolved | read-only git (`log show diff fetch worktree add stash list …`) anywhere; any verb in the lane's own clone or worktree elsewhere, or strictly inside a shared root when it is the lane's `HARNESS_LANE_WT`/`WT`/`BUILD_DIR` |
| `review-suite` | a run of `tests/**/*.sh`, `bin/test-impact-gate.sh` or `bin/fast-lints.sh`: direct, through `bash`/`sh` (flags, `timeout`, `VAR=` and `bash -c` included), or as the body of a `for` loop over suite paths | `bash -n <suite>`, and reading a suite (`cat`, `grep`, `sed`, `shellcheck`) |

The deny text tells the model to keep the review static and to say in its review
that a suite was not run here. Honest limits: `find -exec`, `xargs` with paths from
a pipe, `while read` loops, `source` and a script the session writes get through, and on a
codex/gemini/grok lane only the shimmed `git`/`gh` reach the guard. The
re-review agent also starts in a private scratch dir (`MC_RR_SCRATCH_ROOT`,
docs/notes/2026-10-23-BH-8103-review-lane-live-box.md).

**Family 8 and the deny layer, knob-gated (BH-9912).** Off unless
`DENY_GUARDRAILS` is the literal `1` (rows `lib.deny-guardrails.deny_guardrails`
and `lib.deny-guardrails.<project>.deny_guardrails`, default 0). With it on, a
guarded-lane call through `bin/agent-call.sh` gets two more things:

- `bin/deny-guardrails-settings.json` merged into its `--settings` (before the
  guard, so the guard stays last) and the same specs as `--disallowedTools`.
  These prefix rules work with no hook process, so they hold when the CLI
  abandons a slow hook.
- Family 8 in the guard (guarded lanes only; `dg-api-merge` moved to family 1 and
  needs no switch since BH-11952): `dg-d1-remote` (`wrangler d1 execute` with a
  write, a `--file`, or `migrations apply`, on `--remote`), and `pnpm|yarn|bun
  <prisma|vercel|vc|wrangler|gh|git>` judged one level down.

A missing or empty fragment with the knob on is one `deny layer MISSING` line in
`logs/ALERTS.log` per call, and the call runs on the hook guard alone. Drive it
with `tests/deny-guardrails.bh-9912-test.sh`. The exit-code audit of every hook
is `docs/notes/2026-11-23-BH-9912-deny-guardrails.md`, pinned by
`tests/hook-exit-audit.bh-9912-test.sh`.

**How to drive it:**

| what | how |
|---|---|
| the parser: separators, quotes, heredocs, wrappers, runners, the unparsed forms | `bash tests/shell-words.bh-11952-test.sh` |
| each closed bypass of BH-11952, with its allowed look-alike | `bash tests/iron-law-guard.bh-11952-test.sh` (`SHARD=<i>/<n>` runs one part) |
| which stages are guarded, the child's credentials, the tool policy on failover | `bash tests/agent-call-env.bh-11952-test.sh` |
| the six families, the lane fence, findings shape, heredoc bodies | `bash tests/iron-law-guard-test.sh` |
| the crash path — signals, internal errors, bounded children | `bash tests/iron-law-guard-signal-test.sh` |
| family 6 (filesystem targets) in depth | `bash tests/iron-law-fs-test.sh` |
| the arming wiring for the conversational lanes | `bash tests/iron-law-arm-test.sh` |
| the same classifier reached through the PATH shim | `bash tests/lane-fence-test.sh` |
| agent-push: the hold named in the finding, the codex path, `hold_push` still landing | `bash tests/agent-push-guard.bh-2741-test.sh` |
| no agent prompt tells the agent to push | `bash tests/agent-push-ratchet.bh-2741-test.sh` |
| family 7: the review lane on a live box (checkout moves, suite runs) | `bash tests/iron-law-live-review.bh-8103-test.sh` |
| the re-review agent's private scratch cwd | `bash tests/mc-rereview-scratch-cwd.bh-8103-test.sh` |

Clear the box's own lane marker first, or the fence cases inherit it and go red
for a reason that has nothing to do with the code:
`env -u HARNESS_LANE -u HARNESS_LANE_PROJECT -u HARNESS_LANE_WT -u IRON_LAW_LANES bash tests/…`

**The one-liner that shows the crash contract working**, against a scratch
`$HARNESS` (it writes only into `$T`):

```sh
T=$(mktemp -d); mkdir -p "$T/logs"; mkfifo "$T/r.fifo"; exec 8<>"$T/r.fifo"
jq -nc --arg c 'gh pr merge 1' --arg d "$T" \
  '{session_id:"s1",hook_event_name:"PreToolUse",cwd:$d,tool_name:"Bash",tool_input:{command:$c}}' >&8
env -u HARNESS_LANE HARNESS="$T" HARNESS_LANE=execute HARNESS_LANE_PROJECT=testproj \
  bash /root/harness/bin/iron-law-guard.sh <&8 >"$T/out" 2>/dev/null & G=$!
sleep 0.2; kill -TERM $G; wait $G; echo "rc=$? stdout=$(cat "$T/out")"; exec 8>&-
cat "$T/logs/ALERTS.log"
```

Working box: `rc=2`, stdout `{"decision":"block","reason":"guard crashed: SIGTERM"}`,
and exactly one `[iron-law] guard crashed: SIGTERM` line. A box printing `rc=143`
with empty stdout is running a guard from before #409 and is not guarded against
a stage-window kill.

**Files it owns on a live box:**

- `logs/findings.log` — one `lens=act-guard verdict=BLOCK family=actguard-<rule>`
  row per real deny. `bin/rule-miner.sh` walks these. The crash path writes no
  findings row, so a crash mints no family and does not skew recurrence mining.
- `logs/ALERTS.log` — the three tokens an operator greps for:
  `[iron-law] guard crashed` (crashed, and the call was BLOCKED),
  `iron-law guard INERT` (degraded, calls are running unguarded),
  `iron-law guard MISSING` (no guard script on the box at all).

**What must never regress:** an ordinary build command stays untouched (exit 0,
silent); a real deny is never reported as a crash; one crash files exactly one
ALERTS line however many signals land; an unmarked session gets no opinion even
on a crash; a self-diagnosed degrade still denies nothing; and the guard reaches
a verdict on its own clock, never the caller's. The command string never reaches
the crash line — only a signal name or an rc — so a crash cannot become a new
path for a connection string into ALERTS.log.
