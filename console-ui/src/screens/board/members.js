// board/members — the people on one project's hosted product board
// (BH-8920, BH-7913.3), at /board/:project/members. Entry point: the BOARD
// MEMBERS link on /p/<project> (screens/Project.js).
//
// Reads: GET /me and GET /members, in parallel (Promise.all), through the
// same-origin proxy (lib/board-members-api.js). A skeleton shows until both
// answer. The list is bounded by the worker's page cap
// (hosted_board.members_page_max); `truncated` is shown.
//
// An owner (or the operator) sees the invite form, a role select per row and
// REVOKE, which asks through the in-app Modal. Every other role sees the same
// table, read only. The name cell opens the row's detail in place.

import { useState, useEffect, useCallback, useRef } from 'preact/hooks';
import { html, Link } from '../../router.js';
import { PageHeadline } from '../../ui/line.js';
import { SortableTable } from '../../ui/SortableTable.js';
import { Skeleton, Empty } from '../../ui/primitives.js';
import { useConfirm } from '../../ui/Modal.js';
import { fmtNum } from '../../lib/format.js';
import { boardHref } from '../../lib/hosted-board.js';
import {
  getMe, listMembers, inviteMember, setMemberRole, revokeMember,
  MEMBER_ROLES, canManage, errorText, inviteErrorText, BoardApiError
} from '../../lib/board-members-api.js';

const STATUS_LABEL = { active: 'active', invited: 'invited', invite_expired: 'invite expired', revoked: 'revoked' };
// The lifecycle order, so STATUS sorts active, invited, expired, revoked.
const STATUS_RANK = { active: 0, invited: 1, invite_expired: 2, revoked: 3 };
const day = (iso) => (iso ? String(iso).slice(0, 10) : '—');
const FIELD = 'knob__input';

function loadErrorText(err) {
  if (err instanceof BoardApiError && err.status === 404) return 'This project has no product board.';
  if (err instanceof BoardApiError && (err.status === 401 || err.status === 403)) return errorText(err);
  return `Could not load the members: ${(err && err.message) || String(err)}`;
}

function InviteForm({ project, onInvited }) {
  const [f, setF] = useState({ email: '', displayName: '', role: 'member' });
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);
  const [result, setResult] = useState(null);
  const set = (k) => (e) => setF((prev) => ({ ...prev, [k]: e.target.value }));

  const submit = async (e) => {
    if (e && e.preventDefault) e.preventDefault();
    if (busy) return;
    setBusy(true);
    setError(null);
    setResult(null);
    try {
      const out = await inviteMember(project, { email: f.email.trim(), displayName: f.displayName.trim(), role: f.role });
      setResult({ ...out, email: f.email.trim() });
      setF({ email: '', displayName: '', role: f.role });
      onInvited();
    } catch (err) {
      setError(inviteErrorText(err));
    } finally {
      setBusy(false);
    }
  };

  return html`
    <form class="members__invite" data-testid="invite-form" onSubmit=${submit}
      style="display:flex;flex-wrap:wrap;gap:8px;align-items:flex-end;margin:12px 0">
      <label style="display:flex;flex-direction:column;gap:4px;flex:1 1 220px;min-width:0">
        <span>Email</span>
        <input class=${FIELD} type="email" name="email" autocomplete="off" required
          value=${f.email} onInput=${set('email')}/>
      </label>
      <label style="display:flex;flex-direction:column;gap:4px;flex:1 1 160px;min-width:0">
        <span>Display name (optional)</span>
        <input class=${FIELD} type="text" name="displayName" autocomplete="off"
          value=${f.displayName} onInput=${set('displayName')}/>
      </label>
      <label style="display:flex;flex-direction:column;gap:4px;flex:0 1 120px">
        <span>Role</span>
        <select class=${FIELD} name="role" value=${f.role} onChange=${set('role')}>
          ${MEMBER_ROLES.map((r) => html`<option key=${r} value=${r}>${r}</option>`)}
        </select>
      </label>
      <button class="btn btn--primary" type="submit" disabled=${busy}>${busy ? 'INVITING…' : 'INVITE'}</button>
      ${error ? html`<p class="banner" role="alert" data-testid="invite-error" style="flex-basis:100%;margin:0">${error}</p>` : null}
      ${result ? html`<div data-testid="invite-result" style="flex-basis:100%">
        ${result.mail === 'sent'
          ? html`<span>Invite sent to ${result.email}.</span>`
          : html`<span>Invite saved. The mail was not sent (${result.mail}). Copy this link and send it yourself:</span>
            <input class=${FIELD} style="width:100%;margin-top:4px" type="text" readonly data-testid="invite-link"
              value=${result.inviteUrl || ''} onFocus=${(e) => e.target.select && e.target.select()}/>`}
      </div>` : null}
    </form>`;
}

function MemberDetail({ m }) {
  const line = (label, value) => html`<div><span style="opacity:.7">${label}: </span>${value}</div>`;
  return html`<div data-testid="member-detail" style="display:grid;gap:4px;padding:4px 0">
    ${line('member id', m.id)}
    ${line('kind', m.kind)}
    ${line('email', m.email || '—')}
    ${line('invited by', m.invitedBy || '—')}
    ${line('invited', day(m.invitedAt))}
    ${line('joined', day(m.acceptedAt))}
    ${line('revoked', day(m.revokedAt))}
    ${m.invite ? line('invite expires', day(m.invite.expiresAt)) : null}
    ${m.invite ? line('invite mail', m.invite.mailStatus || '—') : null}
  </div>`;
}

export function BoardMembersScreen({ project }) {
  const [state, setState] = useState({ loading: true, me: null, members: [], truncated: false, error: null });
  const [actionError, setActionError] = useState(null);
  const [openId, setOpenId] = useState(null);
  const [dialog, ask] = useConfirm();

  // Request versioning: only the newest load writes state, so a reload after
  // an invite never loses to an older answer, and a project change drops the
  // previous project's answer.
  const seq = useRef(0);
  const load = useCallback(async () => {
    const n = ++seq.current;
    try {
      const [me, list] = await Promise.all([getMe(project), listMembers(project)]);
      if (n !== seq.current) return;
      setState({ loading: false, me, members: (list && list.members) || [], truncated: Boolean(list && list.truncated), error: null });
    } catch (err) {
      if (n !== seq.current) return;
      setState((s) => ({ ...s, loading: false, error: err }));
    }
  }, [project]);

  useEffect(() => {
    setState({ loading: true, me: null, members: [], truncated: false, error: null });
    load();
  }, [load]);

  const replaceRow = (row) => {
    if (!row || !row.id) return;
    setState((s) => ({ ...s, members: s.members.map((m) => (m.id === row.id ? { ...m, ...row } : m)) }));
  };

  const changeRole = async (m, role) => {
    if (role === m.role) return;
    setActionError(null);
    try {
      replaceRow(await setMemberRole(project, m.id, role));
    } catch (err) {
      setActionError(errorText(err));
    }
  };

  const revoke = async (m) => {
    const ok = await ask({
      title: 'REVOKE MEMBER',
      body: `${m.displayName} (${m.email || m.id}) loses access to the ${project} board. Their sessions and pending invites end now.`,
      confirmLabel: 'REVOKE',
      tone: 'danger'
    });
    if (!ok) return;
    setActionError(null);
    try {
      replaceRow(await revokeMember(project, m.id));
    } catch (err) {
      setActionError(errorText(err));
    }
  };

  const role = state.me && state.me.role;
  const manage = canManage(role);

  // BH-8921: an agent row comes from settings row hosted_board_agents.<project>,
  // so this screen shows it and does not change it.
  const columns = [
    { key: 'name', label: 'NAME', sort: (m) => m.displayName,
      cell: (m) => html`<button type="button" class="cell-name" data-testid="member-name"
        aria-expanded=${openId === m.id ? 'true' : 'false'}
        style="background:none;border:0;padding:0;color:inherit;cursor:pointer;text-decoration:underline;font:inherit"
        onClick=${() => setOpenId(openId === m.id ? null : m.id)}>${m.displayName}</button>` },
    { key: 'email', label: 'EMAIL', sort: (m) => m.email, cell: (m) => m.email || (m.kind === 'agent' ? 'agent' : '—') },
    { key: 'role', label: 'ROLE', sort: (m) => m.role,
      cell: (m) => (manage && m.kind !== 'agent' && m.status !== 'revoked'
        ? html`<select class=${FIELD} data-testid="role-select" aria-label=${`role of ${m.displayName}`}
            value=${m.role} onChange=${(e) => changeRole(m, e.target.value)}>
            ${MEMBER_ROLES.map((r) => html`<option key=${r} value=${r}>${r}</option>`)}
          </select>`
        : m.role) },
    { key: 'status', label: 'STATUS', sort: (m) => STATUS_RANK[m.status] ?? 9,
      cell: (m) => html`<span data-testid="member-status">${STATUS_LABEL[m.status] || m.status}</span>` },
    { key: 'invitedAt', label: 'INVITED', sort: (m) => m.invitedAt, cell: (m) => day(m.invitedAt) },
    { key: 'acceptedAt', label: 'JOINED', sort: (m) => m.acceptedAt, cell: (m) => day(m.acceptedAt) },
  ];
  if (manage) {
    columns.push({ key: 'actions', label: 'ACTIONS', sort: null,
      cell: (m) => (m.kind === 'agent' || m.status === 'revoked' ? '' : html`<button type="button" class="btn btn--sm btn--danger" onClick=${() => revoke(m)}>REVOKE</button>`) });
  }

  let body;
  if (state.loading) {
    body = html`<${Skeleton} rows=${4}/>`;
  } else if (state.error) {
    body = html`<div class="banner" role="alert">
      <span>${loadErrorText(state.error)}</span>
      ${state.error instanceof BoardApiError && state.error.status === 404 ? null
        : html` <button class="btn btn--sm" type="button" onClick=${() => { setState((s) => ({ ...s, loading: true, error: null })); load(); }}>RETRY</button>`}
    </div>`;
  } else {
    body = html`
      ${manage
        ? html`<${InviteForm} project=${project} onInvited=${load}/>`
        : html`<p data-testid="members-role-note">Your role on this board is ${role || 'unknown'}. Only an owner can invite or change members.</p>`}
      ${actionError ? html`<p class="banner" role="alert" data-testid="action-error">${actionError}</p>` : null}
      <${SortableTable} columns=${columns} rows=${state.members} rowKey=${(m) => m.id}
        expand=${(m) => (m.id === openId ? { id: `member-${m.id}`, body: html`<${MemberDetail} m=${m}/>` } : null)}
        empty=${html`<${Empty} title="No members yet." note=${manage ? 'Invite someone with the form above.' : 'An owner invites people to this board.'}/>`}/>
      ${state.truncated ? html`<p>Showing the first ${fmtNum(state.members.length)} members.</p>` : null}`;
  }

  return html`
    <div class="page">
      <${Link} to=${state.me && state.me.member ? boardHref(project) : `/p/${encodeURIComponent(project)}`} class="crumb">← ${project}<//>
      <${PageHeadline} chip="Board members" line1=${`${project} board members.`}
        lede="The people on this project's product board and what each one may do."/>
      ${body}
      ${dialog}
    </div>`;
}
