applies: worker/** **/*.sql prisma/** app/** src/** **/*.ts **/*.js **/*.mjs supabase/** migrations/** scripts/migrations/**
- **D14 Authorization = role AND resolved identity AND row.** Null/blank caller id fails closed even for privileged roles; hiding a row in a list is not authorization — every mutation re-validates the target row; resolved scope reaches every query that renders data.
