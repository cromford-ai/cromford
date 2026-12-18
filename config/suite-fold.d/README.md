# config/suite-fold.d/ — fold batches (BH-10665)

One file per later wave of BH-10665, named by that wave's ticket key:
`bh-10686.txt`, `bh-10687.txt`, `bh-10688.txt`, `bh-10689.txt`. BH-10685
(wave 1) ships them empty and folds nothing.

Format: one topic per line, the name before the ticket key in
`tests/<topic>.bh-<n>-test.sh`. A line that starts with `#` is a comment.
Blank lines are skipped. The later waves read these files and run
`bin/suite-fold.sh fold <topic> --write` for each topic. `bin/suite-fold.sh plan`
lists the topics and their open PRs.

## BH-10687: the backlog in batches

The backlog wave writes one file per batch (one PR per batch), never an edit
of another batch's file: `bh-10687.b001.txt`, `bh-10687.b002.txt`, ...
`bh-10687.txt` stays empty as the wave's marker.

A batch line is a topic (as above), or a GROUP line:

    <target> <topic> [<topic>...]

which runs `bin/suite-fold.sh fold <target> --with <topic> ... --allow-exit
--allow-spec-refs --rewrite-comment-refs`:
the members of every named exact topic fold into `tests/<target>-test.sh`.
The planner names targets `<group>-fold-<nn>`, where the group is the topic
text before its first `-`.

The three flags widen what folds (see the `bin/suite-fold.sh` header):

- `--allow-exit`: a member with a column-0 `exit` folds; its block is a subshell.
- `--allow-spec-refs`: a name in a frozen plan under `.harness/specs/` is a
  record, not a placement. The plan is not edited.
- `--rewrite-comment-refs`: a file that names the member only as
  `tests/<member>` on comment lines is not a placement; the fold rewrites
  those comments to the target (`REF  ` lines in the report).

`config/suite-fold.registries.tsv` also rewrites `docs/notes/*.md`, the
verification-map sources and the sorted hub allowlist
(`tests/fixtures/suite-hub-allowlist.txt`, mode `rewrite-sorted`). A file the
fold would edit that an open PR changes skips the member.

Next batch, from a clean tree on current main:

    gh pr list -R <owner>/<repo> --state open --limit 300 --json number,files > /tmp/prs.json
    gh variable get CI_QUARANTINE -R <owner>/<repo> > /tmp/q   # unreadable: `: > /tmp/q` and say so in the PR
    bin/ci-durations.sh fetch --out /tmp/dur.tsv
    bin/suite-fold-batch.sh plan --next --write --prs /tmp/prs.json --quarantine /tmp/q
    git add config/suite-fold.d && git commit -m "suite-fold batch file"
    HARNESS_TEST_SANDBOX=1 bin/suite-fold-batch.sh run config/suite-fold.d/bh-10687.b<NNN>.txt --write \
      --prs /tmp/prs.json --quarantine /tmp/q --durations /tmp/dur.tsv

`plan --next` needs `--quarantine`: with no list every member skips as
`quarantine-unread` and no chunk is taken. `run` runs the members, so as root
on a box with a live harness it needs `HARNESS_TEST_SANDBOX=1`
(`tests/lib/scratch.sh`); without it every member stops at once and `run`
refuses `vacuous-base`. A pass line is a line with the word `PASS` or `ok`;
a member that prints only `N passed` summaries is compared by exit code.
`run` refuses a dirty tree, so commit the batch file before it. Its report
(suite counts, pass-line counts, moved bytes, runner-minutes, REG, REF and
TEST-CHANGE lines) goes in the PR body. The caps are knobs in
`catalog/lanes.d/_lib.suite-fold-batch.json`.
