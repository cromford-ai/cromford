// Cloudflare Pages Function: /api/hosted-board/* -> the harness-jobs worker's
// hosted Board API (BH-8919, BH-7913 wave 2; docs/HOSTED-BOARD.md).
//
// The hosted routes refuse HARNESS_SECRET (worker/jobs/src/lib/hosted-board.js
// authHostedBoard), so the coord proxy cannot carry these calls. This function
// sends the OPERATOR token instead: one `hosted-board-token issue --operator`
// token, held in this Pages project's env and never sent to the browser.
//
// The rules, in order. Each refusal sends no upstream call.
//   1. The path is /api/hosted-board/<project>/<rest>, <project> matching
//      PROJECT_RE and no empty, `.` or `..` segment. Else 404.
//   2. GET and POST only. Else 405.
//   3. A write with a `dashqa` cookie is 403 (readOnlyRefusal). A read from a
//      QA-only session (qaOnly) is 403 too: the operator token opens every
//      project, and the coord proxy's QA policy (functions/_lib/qa-read-policy.js)
//      allows a QA session no route that is not on its list.
//   4. The session check is the console worker's own probe (signedIn): not
//      200 is 403 {error:"unauthorized"}, the shape src/api.js reads as an
//      AuthError. Every request probes; nothing is cached.
//   5. No HOSTED_BOARD_OPERATOR_TOKEN: 503 that names the variable.
//   6. A POST needs an Idempotency-Key matching IDEMPOTENCY_KEY_RE (the coord
//      proxy's regex): every console write is keyed. Else 400 idempotency_key.
//   7. Forward: the same path and query, Authorization Bearer <operator token>,
//      content-type, the key, the body unchanged. Never the browser's cookie or
//      Authorization header. The upstream status and body come back as they
//      are; the root middleware adds no-store.
//
// Env (Pages project -> Settings -> Environment variables, production and preview):
//   HOSTED_BOARD_OPERATOR_TOKEN — the token `bin/jobs-client.sh hosted-board-token
//   issue --operator` prints.
import { readOnlyRefusal, qaOnly } from '../../_lib/qa-session.js';
import { signedIn } from '../../_lib/board-commands.js';

const JOBS = 'https://harness-jobs.operator.workers.dev';
const PREFIX = '/api/hosted-board/';
const PROJECT_RE = /^[a-z0-9][a-z0-9-]{0,62}$/;
const IDEMPOTENCY_KEY_RE = /^[A-Za-z0-9._:-]{8,128}$/;

const answer = (status, body) => new Response(JSON.stringify(body), {
  status, headers: { 'content-type': 'application/json' }
});

function decoded(s) {
  try { return decodeURIComponent(s); } catch { return null; }
}

// The path after the prefix as segments, or null when it is not
// <project>/<rest...> with a valid project and only plain segments. The
// router's params and the URL must agree, so a segment the URL parser folded
// and one it did not are both checked.
function segmentsOf(url, params) {
  if (!url.pathname.startsWith(PREFIX)) return null;
  const fromUrl = url.pathname.slice(PREFIX.length).split('/');
  const fromParams = Array.isArray(params && params.path) ? params.path : null;
  for (const segs of [fromUrl, fromParams]) {
    if (segs === null) continue;
    if (segs.length < 2) return null;
    for (const s of segs) {
      const d = decoded(s);
      if (!d || d === '.' || d === '..' || d.includes('/')) return null;
    }
    if (!PROJECT_RE.test(segs[0])) return null;
  }
  if (fromParams && fromParams.join('/') !== fromUrl.map(decoded).join('/')) return null;
  return fromUrl;
}

export async function onRequest(context) {
  const { request, env, params } = context;
  const url = new URL(request.url);
  const method = String(request.method || 'GET').toUpperCase();

  if (!segmentsOf(url, params)) return answer(404, { error: 'not a hosted-board path' });
  if (method !== 'GET' && method !== 'POST') return answer(405, { error: `method ${method} not allowed on ${PREFIX}` });

  const qaRefused = readOnlyRefusal(request);
  if (qaRefused) return qaRefused;
  if (qaOnly(request.headers.get('cookie'))) return answer(403, { error: 'not available to a QA session' });

  if (!(await signedIn({ cookie: request.headers.get('cookie') || '' }))) {
    return answer(403, { error: 'unauthorized' });
  }

  const token = env && env.HOSTED_BOARD_OPERATOR_TOKEN;
  if (!token) return answer(503, { error: 'hosted board not configured: HOSTED_BOARD_OPERATOR_TOKEN' });

  const headers = { authorization: `Bearer ${token}` };
  const type = request.headers.get('content-type');
  if (type) headers['content-type'] = type;
  let body;
  if (method === 'POST') {
    const key = request.headers.get('idempotency-key') || '';
    if (!IDEMPOTENCY_KEY_RE.test(key)) return answer(400, { error: 'idempotency_key' });
    headers['idempotency-key'] = key;
    body = await request.text();
  }

  let res;
  try {
    res = await fetch(JOBS + url.pathname + url.search, { method, headers, body, redirect: 'manual' });
  } catch {
    return answer(502, { error: 'harness-jobs unreachable' });
  }
  // A new Response with only the content type: no upstream header reaches the browser.
  return new Response(await res.text(), {
    status: res.status,
    headers: { 'content-type': res.headers.get('content-type') || 'application/json' }
  });
}
