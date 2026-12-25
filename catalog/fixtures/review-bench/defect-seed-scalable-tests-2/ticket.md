# Test the digest summary step

Add a suite for the digest `summarize` step: it must add a "Summary" section
to the digest. The suite runs in the PR path. agent-call.sh is the seam;
AGENT_CALL lets a test put a fake in its place.
