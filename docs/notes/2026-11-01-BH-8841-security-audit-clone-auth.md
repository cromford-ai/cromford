# the security-audit runner clones with a fresh credential, never the origin's embedded token (BH-8841)

Doc: OPERATING, VERIFICATION-MAP

## Why

The BH-8412 pilot on bh-hub-2 (2026-10-31 05:46Z) stopped after 0.02 min with
`clone of project-2 main failed`. `bin/security-audit.sh` step 1 cloned the
live checkout's `origin` url as it was. That url held an embedded token from
2026-10-15. The token was expired, so git asked for a password and the clone failed.

## What changed

- `bin/lib/security-audit.sh`: new helpers `sa_url_strip` (removes `user:pass@`
  or `token@` from an http(s) url), `sa_github_slug` (`owner/repo` of a
  `https://github.com/<o>/<r>` url) and `sa_git_auth` (git with
  `credential.helper=`, `GIT_TERMINAL_PROMPT=0` and the token as an
  `http.extraHeader` in `GIT_CONFIG_*` of a subshell only).
- `bin/security-audit.sh` step 1: strips the url. A github url gets a token from
  `bin/gh-token.sh --read <owner/repo>`. With no token the run stops rc 4 with
  `failed_reason` `no credential for <owner/repo>`, before any clone or model
  call. The token is never in the url, argv, a log line or the summary.
- New test seam `SA_GH_TOKEN_CMD` (default: the real `bin/gh-token.sh`).

## Not in this change

Re-run of the pilot (`bin/security-audit-launch.sh project-2` on bh-hub-2)
is an operator step after the deploy.

## Tests

`tests/security-audit-clone-auth.bh-8841-test.sh`.

Each full audit run in the suite has a 300 s hang guard (`timeout 300`, and the
C2 launcher waits poll 300 times). One full fixture run took up to 107 s on a
2-CPU box with a second suite beside it, so the old 60 s guard failed a correct run.
