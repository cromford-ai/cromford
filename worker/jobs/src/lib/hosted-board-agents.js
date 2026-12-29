// harness-jobs — the agent members of a hosted board (BH-8921, BH-7913 wave 4).
// Doc: docs/HOSTED-BOARD-AGENTS.md.
//
// THE ROW. settings `hosted_board_agents.<project>` holds a JSON list
// [{"id":"builder","role":"builder","name":"Builder"}]. It is the only way to
// add, change or remove an agent. No row, a blank row or []: no agents. A row
// that is not valid is not applied: the members stay as they are.
//
// THE MEMBERS are rows of hosted_board_members (BH-8920): kind 'agent', no
// email, id `agent:<project>:<handle>`. An agent has no session and no invite,
// and its role is in no entry of ROLE_RULES, so it opens nothing.
//
// THE ASSIGNEE of a ticket holds the handle (`builder`). The full member id is
// read too.

import { reservedName } from "./hosted-board.js";

export const AGENT_ROLES = new Set(["builder", "reviewer", "researcher"]);
export const BUILDER = "builder";
const HANDLE_RE = /^[a-z0-9][a-z0-9-]{0,31}$/;
const ROW_SQL = "SELECT value FROM settings WHERE key=?1";
// idx_hosted_board_members_list(project, invited_at, id).
export const AGENT_MEMBERS_SQL = "SELECT id, display_name, role, revoked_at FROM hosted_board_members WHERE project=?1 AND kind='agent'";

const memberId = (project, handle) => `agent:${project}:${handle}`;

// The agents of a row's value: [{handle, role, name}], or null when it is not valid.
export function parseAgents(value) {
  if (value === null || value === undefined || String(value).trim() === "") return [];
  let list;
  try {
    list = JSON.parse(value);
  } catch {
    return null;
  }
  if (!Array.isArray(list)) return null;
  const out = new Map();
  for (const a of list) {
    if (!a || typeof a !== "object" || typeof a.id !== "string" || !HANDLE_RE.test(a.id) || out.has(a.id)) return null;
    if (!AGENT_ROLES.has(a.role)) return null;
    const name = a.name === undefined ? a.id : a.name;
    if (typeof name !== "string" || name.trim() === "" || reservedName(name)) return null;
    out.set(a.id, { handle: a.id, role: a.role, name: name.trim() });
  }
  return [...out.values()];
}

// Each change is a pair in one batch: a guarded write, then its event row, only
// when that write changed a row. Two readers in a race write one event.
const UPSERT_SQL = `INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at, accepted_at, updated_at)
  VALUES (?1, ?2, 'agent', NULL, ?3, ?4, 'settings', ?5, ?5, ?5)
  ON CONFLICT(id) DO UPDATE SET display_name=excluded.display_name, role=excluded.role, revoked_at=NULL, updated_at=excluded.updated_at
  WHERE display_name<>excluded.display_name OR role<>excluded.role OR revoked_at IS NOT NULL`;
const REVOKE_SQL = "UPDATE hosted_board_members SET revoked_at=?3, updated_at=?3 WHERE id=?1 AND project=?2 AND revoked_at IS NULL";
const CHANGED_EVENT_SQL = `INSERT INTO hosted_board_events (project, ticket_id, kind, actor, payload, at)
  SELECT ?1, '', ?2, 'settings', ?3, ?4 WHERE changes() > 0`;

// The live agents of a project, [{handle, id, role, name}], and the statements
// that make the members equal to the row. Two reads in one batch, no write.
async function planAgents(env, project, t) {
  const [s, m] = await env.DB.batch([
    env.DB.prepare(ROW_SQL).bind(`hosted_board_agents.${project}`),
    env.DB.prepare(AGENT_MEMBERS_SQL).bind(project),
  ]);
  const have = new Map((m.results || []).map((r) => [r.id, r]));
  const want = parseAgents(s.results && s.results[0] ? s.results[0].value : null);
  if (want === null) {
    console.warn(`hosted-board: settings row hosted_board_agents.${project} is not valid; the agent members did not change`);
    const prefix = memberId(project, "");
    const agents = [...have.values()].filter((r) => r.revoked_at === null)
      .map((r) => ({ handle: r.id.slice(prefix.length), id: r.id, role: r.role, name: r.display_name }));
    return { agents, stmts: [] };
  }
  const live = want.map((a) => ({ ...a, id: memberId(project, a.handle) }));
  const stmts = [];
  const pair = (stmt, kind, payload) => stmts.push(stmt, env.DB.prepare(CHANGED_EVENT_SQL).bind(project, kind, JSON.stringify(payload), t));
  for (const a of live) {
    const r = have.get(a.id);
    if (r && r.revoked_at === null && r.role === a.role && r.display_name === a.name) continue;
    pair(env.DB.prepare(UPSERT_SQL).bind(a.id, project, a.name, a.role, t), "agent_set", { memberId: a.id, role: a.role, name: a.name });
  }
  const keep = new Set(live.map((a) => a.id));
  for (const r of have.values()) {
    if (r.revoked_at !== null || keep.has(r.id)) continue;
    pair(env.DB.prepare(REVOKE_SQL).bind(r.id, project, t), "agent_revoked", { memberId: r.id });
  }
  return { agents: live, stmts };
}

// The live agents, after the members are made equal to the row. It writes only a
// difference, and throws when a read or the write fails.
export async function agentsOf(env, project, t) {
  const { agents, stmts } = await planAgents(env, project, t);
  if (stmts.length) await env.DB.batch(stmts);
  return agents;
}

// The newest assign of one ticket and who made it (BH-12021).
// idx_hosted_board_events_ticket(project, ticket_id, at), read backwards.
export const LAST_ASSIGN_SQL = `SELECT e.actor, e.payload, e.at, m.kind AS member_kind FROM hosted_board_events e
  LEFT JOIN hosted_board_members m ON m.id = e.actor AND m.project = e.project
  WHERE e.project=?1 AND e.ticket_id=?2 AND e.kind='assigned' ORDER BY e.at DESC, e.id DESC LIMIT 1`;

// What the ticket read needs of the agents: { agents, assign, error }. It never
// throws, so a failed sync does not fail the read. A failed write keeps the
// agents of the row; a failed read gives none. `row` is the ticket row; the
// assign is read only for an agent assignee.
export async function ticketAgents(env, project, row, t) {
  const errors = [];
  const sync = async () => {
    let agents = [];
    try {
      const plan = await planAgents(env, project, t);
      agents = plan.agents;
      if (plan.stmts.length) await env.DB.batch(plan.stmts);
    } catch (e) {
      errors.push(e);
    }
    return agents;
  };
  const last = async () => {
    if (row.assignee_kind !== "agent") return null;
    try {
      return await env.DB.prepare(LAST_ASSIGN_SQL).bind(project, row.id).first();
    } catch (e) {
      errors.push(e);
      return null;
    }
  };
  const [agents, assign] = await Promise.all([sync(), last()]);
  if (errors.length) {
    console.warn(`hosted-board: the agents of ${project} did not sync for ticket ${row.id}: ${errors.map((e) => String(e && e.message)).join("; ")}`);
  }
  return { agents, assign, error: errors.length > 0 };
}

// The time of `assign` when a person made it and it names this assignee, else
// null. A person is the operator token or a person member of the project. The
// lane token ('system') and an unknown actor are not.
function personAssignAt(assign, assignee) {
  if (!assign || !(assign.actor === "operator" || assign.member_kind === "person")) return null;
  let p;
  try {
    p = JSON.parse(assign.payload);
  } catch {
    return null;
  }
  return p && p.kind === assignee.kind && p.id === assignee.id ? assign.at : null;
}

// What GET ticket adds, from ticketAgents: the role and name of an agent
// assignee that is a live member; assignTrigger when the project has a live
// builder agent; buildRequestedAt, the time a person assigned the builder that
// has the ticket; agentsError when a read or the sync failed. The readers are
// bin/triage-gate.sh, bin/gate-selfwrite.py and bin/triage-signal.py.
export function withAgents(ticket, { agents, assign, error }) {
  const out = { ...ticket };
  const a = ticket.assignee;
  if (a && a.kind === "agent") {
    const hit = agents.find((x) => x.handle === a.id || x.id === a.id);
    if (hit) out.assignee = { ...a, role: hit.role, name: hit.name };
    const at = hit && hit.role === BUILDER ? personAssignAt(assign, a) : null;
    if (at) out.buildRequestedAt = at;
  }
  if (error) out.agentsError = true;
  if (agents.some((x) => x.role === BUILDER)) out.assignTrigger = true;
  return out;
}

// True when the text mentions a live agent: `@handle`, any case, not inside a
// word or an address (ann@builder, @builder.io).
export function mentionsAgent(text, agents) {
  const live = new Set(agents.map((a) => a.handle));
  for (const m of text.matchAll(/(?<![\w@.-])@([a-z0-9][a-z0-9-]*)(?![\w@]|\.\w)/gi)) {
    if (live.has(m[1].toLowerCase())) return true;
  }
  return false;
}

// One wake per comment: the unique index (repo, kind, key, minute) of `wakes`
// is the once-ledger. The key is the ticket id, because the board diff that the
// tick reads (bin/gate-diff.sh) names an in-app ticket by its id. No registry
// row for the project: no wake.
export function mentionWakeStmt(env, project, ticketId, commentId, t) {
  return env.DB.prepare(`INSERT INTO wakes (repo, kind, key, event, minute, at)
    SELECT repo, 'issue', ?2, 'nudge:mention', ?3, ?4 FROM projects
    WHERE project=?1 AND board_api_prefix='/api/hosted-board/' || project
    ON CONFLICT(repo, kind, key, minute) DO NOTHING`).bind(project, ticketId, `nudge:mention:${commentId}`, t);
}
