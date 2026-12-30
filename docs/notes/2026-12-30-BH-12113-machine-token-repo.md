# The machine token names its repo (BH-12113)

Doc: OPERATOR-SETUP

## What was wrong

BH-11972 gave each builder a one-project machine token. The policy asked `registry_projects` whose repo a request names. The live registry is empty (version 0): the fleet still reads `fleet.conf`. So each request that names a repo was 403, for every project.

## What changed

- `mt_mint` takes an optional fifth argument, the repo, and signs it as the claim `repo`. `bt_mint` reads it with `bin/fleet-conf.sh <project> repo`.
- The worker compares the named repo with that claim. A token with no claim asks the registry, as before. A malformed claim voids the token.
- The claim opens a repo and never another project.

## Not changed

A machine token still cannot claim a lead review. `lane_placement.lead-review.cromford` is `hub` since 2026-12-30, so the project box runs those reviews.
