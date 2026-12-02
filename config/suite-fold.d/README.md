# config/suite-fold.d/ — fold batches (BH-10665)

One file per later wave of BH-10665, named by that wave's ticket key:
`bh-10686.txt`, `bh-10687.txt`, `bh-10688.txt`, `bh-10689.txt`. BH-10685
(wave 1) ships them empty and folds nothing.

Format: one topic per line, the name before the ticket key in
`tests/<topic>.bh-<n>-test.sh`. A line that starts with `#` is a comment.
Blank lines are skipped. The later waves read these files and run
`bin/suite-fold.sh fold <topic> --write` for each topic. `bin/suite-fold.sh plan`
lists the topics and their open PRs.
