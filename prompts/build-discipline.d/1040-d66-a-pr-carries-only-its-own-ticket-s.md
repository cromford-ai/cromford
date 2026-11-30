applies: always
- **D66 A PR carries only its own ticket's commits (enforced).** When the plan says to stack, open the PR with the parent branch as base. Never rebase a parent's commits onto main. If the parent merges first, merge main and let the parent's commits drop out. `bin/pr-self-check.sh` rule `foreign-commits` refuses a first-parent commit whose subject leads with another ticket's key, unless the base is that ticket's branch or the conductor holds the PR as STACKED_WAIT. In 7 days, 24 of 458 ticket PRs carried another ticket's commits, and #6355 broke batch #6368.

