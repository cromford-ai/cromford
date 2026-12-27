// BH-8920 (BH-7913.3): the console's calls to the members routes of a hosted
// product board, through the same-origin proxy /api/hosted-board/*
// (functions/api/hosted-board/[[path]].js). The proxy picks the credential:
// the operator's dash cookie becomes the operator token, or a member's hbm
// cookie goes through alone.
//
// This module has its own fetch on purpose. It never fires
// `dash:unauthorized`, so a member error (401, 403) never shows the
// operator's NOT SIGNED IN screen. Doc: docs/HOSTED-BOARD-MEMBERS.md.

import { newIdemKey } from './hosted-board.js';

const base = (project) => `/api/hosted-board/${encodeURIComponent(project)}`;

// An answer that is not 2xx. `status` is the HTTP status, `body` the parsed
// JSON answer (or null), so a screen can read `error`, `role` and `need`.
export class BoardApiError extends Error {
  constructor(status, body) {
    super((body && typeof body.error === 'string' && body.error) || `HTTP ${status}`);
    this.status = status;
    this.body = body;
  }
}

// Every POST carries an Idempotency-Key: the proxy refuses an operator write
// without one. One call is one user action, so each call makes its own key.
async function call(url, { method = 'GET', body } = {}) {
  const init = { method, credentials: 'same-origin', headers: { accept: 'application/json' } };
  if (method === 'POST') init.headers['Idempotency-Key'] = newIdemKey();
  if (body !== undefined) {
    init.headers['content-type'] = 'application/json';
    init.body = JSON.stringify(body);
  }
  const res = await fetch(url, init);
  const raw = await res.text();
  let data = null;
  try { data = raw ? JSON.parse(raw) : null; } catch { data = null; }
  if (!res.ok) throw new BoardApiError(res.status, data);
  return data;
}

export const getMe = (project) => call(`${base(project)}/me`);
export const listMembers = (project) => call(`${base(project)}/members`);
export const inviteMember = (project, { email, displayName, role }) =>
  call(`${base(project)}/members/invite`, { method: 'POST', body: { email, displayName, role } });
export const setMemberRole = (project, id, role) =>
  call(`${base(project)}/members/${encodeURIComponent(id)}/role`, { method: 'POST', body: { role } });
export const revokeMember = (project, id) =>
  call(`${base(project)}/members/${encodeURIComponent(id)}/revoke`, { method: 'POST' });
export const acceptInvite = (project, token) =>
  call(`${base(project)}/invites/accept`, { method: 'POST', body: { token } });

// The roles an invite or a role change can set (the worker refuses `system`).
export const MEMBER_ROLES = ['owner', 'member', 'viewer'];

// Who sees the invite form, the role selects and REVOKE. The operator token
// acts as owner on every project (worker/jobs/src/lib/hosted-board.js).
export const canManage = (role) => role === 'owner' || role === 'operator';

// The text for a failed member action. A 403 names the caller's role.
export function errorText(err) {
  if (err instanceof BoardApiError) {
    if (err.status === 403) return `Your role (${(err.body && err.body.role) || 'unknown'}) cannot do this.`;
    if (err.status === 401) return 'You are not signed in to this board.';
    if (err.status === 404 && err.body && err.body.error === 'no such member') return 'This member does not exist on this board.';
    if (err.status === 409 && err.body && err.body.error === 'member_revoked') return 'This member was revoked. Invite them again to give them a role.';
  }
  return `The request failed: ${(err && err.message) || String(err)}`;
}

// The inline text for an invite answer that is a 400 or a 409.
export function inviteErrorText(err) {
  const code = err instanceof BoardApiError && err.body ? err.body.error : null;
  if (code === 'email') return 'Enter a valid email address.';
  if (code === 'role') return 'Pick a role: owner, member or viewer.';
  if (code === 'displayName') return 'This display name is too long or reserved. Use another name.';
  if (code === 'invite_pending') {
    const until = err.body.expiresAt ? ` until ${String(err.body.expiresAt).slice(0, 10)}` : '';
    return `This email already has a pending invite${until}. If the link is lost, revoke them first, then invite them again.`;
  }
  if (code === 'already_member') return 'This person is already a member of this board. If they lost their sign-in, revoke them first, then invite them again.';
  return errorText(err);
}
