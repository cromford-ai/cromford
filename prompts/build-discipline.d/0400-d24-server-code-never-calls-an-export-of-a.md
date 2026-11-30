applies: **/*.tsx **/*.jsx **/*.css app/** components/** console-ui/** src/app/** src/components/**
- **D24 Server code never calls an export of a `"use client"` module** — client exports render as components or pass as props; shared helpers live in a shared non-client module.

