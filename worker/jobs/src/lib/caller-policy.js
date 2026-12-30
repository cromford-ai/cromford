// SEAM (BH-11974). Owner: BH-11975 (the legacy report slice of BH-11954). index.js and
// lib/caller.js already call both, so that slice edits this file only.

// index.js calls this when a request came in on the old bearer (HARNESS_SECRET)
// to a pending family, or to an unmarked route whose rule it does not meet.
// Placeholder: records nothing.
export function noteLegacy(_ctx, _caller, _family) {}

// verifyCaller asks this last, for a token whose signature, claims and expiry
// are good. Placeholder: nothing is revoked.
export async function tokenRevoked(_env, _claims) { return false; }
