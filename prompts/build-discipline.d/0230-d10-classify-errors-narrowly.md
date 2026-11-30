applies: always
- **D10 Classify errors narrowly.** A blanket catch must not report a specific expected state ("migration required", "scanned PDF"); match exact codes/fields, log the rest with their real classification (err.name/status), rethrow or surface.
