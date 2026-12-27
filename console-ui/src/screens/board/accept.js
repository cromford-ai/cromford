// board/accept — the accept-invite page of a hosted product board (BH-8920,
// BH-7913.3), at /board/:project/accept#invite=<token>. The invite mail links
// here. The token rides in the #fragment, so no server log ever holds it.
//
// main.js renders this screen BARE, outside the App shell (publicScreenFor
// below): a person who is invited has no operator dash cookie, and the shell
// would show NOT SIGNED IN. The page reads the token once, removes it from the
// address bar, and POSTs /api/hosted-board/<project>/invites/accept. A 200
// sets the member's hbm cookie (through the same-origin proxy). OPEN THE BOARD
// is a plain link: the page load makes main.js pick the member's shell.

import { useState, useEffect, useRef } from 'preact/hooks';
import { html, matchRoute, currentHash } from '../../router.js';
import { boardHref } from '../../lib/hosted-board.js';
import { acceptInvite, BoardApiError } from '../../lib/board-members-api.js';

const ACCEPT_ROUTE = '/board/:project/accept';

// The screen for a path that renders with no shell, or null.
export function publicScreenFor(path) {
  const params = matchRoute(ACCEPT_ROUTE, path || '/');
  return params ? { Component: AcceptInviteScreen, params } : null;
}

export const ACCEPT_TEXT = {
  working: 'Accepting your invite…',
  gone: 'This invite link has expired or was already used. Ask the board owner for a new one.',
  invalid: 'This invite link is not valid. Ask the board owner for a new one.',
};

// The token from a "#invite=<token>" fragment, or ''.
function tokenFrom(hash) {
  const params = new URLSearchParams(String(hash || '').replace(/^#/, ''));
  return (params.get('invite') || '').trim();
}

export function AcceptInviteScreen({ project }) {
  // Read once, at first render: the fragment is removed right after.
  const [token] = useState(() => tokenFrom(currentHash()));
  const [state, setState] = useState(() => (token ? { kind: 'working' } : { kind: 'invalid' }));
  const sent = useRef(false);

  const run = async () => {
    setState({ kind: 'working' });
    try {
      const out = await acceptInvite(project, token);
      setState({ kind: 'joined', role: (out && out.role) || 'member' });
    } catch (err) {
      if (err instanceof BoardApiError && err.status === 410) setState({ kind: 'gone' });
      else if (err instanceof BoardApiError && err.status === 400) setState({ kind: 'invalid' });
      else setState({ kind: 'error', message: (err && err.message) || String(err) });
    }
  };

  useEffect(() => {
    if (typeof window !== 'undefined' && window.location && window.location.hash) {
      window.history.replaceState({}, '', `${window.location.pathname}${window.location.search || ''}`);
    }
    if (!token || sent.current) return;
    sent.current = true;
    run();
  }, []);

  let body;
  if (state.kind === 'working') body = html`<p>${ACCEPT_TEXT.working}</p>`;
  else if (state.kind === 'joined') body = html`<p data-testid="accept-joined">You joined the ${project} product board as ${state.role}.</p>
    <p><a class="btn btn--primary" data-testid="accept-open-board" href=${boardHref(project)}>OPEN THE BOARD</a></p>`;
  else if (state.kind === 'gone') body = html`<p role="alert">${ACCEPT_TEXT.gone}</p>`;
  else if (state.kind === 'invalid') body = html`<p role="alert">${ACCEPT_TEXT.invalid}</p>`;
  else {
    body = html`<div role="alert">
      <p>Could not accept the invite: ${state.message}</p>
      <button class="btn" type="button" onClick=${run}>TRY AGAIN</button>
    </div>`;
  }

  return html`
    <main class="page" style="max-width:560px;margin:0 auto;padding:24px 16px">
      <h1 style="font-size:var(--fs-lg, 20px);margin:0 0 12px">${project} product board</h1>
      ${body}
    </main>`;
}
