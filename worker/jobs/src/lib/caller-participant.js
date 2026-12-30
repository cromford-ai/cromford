// SEAM (BH-11974). Owner: BH-11975 (the outside machines slice of BH-11954). callerOf asks this for a
// bearer that is neither a caller token nor HARNESS_SECRET, so that slice
// edits this file only.

// The participant's {kind: "participant", name, projects, job}, or null (401).
// Placeholder: no participant is a caller yet.
export async function participantCaller(_req, _env, _t) { return null; }
