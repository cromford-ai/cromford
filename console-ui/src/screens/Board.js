// Board screen — /board/<project>, the hosted product board (BH-8919, BH-7913
// wave 2). The hosted Board API is worker/jobs/src/routes/hosted-board.js
// (docs/HOSTED-BOARD.md); the browser reaches it through the same-origin proxy
// functions/api/hosted-board/[[path]].js. Parts: ./board/list-view.js (the
// table), ./board/ticket-actions.js (the ticket page), ./board/members.js and
// ./board/intake.js (the mirror banner and the adopt of a mirrored project).
//
// Reads: GET boards, then GET tickets of boards[0]. The second read needs the
// board id, so the two run in sequence. The list route answers at most
// hosted_board.list_page_max rows and a nextCursor; LOAD MORE reads the next
// page and appends it. The screen does not poll: it reads again on RETRY.
import { useState, useEffect, useCallback, useRef } from 'preact/hooks';
import { html } from '../router.js';
import { api, AuthError } from '../api.js';
import { useApi } from '../lib/hooks.js';
import { PageHeadline } from '../ui/line.js';
import { Section, Skeleton, Empty, ErrorBox } from '../ui/primitives.js';
import { boardRows } from '../lib/hosted-board.js';
import { fmtNum } from '../lib/format.js';
import { ListView } from './board/list-view.js';
import { CreateTicketModal } from './board/create-modal.js';
import { MirrorBanner, AdoptAction } from './board/intake.js';

const authFailed = (e) => {
  if (e instanceof AuthError) window.dispatchEvent(new CustomEvent('dash:unauthorized'));
};

// The pages of one board: { rows, nextCursor, loading, error, more, loadMore, reload }.
export function useBoardTickets(project, boardId) {
  const [st, setSt] = useState({ rows: [], nextCursor: null, loading: true, error: null, more: false });
  const [nonce, setNonce] = useState(0);
  const alive = useRef(true);
  useEffect(() => () => { alive.current = false; }, []);

  useEffect(() => {
    let live = true;
    setSt({ rows: [], nextCursor: null, loading: true, error: null, more: false });
    api.hbTickets(project, boardId).then(
      (d) => { if (live) setSt({ rows: boardRows(d && d.tickets), nextCursor: (d && d.nextCursor) || null, loading: false, error: null, more: false }); },
      (e) => { authFailed(e); if (live) setSt({ rows: [], nextCursor: null, loading: false, error: e, more: false }); }
    );
    return () => { live = false; };
  }, [project, boardId, nonce]);

  const loadMore = useCallback(() => {
    if (!st.nextCursor || st.more) return;
    const cursor = st.nextCursor;
    setSt((s) => ({ ...s, more: true }));
    api.hbTickets(project, boardId, cursor).then(
      (d) => {
        if (!alive.current) return;
        setSt((s) => ({ ...s, rows: [...s.rows, ...boardRows(d && d.tickets)], nextCursor: (d && d.nextCursor) || null, more: false, error: null }));
      },
      (e) => { authFailed(e); if (alive.current) setSt((s) => ({ ...s, more: false, error: e })); }
    );
  }, [project, boardId, st.nextCursor, st.more]);

  const reload = useCallback(() => setNonce((n) => n + 1), []);
  return { ...st, loadMore, reload };
}

function BoardTickets({ project, board }) {
  const t = useBoardTickets(project, board.id);
  const [creating, setCreating] = useState(false);
  if (t.loading) return html`<${Skeleton} rows=${6}/>`;
  if (t.error && !t.rows.length) return html`<${ErrorBox} error=${t.error} onRetry=${t.reload}/>`;
  // The modal mounts on open and unmounts on close, so each open has its own
  // Idempotency-Key (create-modal.js). A 201 closes it and reads the list again.
  // A mirrored board takes new tickets in the tracker until it is adopted (the
  // server answers 409 `mirrored`), so there is no button for it.
  return html`
    ${board.mirror && board.mirror.state !== 'adopted' ? null : html`
      <div class="hb-toolbar">
        <button type="button" class="btn btn--sm btn--primary" onClick=${() => setCreating(true)}>NEW TICKET</button>
      </div>`}
    ${creating ? html`<${CreateTicketModal} project=${project} board=${board} tickets=${t.rows}
      onCreated=${() => { setCreating(false); t.reload(); }} onClose=${() => setCreating(false)}/>` : null}
    ${t.error ? html`<${ErrorBox} error=${t.error} onRetry=${t.loadMore}/>` : null}
    ${t.nextCursor ? html`<p class="hb-partial section__note">${`sorted and filtered over the ${fmtNum(t.rows.length)} loaded tickets`}</p>` : null}
    <${ListView} project=${project} rows=${t.rows}/>
    ${t.nextCursor ? html`
      <div class="hb-more">
        <button type="button" class="btn btn--sm" disabled=${t.more} onClick=${t.loadMore}>LOAD MORE</button>
      </div>` : null}`;
}

// member: true in the shell of a signed-in board member (./board/member-shell.js).
// Only the operator can adopt.
export function BoardScreen({ project, member = false }) {
  const boards = useApi(() => api.hbBoards(project), [project]);
  const list = boards.data && Array.isArray(boards.data.boards) ? boards.data.boards : null;
  const board = list && list.length ? list[0] : null;

  let body;
  if (boards.loading && !boards.data) body = html`<${Skeleton} rows=${6}/>`;
  else if (boards.error) body = html`<${ErrorBox} error=${boards.error} onRetry=${boards.reload}/>`;
  else if (!board) {
    body = html`
      <${Empty} title=${`no product board for ${project}`}
        note="Issue the project's board token. The setup creates the board. For a project mirrored from a tracker, the first copy creates it.">
        <code class="hb-cmd">${`bin/jobs-client.sh hosted-board-token issue ${project} <KEY_PREFIX>`}</code>
      <//>`;
  } else {
    // Keyed on the mirror state too: an adopt changes every row, so the list is read again.
    const { mirror } = board;
    body = html`
      ${mirror ? html`
        <${MirrorBanner} mirror=${mirror}>
          ${member ? null : html`<${AdoptAction} project=${project} mirror=${mirror} onAdopted=${boards.reload}/>`}
        <//>` : null}
      <${BoardTickets} key=${`${board.id} ${mirror ? mirror.state : ''}`} project=${project} board=${board}/>`;
  }

  return html`
    <div class="page hb-board">
      <${PageHeadline} chip="PRODUCT BOARD" line1=${project} line2=${board ? board.name || board.id : 'tickets'}
        lede="Every ticket of this project's hosted board. Click a key to open the ticket."/>
      <${Section} title="TICKETS">${body}<//>
    </div>`;
}
