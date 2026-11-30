applies: worker/** **/*.sql prisma/** app/** src/** **/*.ts **/*.js **/*.mjs supabase/** migrations/** scripts/migrations/**
- **D18 Every create path gets its delete/re-run story:** new child tables join existing delete transactions; re-runs clean stale artifacts from prior wider runs; vendor-mirror rows tombstone (keep raw snapshot), never hard-delete owned mirror data.
