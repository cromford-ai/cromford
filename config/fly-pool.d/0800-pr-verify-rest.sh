# >>> pr verify rest (BH-709)
# READING A PR'S STATE IS TWO QUESTIONS, NOT ONE: did the read happen at all,
# and only then, what did it say. The reap gate below used to ask one —
# `gh pr view --json state`, which is GraphQL, on a PAT whose GraphQL budget is
# chronically exhausted ("API rate limit already exceeded for user ID 2220366",
# 2026-09-17 20:15Z). A limited view exits non-zero with an EMPTY state, the
# empty state fell through to `!= OPEN`, and 75 alerts across 17 tickets told
# the medic that real, open PRs did not exist.
#
# THE READER IS NO LONGER THIS GATE'S (BH-781). It is bin/lib/gh-rest.sh, the
# one contract every decision path in the fleet reads GitHub through: rc 0 = act
# on the body, rc 44 = an affirmative 404, rc 75 = UNVERIFIABLE (403/429/5xx,
# no status line, an empty body on a 2xx). The gate below turns those three
# codes into its three answers and never reads a status off a silence again.
# (BH-1075's three spawn-gate reads still use a file-local pool_rest_read, for the
# reason written over its definition in the block right below this one.)
# shellcheck source=bin/lib/gh-rest.sh
[ -r "$HARNESS/bin/lib/gh-rest.sh" ] && . "$HARNESS/bin/lib/gh-rest.sh"
# <<< pr verify rest
# BH-6821: a push-rejected deferral whose push landed gets its PR from the hub.
# shellcheck source=bin/lib/pool-push-rejected.sh
[ -r "$HARNESS/bin/lib/pool-push-rejected.sh" ] && . "$HARNESS/bin/lib/pool-push-rejected.sh"
# BH-6576: a ticket body line `Spec-repo: <owner>/<repo>` names a repo its
# build may read; spawn_one unions it into the BH-5910 read-only token.
# shellcheck source=bin/lib/spec-repos.sh
[ -r "$HARNESS/bin/lib/spec-repos.sh" ] && . "$HARNESS/bin/lib/spec-repos.sh"
