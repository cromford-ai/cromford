applies: always
- **D11 Absent ≠ zero ≠ approved ≠ unchanged.** No `?? 0` on missing money/state, no `Number("")`, no truthy-only guards on authz; empty/unparseable input aborts before any destructive write; reject out-of-range explicit user input — never clamp or silently fall back.
