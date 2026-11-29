// staff finding states — BH-9395: one row per finding, one state row per
// state change (schema.d/202611102131-bh-9395-staff-finding-states.sql).
//
// The claim route (staff-findings.js) calls the helpers below after a claim
// resolves to a row:
//   newFindingState  a 200 claim: close any open row a deleted finding left,
//                    then insert on/new. One batch.
//   repeatState      a 409 already_claimed claim. The OWNER's claim:
//                      open `on`, same severity  -> one UPDATE of
//                                                   last_checked_at (no row)
//                      open `on`, other severity -> close, insert on/severity
//                      open `off`                -> close, insert on/reopened
//                                                   (reopened: true, so the
//                                                   claim resets the seen count)
//                      no state row (a finding claimed before BH-9395)
//                                                -> insert on/new, opened_at =
//                                                   the finding's claimed_at
//                    Another agent's claim only moves last_checked_at of an
//                    open `on` row. It never changes a state.
// severity is a slug or null; null and null are the same (`severity IS ?`).
// A helper that throws is caught by the caller, which answers state
// "unrecorded" and leaves the claim answer as it was.
//
// POST /api/staff/findings/sweep {agent, tick_key, keep: [fp, ...]} clears
// every open `on` row of that agent whose fingerprint is not in keep: the row
// is closed (closed_by = tick_key) and an off/cleared row with the same
// severity is opened, in one batch. bin/staff.sh calls it only after a
// collector said its read was whole (bin/staff.sh step 7a). keep longer than
// the settings row staff.sweep.keep_max is 400, never a clamp. A replay of the
// same body clears 0: the rows it would clear are already off.

import { json, d1Guarded } from "../lib/http.js";

const AGENT_RE = /^[a-z][a-z0-9-]{1,39}$/;
// The tick_key rule of POST /api/staff/ticks (staff-activity.js KEY_RE).
const KEY_RE = /^[a-z0-9][a-z0-9:._-]{0,119}$/;
const FP_RE = /^[0-9a-f]{64}$/;
// Fallback of the settings row staff.sweep.keep_max (seeded 200).
const KEEP_MAX_DEFAULT = 200;
const KEEP_MAX_CEIL = 10000;

const agentOf = (v) => {
  if (typeof v !== "string") return null;
  const a = v.trim().toLowerCase();
  return AGENT_RE.test(a) ? a : null;
};
const bad = (field) => json(400, { error: field });

// Every statement is a constant; the tests EXPLAIN each one (S9).
export const SQL = {
  open: `SELECT id, state, severity, reason, opened_at, last_checked_at FROM staff_finding_states
          WHERE fingerprint=?1 AND closed_at IS NULL`,
  touchSame: `UPDATE staff_finding_states SET last_checked_at=?2
               WHERE fingerprint=?1 AND closed_at IS NULL AND state='on' AND severity IS ?3
               RETURNING state, severity, reason, opened_at, last_checked_at`,
  touchAny: `UPDATE staff_finding_states SET last_checked_at=?2
              WHERE fingerprint=?1 AND closed_at IS NULL AND state='on'
              RETURNING state, severity, reason, opened_at, last_checked_at`,
  close: `UPDATE staff_finding_states SET closed_at=?2, closed_by=?3 WHERE fingerprint=?1 AND closed_at IS NULL`,
  insert: `INSERT INTO staff_finding_states (fingerprint, agent, state, severity, reason, opened_at, last_checked_at)
           VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)`,
  sweepClose: `UPDATE staff_finding_states SET closed_at=?2, closed_by=?3
                WHERE agent=?1 AND closed_at IS NULL AND state='on'
                  AND fingerprint NOT IN (SELECT value FROM json_each(?4))`,
  // The rows this sweep closed, as off/cleared. The NOT EXISTS is one lookup
  // in the unique open index per closed row, so a replay in the same second
  // never writes a second open row.
  sweepInsert: `INSERT INTO staff_finding_states (fingerprint, agent, state, severity, reason, opened_at, last_checked_at, tick_key)
                SELECT c.fingerprint, c.agent, 'off', c.severity, 'cleared', ?2, ?2, ?3 FROM staff_finding_states c
                 WHERE c.closed_at=?2 AND c.closed_by=?3 AND c.agent=?1 AND c.state='on'
                   AND NOT EXISTS (SELECT 1 FROM staff_finding_states o WHERE o.fingerprint=c.fingerprint AND o.closed_at IS NULL)`,
  sweepRead: `SELECT fingerprint FROM staff_finding_states
               WHERE agent=?1 AND reason <> 'new' AND opened_at=?2 AND tick_key=?3 AND reason='cleared'
               ORDER BY opened_at, id`,
};

const stateOut = (r) => ({ state: r.state, severity: r.severity ?? null, reason: r.reason, opened_at: r.opened_at, last_checked_at: r.last_checked_at });

// transition(fp, agent, state, severity, reason, openedAt, t): close what is open,
// then insert the new span. One batch: D1 runs it as one transaction.
async function transition(env, fp, agent, state, severity, reason, openedAt, t) {
  await env.DB.batch([
    env.DB.prepare(SQL.close).bind(fp, t, "claim"),
    env.DB.prepare(SQL.insert).bind(fp, agent, state, severity, reason, openedAt, t),
  ]);
  return { state, severity, reason, opened_at: openedAt, last_checked_at: t };
}

export async function newFindingState(env, fp, owner, t, severity) {
  return { state: await transition(env, fp, owner, "on", severity, "new", t, t), reopened: false };
}

// repeatState(env, {fp, owner, caller, t, severity, claimedAt}) -> {state, reopened}
// state is the open row after the claim (null when another agent's claim
// found no open `on` row to touch).
export async function repeatState(env, { fp, owner, caller, t, severity, claimedAt }) {
  if (caller !== owner) {
    const r = await env.DB.prepare(SQL.touchAny).bind(fp, t).first();
    if (r) return { state: stateOut(r), reopened: false };
    const o = await env.DB.prepare(SQL.open).bind(fp).first();
    return { state: o ? stateOut(o) : null, reopened: false };
  }
  const r = await env.DB.prepare(SQL.touchSame).bind(fp, t, severity).first();
  if (r) return { state: stateOut(r), reopened: false };
  const o = await env.DB.prepare(SQL.open).bind(fp).first();
  if (!o) return { state: await transition(env, fp, owner, "on", severity, "new", claimedAt || t, t), reopened: false };
  if (o.state === "off") return { state: await transition(env, fp, owner, "on", severity, "reopened", t, t), reopened: true };
  return { state: await transition(env, fp, owner, "on", severity, "severity", t, t), reopened: false };
}

async function keepMax(env) {
  const row = await env.DB.prepare(`SELECT value FROM settings WHERE key='staff.sweep.keep_max'`).first();
  const v = row && typeof row.value === "string" ? row.value.trim() : "";
  if (!/^\d{1,5}$/.test(v)) return KEEP_MAX_DEFAULT;
  const n = Number(v);
  return n >= 1 && n <= KEEP_MAX_CEIL ? n : KEEP_MAX_DEFAULT;
}

export const routes = [
  // ── POST /api/staff/findings/sweep — clear what a whole read did not see ──
  [
    "POST", "/api/staff/findings/sweep",
    async ({ env, t, body }) => {
      const b = body && typeof body === "object" ? body : {};
      const name = agentOf(b.agent);
      if (name === null) return bad("agent");
      const key = typeof b.tick_key === "string" ? b.tick_key : "";
      if (!KEY_RE.test(key)) return bad("tick_key");
      if (!Array.isArray(b.keep) || !b.keep.every((f) => typeof f === "string" && FP_RE.test(f))) return bad("keep");
      return d1Guarded("staff_finding_states", async () => {
        if (b.keep.length > await keepMax(env)) return bad("keep");
        const agent = await env.DB.prepare(`SELECT name, status FROM staff_agents WHERE name=?1`).bind(name).first();
        if (!agent) return json(404, { error: "agent not found" });
        if (agent.status !== "active") return json(409, { error: "agent_not_active", status: agent.status });
        const keep = JSON.stringify([...new Set(b.keep)]);
        const res = await env.DB.batch([
          env.DB.prepare(SQL.sweepClose).bind(name, t, key, keep),
          env.DB.prepare(SQL.sweepInsert).bind(name, t, key),
          env.DB.prepare(SQL.sweepRead).bind(name, t, key),
        ]);
        // cleared is what THIS batch inserted. A replay in the same second
        // inserts 0, and its read would still find the first run's rows.
        const cleared = Number((res[1] && res[1].meta && res[1].meta.changes) || 0);
        const fps = cleared > 0 ? ((res[2] && res[2].results) || []).map((r) => r.fingerprint) : [];
        return json(200, { cleared, fingerprints: fps, as_of: t });
      });
    },
  ],
];
