applies: worker/** **/*.sql prisma/** app/** src/** **/*.ts **/*.js **/*.mjs supabase/** migrations/** scripts/migrations/**
- **D16 Idempotency keys bind to payload; terminal ops are retryable.** Replayed key + different payload = 409; a retried finalize returns the same sealed result; multi-write sequences are transactional — no partial-failure half-states.
