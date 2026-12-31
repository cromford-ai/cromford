# A suite scans a script's source closure once (BH-12118)

Doc: OPERATING

## What was wrong

Mr Red found two suites red on plain main `96019ce75c3b`.

- `tests/lead-part-review.bh-8533-test.sh` ran longer than its time limit (rc 124) in 1 of 2 runs. Its `setup` calls `scratch_install_closure bin/lead-review.sh` before each case. Each call read about 307 files line by line to find the list again, 13.8 s of CPU per call. Almost every call then had nothing to copy.
- `tests/project-literals-guard.bh-10668-test.sh` counted 200 literals against a ceiling of 199. `40b5bfc9d` (PR #12031) already removed the extra line on main. This change does nothing for it.

## What changed

`scratch_install_closure` (`tests/lib/scratch.sh`) keeps each script's list for the life of the shell that called it. A second install of the same script does no scan. It still checks each file, so a removed file comes back and a stub stays.

- A list from `SCRATCH_CLOSURE_REPO` is never kept, because a suite edits its synthetic repo.
- A failed list is not kept.
- A call in a subshell, `$(scratch_install_closure ...)`, can use a list that the parent has. A list that it finds itself is lost with the subshell.

No time limit, case or assertion changed.

## Numbers

- `bin/lib/gh-token-live.sh`, two installs in one process: 9 scans then 18 before, 9 then 9 after.
- `tests/lead-part-review.bh-8533-test.sh` after the change, on the build box: PASS=159 FAIL=0, 179 s of CPU (user 97.8 s, sys 81.5 s), 218 s of wall time. The whole suite was not timed on that box before the change. Its last CI duration before the change was 506.7 s. The CI time after the change is not known until the next `ci-durations-next` row.
