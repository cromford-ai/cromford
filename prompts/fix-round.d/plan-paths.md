If this round writes a suite that stubs a `bin/` hub script (for example `cat > "$H/bin/agent-call.sh"`), the suite carries one `# hub-load: <reason>` line.

If this round adds or changes a path, add that path to the plan's `## Files to touch`. If this round changes a test of another ticket, also add the `## Tests that must change` line and the `TEST-CHANGE:` lines in the plan and in the PR body.
