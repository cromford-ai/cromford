# BH-11206 (C0 of the hand-port split): bin/gh-fake-port-check.sh

Doc: TESTING

## What changed

- New tool `bin/gh-fake-port-check.sh [--base <ref>] [--root <dir>] <suite>...`.
  It proves that a hand port of a suite's inline `gh` fake to
  `tests/lib/gh-rest-stub.bh-10688.sh` changes no observable result.
- For each suite it prints one line, then `port-check: <E> equal of <N>`:

  | line | meaning |
  |---|---|
  | `EQUAL <suite> rc=<n> lines=<n>` | same rc and same verdict lines on base and head |
  | `DIFF <suite> <base> \| <head>` | the rc or the first verdict line differs |
  | `RED-BASE <suite> rc=<n>` | the suite is red on the base: not a candidate |
  | `DEPENDENT <suite> <file>` | another tracked file names the suite by its path |
  | `STILL-INLINE <suite> <line>` | `bin/gh-fake-codemod.py list` still finds a gh heredoc |
  | `ASSERT-TOUCHED <suite> <line> <text>` | the diff changes a line that is not part of the fake |
  | `MISSING-BASE <suite>` | the suite is not in the base tree |

- Verdict lines match `^(PASS|FAIL|ok|not ok)\b`, or hold `RESULT:`, or match
  `[0-9]+ passed`. The base worktree path in the base output reads as the root
  path before the compare.
- DEPENDENT ignores `catalog/test-impact*`, `catalog/suite-quarantine*`,
  `config/gh-fake.d/*`, `.harness/specs/*`, `docs/*` and the suite itself.
- ASSERT-TOUCHED allows removed lines inside a base gh heredoc (terminator
  included) and a removed `chmod` of the fake path. It allows added blank lines,
  comments, the stub source line and `ghfake_*` calls with their continuation
  lines (a trailing backslash or an open single quote).
- Exit 0 when every suite is EQUAL, 1 when one is not, 2 on a bad argument or
  no base. The base runs in a private detached worktree, removed on exit.
- Knob `GH_FAKE_PORT_CHECK_TIMEOUT_S` (default 600, 10..3600), registered in
  `catalog/lanes.d/_lib.gh-fake-port-check.json` and read through
  `lib_env_apply gh-fake-port-check`. A run cut off by the timeout counts with
  rc 124.

## Why

The codemod has 5 convertible suites left. The rest of the "at least 300" in
#11206 is hand ports in area children (C1 to C14 of the BH-11206 plan). Each
child runs this tool on its batch file `config/gh-fake.d/bh-<child>-<area>.txt`
and keeps only EQUAL suites.

## Not in this change

- No suite is ported here. The ports are the child tickets.
