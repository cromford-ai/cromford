export default [
  // BH-9473: the PROJECT ACCOUNTS writes of claude_auth.<p> and runner_lock.<p>.
  // They change billing and vendor routing, so the worker takes them only with
  // a person's proof. `boxOps` sends the BH-9262 owner proof for an
  // Access-verified identity. The worker route PUT /api/settings/owner admits
  // those two prefixes only; every other knob stays on PUT `settings`, which
  // carries no owner proof.
  { method: 'PUT', path: 'settings/owner', body: ['key', 'value', 'note', 'reason'], boxOps: true }
];
