// BH-9958 (BH-9924.10): the two reads of the FLOW section on /p/<project>.
// The jobs worker serves GET /api/flow-agent/panel and /api/flow-agent/actions
// (worker/jobs/src/routes/flow-agent-panel.js). The console reaches them
// through the coord GET passthrough (/api/coord/<rest> -> /api/<rest>).
// api.js stays untouched, so this file carries its own GET with the same auth
// rule as unblock-api.js: a 403, or a 404 whose body says unauthorized, is an
// AuthError (useApi turns that into the sign-in screen); any other non-2xx is
// an Error with the worker's `error`, .status and .body. No token, no cache.

import { AuthError } from '../api.js';

async function get(path) {
  let res;
  try {
    res = await fetch(path, { method: 'GET', credentials: 'same-origin' });
  } catch {
    throw new Error('network unreachable');
  }
  let body = null;
  const text = await res.text();
  if (text) {
    try { body = JSON.parse(text); } catch { body = null; }
  }
  if (res.status === 403 || (res.status === 404 && body && body.error === 'unauthorized')) {
    throw new AuthError();
  }
  if (!res.ok) {
    const err = new Error(body && body.error ? String(body.error) : `http_${res.status}`);
    err.status = res.status;
    err.body = body;
    throw err;
  }
  if (body === null) throw new Error('bad response');
  return body;
}

// {project, rows:[{project, ticket_key, cause_code, since, episode, evidence,
//   seen_at, last_action, last_outcome, last_at, last_code, saved_min_est}],
//   limit, truncated, as_of}
export const flowPanel = (project) =>
  get(`/api/coord/flow-agent/panel?project=${encodeURIComponent(project)}`);

// {project, ticket, rows:[{id, code, action, outcome, before_state,
//   after_state, detail, created_at, updated_at}], limit}, newest first
export const flowActions = (project, ticket) =>
  get(`/api/coord/flow-agent/actions?project=${encodeURIComponent(project)}&ticket=${encodeURIComponent(ticket)}`);
