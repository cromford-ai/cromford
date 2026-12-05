// PROJECT ACCOUNTS (BH-1657): which Claude account each fleet project bills,
// on the hub tab of /settings. A row is a settings row `account.<project>`
// holding a LABEL; setting it goes through the in-app confirm and the worker
// PUT, which refuses anything token-shaped. The token itself never leaves the
// boxes, so nothing here can show one.
//
// BH-9473: AUTH (claude_auth.<p>), RUNNER LOCK (runner_lock.<p>) and DAILY
// CEILING (cost_ceiling.<p>). AUTH and RUNNER LOCK are fixed-option selects, so
// no key can be typed there; the worker takes them only with the owner proof
// the coord proxy sends for an Access-verified owner. An api-key row disables
// the account label and the pool choice, and shows only whether the Fly secret
// NAME ANTHROPIC_API_KEY_<PROJECT> is set.

import { useState, useEffect } from 'preact/hooks';
import { html, Link } from '../router.js';
import { api } from '../api.js';
import { useApi } from '../lib/hooks.js';
import { SortableTable } from '../ui/SortableTable.js';
import { Section, Empty, Age } from '../ui/primitives.js';
import { minutesSince } from '../lib/format.js';
import {
  accountRows, checkAccountLabel, checkCeiling, loadKeyStatuses, AUTH_MODES, LOCK_VALUE,
} from '../lib/project-accounts.js';

const API_KEY_NOTE = 'API key project: it pays with its own key, so no account or pool applies';
const NO_AUTH_ROW_NOTE = 'this project name cannot hold an auth row';

export function ProjectAccounts({ projects, accountActions, busy, guard, onChoose, reloadKey }) {
  // reloadKey (BH-7966): a choice sheet write re-reads the pins.
  const settings = useApi(() => api.settings(), [reloadKey]);
  const rows = accountRows(settings.data, projects);
  // BH-9473: the key status, for the api-key rows only, after the settings
  // read and in parallel. Each read is caught on its own: one failure is
  // `secret unknown` for that row only.
  const keyProjects = rows.filter((r) => r.auth === 'api-key').map((r) => r.project);
  const keyReads = useApi(() => loadKeyStatuses(rows, (p) => api.projectSecretNames(p)),
    [keyProjects.join(','), reloadKey]);
  const keyStatus = keyReads.data || {};
  const after = (res) => { if (res && res.status === 'written') settings.reload(); return res; };
  const onSet = async (row, draft) => after(await accountActions.set(row, draft));
  const onAuth = async (row, mode) => after(await accountActions.setAuth(row, mode));
  const onLock = async (row) => after(await accountActions.setLock(row));
  const onCeiling = async (row, draft) => after(await accountActions.setCeiling(row, draft));
  return html`<${ProjectAccountsView} rows=${rows} keyStatus=${keyStatus} error=${settings.error}
    loading=${settings.loading && !settings.data} busy=${busy} guard=${guard} onSet=${onSet} onChoose=${onChoose}
    onAuth=${onAuth} onLock=${onLock} onCeiling=${onCeiling}/>`;
}

const ceilingSort = (r) => (r.ceiling === null ? null : r.ceiling === 'off' ? Infinity : Number(r.ceiling));

export function ProjectAccountsView({ rows, keyStatus = {}, error, loading, busy, guard, onSet, onChoose, onAuth, onLock, onCeiling }) {
  return html`
    <${Section} title="PROJECT ACCOUNTS"
      note="which Claude account and auth each project uses: labels and modes only, never a key or token; shared = the shared pool">
      ${error ? html`
        <div class="banner">
          <span><b>could not read the settings table — ${String(error.message || error)}.</b>
            ${rows.length ? ' The rows below are the fleet list only, not the stored pins.' : ''}</span>
        </div>` : null}
      ${loading ? html`<span class="na">loading…</span>` : error && !rows.length ? null : html`
        <${SortableTable} rows=${rows} rowKey=${(r) => r.project} defaultSort="project"
          empty=${html`<${Empty} title="NO PROJECTS" note="The lane status named no fleet project and no account row exists."/>`}
          columns=${[
            {
              key: 'project', label: 'PROJECT', sort: (r) => r.project,
              cell: (r) => html`<${Link} to=${r.href} class="cell-name">${r.project}<//>`
            },
            {
              key: 'auth', label: 'AUTH', sort: (r) => r.auth,
              cell: (r) => html`<${AuthCell} row=${r} status=${keyStatus[r.project]} busy=${busy} guard=${guard} onAuth=${onAuth}/>`
            },
            {
              key: 'label', label: 'ACCOUNT', sort: (r) => r.label || '',
              cell: (r) => html`<${AccountCell} row=${r} busy=${busy} guard=${guard} onSet=${onSet} onChoose=${onChoose}/>`
            },
            {
              key: 'lock', label: 'RUNNER LOCK', sort: (r) => r.lock || '',
              cell: (r) => html`<${LockCell} row=${r} busy=${busy} guard=${guard} onLock=${onLock}/>`
            },
            {
              key: 'ceiling', label: 'DAILY CEILING', sort: ceilingSort,
              cell: (r) => html`<${CeilingCell} row=${r} busy=${busy} guard=${guard} onCeiling=${onCeiling}/>`
            },
            {
              key: 'actor', label: 'SET BY', sort: (r) => r.actor,
              cell: (r) => (r.actor ? html`<span class="mono">${r.actor}</span>` : html`<span class="na">—</span>`)
            },
            {
              key: 'updated_at', label: 'UPDATED', sort: (r) => r.updated_at,
              cell: (r) => (r.updated_at
                ? html`<span title=${r.updated_at}><${Age} min=${minutesSince(r.updated_at)} warnAt=${Infinity}/></span>`
                : html`<span class="na">never</span>`)
            }
          ]}/>`}
    <//>`;
}

function AccountCell({ row, busy, guard, onSet, onChoose }) {
  const [draft, setDraft] = useState(row.label || '');
  // A refetch that changed the stored label must win over a stale draft.
  useEffect(() => { setDraft(row.label || ''); }, [row.label]);
  const key = `account:${row.project}`;
  const apiKey = row.auth === 'api-key';
  const dirty = draft.trim() !== (row.label || '');
  const check = dirty ? checkAccountLabel(draft) : { ok: true };
  const submit = () => { if (!apiKey && dirty && check.ok) guard(key, () => onSet(row, draft)); };
  return html`
    <span class="knob">
      <input id=${key} class=${check.ok ? 'knob__input' : 'knob__input knob__input--bad'} type="text"
        value=${draft} placeholder="shared pool" autocomplete="off" spellcheck="false"
        aria-label=${`account label for ${row.project}`}
        aria-invalid=${check.ok ? 'false' : 'true'} aria-describedby=${`${key}-note`}
        disabled=${busy !== null || apiKey}
        onInput=${(e) => setDraft(e.target.value)}
        onKeyDown=${(e) => { if (e.key === 'Enter') submit(); }} />
      ${dirty ? html`
        <button type="button" class="btn btn--sm" disabled=${busy !== null || !check.ok || apiKey} onClick=${submit}>
          ${busy === key ? '…' : 'SET'}
        </button>` : null}
      ${onChoose ? html`
        <button type="button" class="btn btn--sm" disabled=${busy !== null || apiKey}
          aria-label=${`choose the AI account for ${row.project}`} onClick=${() => onChoose(row)}>CHOOSE…</button>` : null}
      <span id=${`${key}-note`} class=${check.ok ? 'knob__note' : 'knob__note knob__note--bad'}>
        ${apiKey ? API_KEY_NOTE : !check.ok ? check.message : row.label ? '' : 'shared pool'}
      </span>
    </span>`;
}

// status: 'set' | 'missing' | 'unknown', or undefined while the read runs.
function AuthCell({ row, status, busy, guard, onAuth }) {
  const [draft, setDraft] = useState(row.auth);
  useEffect(() => { setDraft(row.auth); }, [row.auth]);
  const key = `auth:${row.project}`;
  const known = AUTH_MODES.includes(row.auth);
  const dirty = draft !== row.auth && AUTH_MODES.includes(draft);
  const submit = () => { if (dirty && row.authOk) guard(key, () => onAuth(row, draft)); };
  const chip = row.auth !== 'api-key' ? null
    : status === undefined ? html`<span class="na">checking secret…</span>`
      : html`<span class=${status === 'set' ? 'mono' : 'knob__note knob__note--bad'}>secret ${status}</span>`;
  return html`
    <span class="knob">
      <select id=${key} class="knob__input" aria-label=${`auth for ${row.project}`}
        aria-describedby=${`${key}-note`} disabled=${busy !== null || !row.authOk}
        onChange=${(e) => setDraft(e.target.value)}>
        ${AUTH_MODES.map((m) => html`<option value=${m} selected=${draft === m}>${m}</option>`)}
      </select>
      ${dirty ? html`
        <button type="button" class="btn btn--sm" disabled=${busy !== null || !row.authOk} onClick=${submit}>
          ${busy === key ? '…' : 'SET'}
        </button>` : null}
      ${chip}
      <span id=${`${key}-note`} class=${row.authOk && known ? 'knob__note' : 'knob__note knob__note--bad'}>
        ${!row.authOk ? NO_AUTH_ROW_NOTE : !known ? 'the stored value is not oauth or api-key; boxes treat it as invalid' : ''}
      </span>
    </span>`;
}

function LockCell({ row, busy, guard, onLock }) {
  const [draft, setDraft] = useState('none');
  const key = `lock:${row.project}`;
  if (row.lock) {
    return html`
      <span class="knob">
        <span class="mono">${row.lock}</span>
        <span class="knob__note">clear it with bin/protected-setting.sh</span>
      </span>`;
  }
  const dirty = draft === LOCK_VALUE;
  const submit = () => { if (dirty && row.authOk) guard(key, () => onLock(row)); };
  return html`
    <span class="knob">
      <select id=${key} class="knob__input" aria-label=${`runner lock for ${row.project}`}
        disabled=${busy !== null || !row.authOk} onChange=${(e) => setDraft(e.target.value)}>
        <option value="none" selected=${draft === 'none'}>none</option>
        <option value=${LOCK_VALUE} selected=${draft === LOCK_VALUE}>${LOCK_VALUE}</option>
      </select>
      ${dirty ? html`
        <button type="button" class="btn btn--sm" disabled=${busy !== null || !row.authOk} onClick=${submit}>
          ${busy === key ? '…' : 'SET'}
        </button>` : null}
      ${row.authOk ? null : html`<span class="knob__note knob__note--bad">${NO_AUTH_ROW_NOTE}</span>`}
    </span>`;
}

function CeilingCell({ row, busy, guard, onCeiling }) {
  const [draft, setDraft] = useState(row.ceiling || '');
  useEffect(() => { setDraft(row.ceiling || ''); }, [row.ceiling]);
  const key = `ceiling:${row.project}`;
  const dirty = draft.trim() !== (row.ceiling || '');
  const check = dirty ? checkCeiling(draft) : { ok: true };
  const submit = () => { if (dirty && check.ok) guard(key, () => onCeiling(row, draft)); };
  return html`
    <span class="knob">
      <input id=${key} class=${check.ok ? 'knob__input' : 'knob__input knob__input--bad'} type="text"
        value=${draft} placeholder="none" autocomplete="off" spellcheck="false" inputmode="decimal"
        aria-label=${`daily ceiling for ${row.project}`}
        aria-invalid=${check.ok ? 'false' : 'true'} aria-describedby=${`${key}-note`}
        disabled=${busy !== null}
        onInput=${(e) => setDraft(e.target.value)}
        onKeyDown=${(e) => { if (e.key === 'Enter') submit(); }} />
      ${dirty ? html`
        <button type="button" class="btn btn--sm" disabled=${busy !== null || !check.ok} onClick=${submit}>
          ${busy === key ? '…' : 'SET'}
        </button>` : null}
      <span id=${`${key}-note`} class=${check.ok ? 'knob__note' : 'knob__note knob__note--bad'}>
        ${!check.ok ? check.message : 'lower of this and the project budget wins'}
      </span>
    </span>`;
}
