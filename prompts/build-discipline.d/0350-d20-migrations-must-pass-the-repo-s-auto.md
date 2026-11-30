applies: worker/** **/*.sql prisma/** app/** src/** **/*.ts **/*.js **/*.mjs supabase/** migrations/** scripts/migrations/**
- **D20 Migrations must pass the repo's auto-apply classifier** — no DROP or destructive statement even as a "defensive no-op"; one refused statement blocks the file and ships code without its column.
