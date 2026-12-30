// owner: BH-8919 (BH-7913 wave 2)
// The hosted Board API from the console: the calls of the `api` object and the
// one place each board path is built. api.js spreads hostedBoardApi, so the
// calls live here without editing api.js again.
//
// Every call goes to the same-origin proxy functions/api/hosted-board/[[path]].js,
// which adds the operator token. The worker routes are
// worker/jobs/src/routes/hosted-board.js (docs/BOARD-API-CONTRACT.md).
//
// Every POST carries an Idempotency-Key. The caller makes the key when the
// user action starts (newIdemKey) and sends the SAME key on a retry, so a double
// click or a retry after a network error is one write. A POST with no key is
// refused here and sends nothing (the proxy would answer 400).

export const HB_PREFIX = '/api/hosted-board/';

const enc = encodeURIComponent;
const base = (project) => `${HB_PREFIX}${enc(project)}`;

// The one literal form of each console path this wave adds.
export const boardHref = (project) => `/board/${enc(project)}`;
export const membersHref = (project) => `${boardHref(project)}/members`;
export const ticketHref = (project, key) => `/t/${enc(key)}?project=${enc(project)}`;

// A key that passes the proxy's ^[A-Za-z0-9._:-]{8,128}$.
export function newIdemKey() {
  const c = globalThis.crypto;
  if (c && typeof c.randomUUID === 'function') return `hb-${c.randomUUID()}`;
  const bytes = new Uint8Array(16);
  c.getRandomValues(bytes);
  return `hb-${[...bytes].map((b) => b.toString(16).padStart(2, '0')).join('')}`;
}

// The text of a role refusal (403 forbidden, from ROLE_RULES in the worker), or
// null for any other failure.
export const roleRefusal = (e) => (e && e.status === 403 && e.body && e.body.error === 'forbidden'
  ? `Your role (${e.body.role || 'unknown'}) cannot do this.` : null);

// The answer text of a refused write: the role on a 403, the 409
// `reason`, else the server error.
export function refusalText(e) {
  const refused = roleRefusal(e);
  if (refused) return refused;
  if (e && e.body && typeof e.body.reason === 'string' && e.body.reason) return e.body.reason;
  if (e && e.status === 400 && e.body && e.body.error) return `${e.body.error} is not valid`;
  return `failed: ${e && e.message ? e.message : String(e)}`;
}

// hostedBoardApi({get, request}) -> the hb* calls. `request(path, init)` is
// api.js's own request: it throws AuthError on a
// lost session (403), and Error with .status and
// .body on any other failure, so a 409 keeps its `reason` and
// a role refusal (403 forbidden) keeps its `role`.
export function hostedBoardApi({ get, request }) {
  const keyed = (path, payload, key) => {
    if (!key) return Promise.reject(new Error('a hosted-board write needs an idempotency key'));
    return request(path, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'Idempotency-Key': key },
      body: JSON.stringify(payload)
    });
  };
  const t = (project, id, verb) => `${base(project)}/tickets/${enc(id)}/${verb}`;
  return {
    hbBoards: (project) => get(`${base(project)}/boards`),
    hbTickets: (project, board, cursor) =>
      get(`${base(project)}/boards/${enc(board)}/tickets${cursor ? `?cursor=${enc(cursor)}` : ''}`),
    hbTicket: (project, key) => get(`${base(project)}/tickets/${enc(key)}`),
    hbCreate: (project, board, body, key) => keyed(`${base(project)}/boards/${enc(board)}/tickets`, body, key),
    hbComment: (project, id, body, key) => keyed(t(project, id, 'comments'), { body }, key),
    hbMove: (project, id, toStatus, key) => keyed(t(project, id, 'move'), { toStatus }, key),
    hbTurn: (project, id, to, key) => keyed(t(project, id, 'turn'), { to }, key),
    // assignee {kind, id}, or null to unassign (the wave 1 clear shape).
    hbAssign: (project, id, assignee, key) =>
      keyed(t(project, id, 'assign'), assignee ? { kind: assignee.kind, id: assignee.id } : { kind: null, id: null }, key),
    // BH-8922: the board becomes the owner of a mirrored project, one way.
    hbAdopt: (project, key) => keyed(`${base(project)}/adopt`, {}, key)
  };
}

// ── The board list (T3, T4): pure row helpers ─────────────────────────────
// boardRows(tickets) -> the list rows: the wave 1 ticket shape plus the cell
// labels and the sort values the table reads. A null assignee is
// "unassigned" and a null triageVerdict is "not assessed"; both sort last
// (lib/sort.js sinks a missing value in both directions).
export const HB_STATUSES = ['todo', 'in_progress', 'review', 'done', 'closed'];
export const HB_TURNS = ['team', 'client'];
export const FILTERS = Object.freeze({ status: 'all', turn: 'all', source: 'all', text: '' });

export const assigneeLabel = (a) => (a && a.kind ? `${a.kind}: ${a.id}` : null);

export function boardRows(tickets) {
  return (tickets || []).map((t) => {
    const ts = Date.parse(t.createdAt);
    return { ...t, assigneeText: assigneeLabel(t.assignee), createdTs: Number.isFinite(ts) ? ts : null };
  });
}

// The source values the loaded rows hold, sorted: the options of the source
// filter (a mirrored source shows only when a loaded row has it).
export const sourceOptions = (rows) => [...new Set((rows || []).map((r) => r.source).filter(Boolean))].sort();

// filterRows(rows, filters): "all" (or blank) passes every row; the text box
// matches the key or the title, any case.
export function filterRows(rows, f = FILTERS) {
  const want = (v) => v && v !== 'all';
  const text = String(f.text || '').trim().toLowerCase();
  return (rows || []).filter((r) =>
    (!want(f.status) || r.status === f.status) &&
    (!want(f.turn) || r.waitingOn === f.turn) &&
    (!want(f.source) || r.source === f.source) &&
    (!text || String(r.key || '').toLowerCase().includes(text) || String(r.title || '').toLowerCase().includes(text)));
}

// ── Hosted project detection (one rule, one place) ───────────────────────
// A project slug as the proxy accepts it (functions/api/hosted-board/[[path]].js).
export const HB_PROJECT_RE = /^[a-z0-9][a-z0-9-]{0,62}$/;
export const validProject = (p) => (typeof p === 'string' && HB_PROJECT_RE.test(p) ? p : null);

// isHostedProject(projectRow, connectionRow): true when the hosted board holds
// the project's tickets. That is a project mirrored into it or adopted by it
// (BH-8922), or one whose tracker adapter is `board`
// (worker/jobs/src/routes/connections.js adapterOf, the rule of
// bin/lib/tracker.sh) AND whose registry prefix is a hosted-board one. A
// missing row on either side is not hosted.
export function isHostedProject(projectRow, connectionRow) {
  if (!projectRow || !connectionRow) return false;
  if (connectionRow.mirror === 'on' || connectionRow.mirror === 'adopted') return true;
  if (connectionRow.adapter !== 'board') return false;
  const prefix = projectRow.board_api_prefix;
  return typeof prefix === 'string' && prefix.startsWith(HB_PREFIX);
}

// hostedProjectSet(projectsData, connectionsData) -> a Set of the hosted
// project names, or null when either read has not answered (or answered
// something that is not a list). null means "not known": Kanban then keeps
// the snapshot for every project, today's behaviour.
export function hostedProjectSet(projectsData, connectionsData) {
  const projects = projectsData && Array.isArray(projectsData.projects) ? projectsData.projects : null;
  const conns = connectionsData && Array.isArray(connectionsData.connections) ? connectionsData.connections : null;
  if (!projects || !conns) return null;
  const connOf = new Map(conns.map((c) => [c.project, c]));
  return new Set(projects.filter((p) => isHostedProject(p, connOf.get(p.project))).map((p) => p.project));
}

// useHostedProjects(api, useApi) -> hostedProjectSet of the two reads. The
// projects read and the connections read start in the same render, so they run
// in parallel. Neither polls. An error on either read gives null.
// The caller passes api and useApi: this module is imported by api.js, so it
// does not import api.js back.
export function useHostedProjects(api, useApi) {
  const projects = useApi(() => api.projects(), []);
  const conns = useApi(() => api.connections(), []);
  if (projects.error || conns.error) return null;
  return hostedProjectSet(projects.data, conns.data);
}
