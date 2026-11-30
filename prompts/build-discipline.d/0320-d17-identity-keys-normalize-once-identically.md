applies: worker/** **/*.sql prisma/** app/** src/** **/*.ts **/*.js **/*.mjs supabase/** migrations/** scripts/migrations/**
- **D17 Identity keys normalize once, identically, everywhere** (trim/lowercase at write, lookup, and match); add an inverse-case test per identity lookup; duplicate normalized keys refuse, never pick one.
