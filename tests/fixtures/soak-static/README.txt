Fixtures of tests/soak-static.bh-11760-test.sh (BH-11760).

They live here so the test file itself holds none of the text the static check
flags. bin/soak-gate.sh never selects a file under tests/fixtures/, and
soak_static_check returns 0 for one.

Group files (sleep.txt, fixed-id.txt, snapshot.txt, vendor.txt, escape.txt,
js.txt): one
case per line, three TAB-separated fields:
  <case id> TAB <expect> TAB <added line>
<expect> is `-` (no finding, rc 0) or the one class the line must flag (rc 1).
The test writes a 1-line header (`#!/bin/bash`, or `const t = 1;` for js.txt)
then the added line, so a hit is on line 2. A line that starts with `;` is a
comment.

Whole-file fixtures (<name>.base.txt is the base commit, <name>.pr.txt the PR):
  added-only   base has the sleep line; the PR adds a clean line, or removes it
  format       the PR adds the sleep line as line 3
  ghfake       `gh api` in a file that writes a fake gh
  ghfunc       `gh api` in a file that defines gh()
  multi        three hits on two lines
  new-x        the parent acceptance file: sleep on line 3, /tmp literal on line 4
