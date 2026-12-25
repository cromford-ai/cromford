main-red: suite-fold-lane and es_commit_step commit through gi_git (git-identity-one G2)

Both commits land on branches that are pushed, so they carry THE fleet row
(HARNESS_GIT_NAME / HARNESS_GIT_EMAIL through gi_git), the same rule as
bin/lane-checkpoint.sh, not an allow row:
- bin/suite-fold-lane.sh: was -c user.name=suite-fold-lane
  -c user.email=harness@box (BH-10686, 7eb16a4).
- bin/lib/execute-steps.sh es_commit_step: was the repo's config, else a
  harness@localhost fallback (BH-8883, bf3a302).
As in lane-checkpoint, a missing git-identity.sh leaves gi_git undefined,
so the commit fails and nothing is pushed.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
Claude-Session: https://claude.ai/code/session_0176uaBkkxLCi6GoYCwVrvGm

