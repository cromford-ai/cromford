// BH-10421 T4: the lane-starts report read. The jobs worker serves
// /api/lane-starts/report, reached through the coord GET passthrough
// (/api/coord/<rest> -> /api/<rest>; a GET needs no ROUTES row). api.js stays
// untouched, so this file carries its own GET with the same auth rule as
// lane-runs-api.js: a 403, or a 404 whose body says unauthorized, is an
// AuthError (useApi turns that into the sign-in screen); any other non-2xx is
// an Error carrying the worker's `error` and the status.

import { AuthError } from '../api.js';

async function get(path) {
  let res;
  try {
    res = await fetch(path, { credentials: 'same-origin' });
  } catch (e) {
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
    const err = new Error(body && body.error ? body.error : `http_${res.status}`);
    err.status = res.status;
    err.body = body;
    throw err;
  }
  if (body === null) throw new Error('bad response');
  return body;
}

// Today's (UTC) lane starts of one project, or of `day` (YYYY-MM-DD) when given.
export function laneStartsReport(project, day) {
  const q = [`project=${encodeURIComponent(project)}`];
  if (day) q.push(`day=${encodeURIComponent(day)}`);
  return get(`/api/coord/lane-starts/report?${q.join('&')}`);
}
