applies: always
- **D13 Status copy must be true in every state that renders it** — "nothing to write", "pending", counts: if a failure path or sibling code path can render the string while it's false, the string is a bug.

