# BH-11966: a policy file for each call that reads outside text

Doc: TESTING

## Cause

Finding F14. The weekly lookback clustering call put a client comment in its
prompt with no fence. `bin/agent-call.sh` then started the session with every
tool, no permission prompt and the full environment of the box, which includes
`HARNESS_SECRET`. A comment that ordered the session to print its environment
could do so, and it could write the answer that becomes `clusters.json`.

## Change

- `AGENT_CALL_UNTRUSTED=<id>` on a `bin/agent-call.sh` call applies
  `catalog/untrusted-lanes.d/<id>.json`: the tools, the environment and the
  tool hook. The code is in `bin/lib/untrusted-lane.sh`.
- The child gets only the names in `catalog/untrusted-env-allow.txt` and the
  policy's `env_extra`. The launcher keeps its own environment for cost rows.
- A policy that allows a tool puts `bin/untrusted-tool-guard.py` in front of
  every tool call and loads no settings source.
- `ui_wrap` accepts `pr-text`, `pr-diff`, `alert-lines`, `log-text` and
  `idea-json`.
- `bin/agent-call-no-tools-lint.sh` accepts a literal policy id in the command
  when the policy file exists.
- The lookback call fences the groups and items, opens with `ui_notice` and
  runs under `text-only`.

## Add a policy

1. Add one file `catalog/untrusted-lanes.d/<id>.json`. The id is lowercase
   letters, digits and `-`. The keys are in the header of
   `bin/lib/untrusted-lane.sh`. An unknown key is a fault.
2. Write the literal id in the command:
   `AGENT_CALL_UNTRUSTED=<id> "$H/bin/agent-call.sh" ...`.
3. Pipe the outside text through `ul_fence <source>`. On rc 1, do not call.
4. Open the prompt with `ui_notice`.

## rc 78

The call was refused before a spend. The cases are a policy that is missing or
malformed, a caller tool value that disagrees with it, a missing hook file, an
unreadable allow-list, a runner other than claude, a settings merge that failed,
and an egress fence that answers 78. The outfile starts with
`AGENT_CALL_REFUSED`. A bad policy writes one alert. An environment fault inside
the start line also ends with 78, and its reason is in `<outfile>.err`.

## Seams

- `bin/lib/ul-guard/commands.py`: the Bash rule. It denies all until
  BH-11950.2 fills it.
- `bin/lib/ul-guard/paths.py`: the file path rule. It denies all until
  BH-11950.3 fills it.
- `catalog/untrusted-lanes.d/review-text.json`: the no-tools policy of the
  review slices.

## Limits

- The fence rewrites the words "untrusted input" inside the data. A cluster
  keyed on a path that holds them fails the validator and is counted invalid.
- The launcher's own process keeps `HARNESS_SECRET`. A session with Bash as root
  could read it from `/proc`. No policy with Bash ships here. The egress and
  command slices must close this before one does.
- A policy with egress `required` is not enforced until `eg_begin` answers 78.
  No shipped policy uses it.
- The suites use a stub CLI. They do not prove that the real CLI runs the hook.
