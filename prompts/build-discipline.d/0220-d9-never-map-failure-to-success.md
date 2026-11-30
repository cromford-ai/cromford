applies: always
- **D9 Never map failure to success.** Check `res.ok` and the specific result fields before acting; CLIs/verifiers aggregate failures and exit nonzero; a caught error surfaces in status — never a recorded SUCCESS, never a success counter bumped on an error path.
