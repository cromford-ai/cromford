applies: always
- **D6 Record true exit codes.** Never pipe a verification command through `tail`/`head`/`grep` and then claim it passed — the unpiped exit code is the claim. Fabricated or synthesized red.txt output is a firing offense for a build.
