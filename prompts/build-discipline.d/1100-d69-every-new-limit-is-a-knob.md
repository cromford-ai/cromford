applies: always
- **D69 Every new limit is a knob.** Every new limit, rate, threshold, price, timeout, cap or `max_tokens` is a knob: a seed row in the project's settings or config table, plus a code fallback with a comment that names the row. Create the row in the same PR. A literal with no row or knob read is `[BLOCK hardcoded-knob]` in review. In one project, interview answers were cut at 1024 output tokens with no prod row, and four other calls had no DB key at all.

