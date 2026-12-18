# Add a nightly digest summary step

The nightly digest script should end with a short summary of the day's builds,
written by the model the lane is configured to use. Add a `summarize` step to
`bin/nightly-digest.sh` that calls the agent once with the collected lines.

Acceptance: the digest ends with a "Summary" section; no new knob is needed.
