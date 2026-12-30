// board/member-shell — the hosted board for a signed-in board MEMBER (BH-8920).
// A member has the `hbm` cookie and no operator `dash` cookie, so the App shell
// (which polls the fleet) would show NOT SIGNED IN. main.js mounts BoardEntry.
//
// BoardEntry: a page load on one of the three board pages below asks
// GET /api/hosted-board/<project>/me once. A member answer renders the page in
// MemberShell, which makes no operator call. Any other answer (the operator, no
// session, an error) renders the App, as before. Every other path renders the
// App at once with no read, and an App that is on screen stays on screen.
import { useState, useEffect } from 'preact/hooks';
import { html, Link, matchRoute, useRoute, useSearchParam, currentPath, currentSearch } from '../../router.js';
import { PageHeadline } from '../../ui/line.js';
import { Skeleton } from '../../ui/primitives.js';
import { ErrorBoundary } from '../../ui/ErrorBoundary.js';
import { getMe } from '../../lib/board-members-api.js';
import { boardHref, membersHref, validProject } from '../../lib/hosted-board.js';
import { BoardScreen } from '../Board.js';
import { BoardMembersScreen } from './members.js';
import { TicketActions } from './ticket-actions.js';

// The ticket page of a member: the board part of /t/<KEY> only. The operator's
// Ticket.js also reads jobs, PRs and transcripts, which a member may not see.
function MemberTicketScreen({ project, ticket }) {
  return html`
    <div class="page">
      <${Link} to=${boardHref(project)} class="crumb">← ${project} board<//>
      <${PageHeadline} chip="Ticket" line1=${ticket} line2=${project}/>
      <${TicketActions} project=${project} ticket=${ticket}/>
    </div>`;
}

// The board page of a path, { Component, params }, or null for any other path.
export function memberRouteFor(path, project) {
  for (const [pattern, Component] of [['/board/:project', BoardScreen], ['/board/:project/members', BoardMembersScreen]]) {
    const params = matchRoute(pattern, path);
    if (params) return validProject(params.project) ? { Component, params } : null;
  }
  const t = matchRoute('/t/:ticket', path);
  return t && validProject(project) ? { Component: MemberTicketScreen, params: { ...t, project } } : null;
}

function MemberShell({ me, project, path, route }) {
  const tab = (to, label) => html`<${Link} to=${to} class=${`btn btn--sm${path === to ? ' btn--primary' : ''}`}>${label}<//>`;
  return html`
    <div class="app" data-testid="member-shell">
      <div class="topbar" style="flex-wrap:wrap;height:auto;min-height:48px;gap:8px">
        ${tab(boardHref(project), 'BOARD')}
        ${tab(membersHref(project), 'MEMBERS')}
        <span class="section__note" style="margin-left:auto">${`${me.member.displayName || 'member'} · ${me.role}`}</span>
      </div>
      <${ErrorBoundary} key=${path}><${route.Component} ...${route.params} member=${true}/><//>
    </div>`;
}

export function BoardEntry({ App }) {
  const path = useRoute();
  const queryProject = useSearchParam('project');
  const route = memberRouteFor(path, queryProject);
  const project = route ? route.params.project : null;
  // session: null while /me is pending, 'app', or { project, me } of a member.
  const [session, setSession] = useState(() =>
    (memberRouteFor(currentPath(), new URLSearchParams(currentSearch()).get('project')) ? null : 'app'));
  const known = session === 'app' || Boolean(session && session.project === project);

  useEffect(() => {
    if (known) return undefined;
    if (!project) { setSession('app'); return undefined; }
    let live = true;
    getMe(project).then(
      (me) => { if (live) setSession(me && me.member ? { project, me } : 'app'); },
      () => { if (live) setSession('app'); }
    );
    return () => { live = false; };
  }, [known, project]);

  if (session === 'app') return html`<${App}/>`;
  if (!known) return html`<div class="page"><${Skeleton} rows=${6}/></div>`;
  return html`<${MemberShell} me=${session.me} project=${project} path=${path} route=${route}/>`;
}
