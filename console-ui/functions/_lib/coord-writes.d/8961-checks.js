export default [
  // BH-8961: the MCP run_check tool. Queue one command for a pool box: a
  // project, a ref and one command line. The jobs worker validates every field
  // against its settings rows; here the text fields must be strings and
  // cpus/timeout_s integers, or they are dropped. The actor is stamped by the
  // proxy. checks/claim, checks/<id>/heartbeat, /requeue and /result belong to
  // the box lane (the bearer) and stay 405 from a browser. check_result is
  // GET checks/<id>, which passes as every GET does.
  { method: 'POST', path: 'checks', body: ['project', 'ref', 'command', 'cpus', 'timeout_s'], ok: checkField }
];

function checkField(k, v) {
  if (k === 'cpus' || k === 'timeout_s') return Number.isInteger(v);
  return typeof v === 'string';
}
