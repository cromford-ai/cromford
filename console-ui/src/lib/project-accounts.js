// Which Claude account each fleet project bills (BH-1657). The assignment is a
// settings row `account.<project>` whose value is an account LABEL (the name of
// a token file under accounts.d on each box), never a token. `shared` is the
// explicit unpin: the worker refuses an empty value and has no DELETE.
//
// BH-9473: each row also carries the project's auth mode (`claude_auth.<p>`,
// oauth | api-key), its runner lock (`runner_lock.<p>`, claude) and its daily
// dollar ceiling (`cost_ceiling.<p>`, read by bin/lib/budget-stop.sh). The
// worker accepts the first two only with a person's proof (the human token or
// the console's owner proof). An api-key project pays with its own key, a Fly
// secret ANTHROPIC_API_KEY_<PROJECT>: the screen reads only whether that NAME
// is set (project_secret_names, BH-8317), never a value.
//
// Pure helpers, so the rows, the label rule and the write path are tested
// without a browser; src/screens/ProjectAccounts.js renders them.

import { ACTOR } from './settings.js';

export const ACCOUNT_KEY_PREFIX = 'account.';
export const SHARED = 'shared';
export const AUTH_KEY_PREFIX = 'claude_auth.';
export const LOCK_KEY_PREFIX = 'runner_lock.';
export const CEILING_KEY_PREFIX = 'cost_ceiling.';
// The worker's enums and project rule for the billing rows
// (worker/jobs/src/routes/settings.js BILLING_ROWS, BILLING_PROJECT_RE).
export const AUTH_MODES = ['oauth', 'api-key'];
export const LOCK_VALUE = 'claude';
const BILLING_PROJECT_RE = /^[a-z0-9_-]+$/;
// The shape bin/lib/budget-stop.sh reads (^[0-9]+(\.[0-9]+)?$ or off), held
// to at most 8 whole digits and 2 decimals so a typo is refused, not stored.
const CEILING_RE = /^[0-9]{1,8}(\.[0-9]{1,2})?$/;
const ZERO_RE = /^0+(\.0+)?$/;
export const OWNER_PROOF_MESSAGE = 'needs the owner proof: sign in through Cloudflare Access as an owner, or use bin/protected-setting.sh';
// The worker's rule (worker/jobs/src/routes/settings.js), mirrored so the
// operator sees the refusal before anything is sent.
const LABEL_RE = /^[A-Za-z0-9][A-Za-z0-9:._@-]{0,63}$/;

// checkAccountLabel(raw) -> { ok: true, value } | { ok: false, message }.
// The message never repeats the value: a pasted token must not be echoed.
export function checkAccountLabel(raw) {
  const value = String(raw === null || raw === undefined ? '' : raw).trim();
  if (!value) return { ok: false, message: `type an account label, or ${SHARED} to unpin` };
  if (value === SHARED) return { ok: true, value };
  if (/^sk-/i.test(value)) {
    return { ok: false, message: 'that looks like a token — an account is set by its label, and the token stays on the box' };
  }
  if (!LABEL_RE.test(value) || value.includes('..')) {
    return { ok: false, message: 'a label is letters, digits and : . _ @ - (at most 64), with no ..' };
  }
  return { ok: true, value };
}

// checkCeiling(raw) -> { ok: true, value } | { ok: false, message }. A dollar
// amount >= 0 or `off`. Out-of-range input is refused, never clamped, and the
// message never repeats the input.
export function checkCeiling(raw) {
  const value = String(raw === null || raw === undefined ? '' : raw).trim();
  if (value === 'off' || CEILING_RE.test(value)) return { ok: true, value };
  return { ok: false, message: 'a daily ceiling is dollars (for example 20 or 7.25, at most 2 decimals), 0 to refuse every call, or off' };
}

// The Fly secret an api-key project pays with: the installer's rule
// (bin/selfhost-install.sh): upper case, - as _.
export function keySecretName(project) {
  return 'ANTHROPIC_API_KEY_' + String(project).toUpperCase().replace(/-/g, '_');
}

// keyStatusFor(namesResponse, project) -> 'set' | 'missing' | 'unknown'.
// namesResponse is GET /api/project-secrets/names, or the Error its read threw.
// Reads only `name` and `set_at`; the response holds no value.
export function keyStatusFor(resp, project) {
  if (!resp || resp instanceof Error || !Array.isArray(resp.names)) return 'unknown';
  const want = keySecretName(project);
  const hit = resp.names.find((n) => n && n.name === want);
  return hit && hit.set_at ? 'set' : 'missing';
}

// loadKeyStatuses(rows, fetchNames) -> { [project]: status } for the api-key
// rows only. The reads run in parallel; one failed read is `unknown` for that
// row only, never `missing`.
export async function loadKeyStatuses(rows, fetchNames) {
  const keyRows = (Array.isArray(rows) ? rows : []).filter((r) => r && r.auth === 'api-key');
  const out = await Promise.all(keyRows.map(async (r) => {
    try { return [r.project, keyStatusFor(await fetchNames(r.project), r.project)]; } catch (e) { return [r.project, 'unknown']; }
  }));
  return Object.fromEntries(out);
}

// accountRows(settingsRows, projects) -> one row per project, from the union of
// the fleet's projects and the account.*, claude_auth.*, runner_lock.* and
// cost_ceiling.* rows (a row on a project that left the fleet still shows, so
// it can be seen and cleared). label is null for the shared pool, whether no
// row exists or the row says `shared`. auth is `oauth` with no row (the
// reader's default); lock and ceiling are null with no row.
export function accountRows(settingsRows, projects) {
  const list = Array.isArray(settingsRows) ? settingsRows
    : (settingsRows && Array.isArray(settingsRows.settings) ? settingsRows.settings : []);
  const maps = {
    [ACCOUNT_KEY_PREFIX]: new Map(), [AUTH_KEY_PREFIX]: new Map(),
    [LOCK_KEY_PREFIX]: new Map(), [CEILING_KEY_PREFIX]: new Map(),
  };
  for (const r of list) {
    if (!r || typeof r.key !== 'string') continue;
    for (const [pre, m] of Object.entries(maps)) {
      if (r.key.startsWith(pre)) { m.set(r.key.slice(pre.length), r); break; }
    }
  }
  const names = new Set([...(Array.isArray(projects) ? projects : []),
    ...Object.values(maps).flatMap((m) => [...m.keys()])]);
  const valueOf = (pre, project) => {
    const r = maps[pre].get(project);
    return r && typeof r.value === 'string' ? r.value : null;
  };
  return [...names].filter(Boolean).sort().map((project) => {
    const r = maps[ACCOUNT_KEY_PREFIX].get(project) || null;
    const v = valueOf(ACCOUNT_KEY_PREFIX, project);
    return {
      project,
      label: v && v !== SHARED ? v : null,
      actor: r ? r.actor || null : null,
      updated_at: r ? r.updated_at || null : null,
      href: `/settings?project=${encodeURIComponent(project)}`,
      auth: valueOf(AUTH_KEY_PREFIX, project) || 'oauth',
      lock: valueOf(LOCK_KEY_PREFIX, project),
      ceiling: valueOf(CEILING_KEY_PREFIX, project),
      authOk: BILLING_PROJECT_RE.test(project),
    };
  });
}

// The write path: validate, confirm in the in-app modal, PUT, refresh. Every
// outcome is a status to render (cancelled, invalid, failed, written).
export function makeAccountSetter({ confirm, writeSetting, refresh, onNote }) {
  const note = (ok, text) => { if (onNote) onNote({ ok, text }); };
  const invalid = (message) => { note(false, message); return { status: 'invalid', message }; };
  // One confirmed write of a settings row: `written` only after a 2xx. A 403
  // is the worker asking for a person's proof, said as such.
  const write = async (row, key, value, ask, done) => {
    if (!(await confirm(ask))) return { status: 'cancelled' };
    try {
      await writeSetting({ key, value, actor: ACTOR });
    } catch (e) {
      const why = e && e.status === 403 ? OWNER_PROOF_MESSAGE : (e && e.message ? e.message : String(e));
      const message = `${row.project} ${key} refused — ${why}`;
      note(false, message);
      return { status: 'failed', message };
    }
    if (refresh) refresh();
    note(true, done);
    return { status: 'written' };
  };
  const noAuthRow = 'this project name cannot hold an auth row';
  return {
    async setAuth(row, mode) {
      if (!row.authOk) return invalid(noAuthRow);
      if (!AUTH_MODES.includes(mode)) return invalid('auth is oauth or api-key');
      return write(row, `${AUTH_KEY_PREFIX}${row.project}`, mode, {
        title: mode === 'api-key' ? 'BILL THIS PROJECT TO ITS OWN KEY?' : 'MOVE THIS PROJECT TO OAUTH?',
        body: mode === 'api-key'
          ? `${row.project} will pay with its own key, the Fly secret ${keySecretName(row.project)}. Its calls no longer use an account or the pool.`
          : `${row.project} goes back to OAuth: its calls use its account pin or the shared pool.`,
        confirmLabel: 'SET',
      }, `${row.project} auth is now ${mode}.`);
    },
    async setLock(row) {
      if (!row.authOk) return invalid(noAuthRow);
      return write(row, `${LOCK_KEY_PREFIX}${row.project}`, LOCK_VALUE, {
        title: 'LOCK THIS PROJECT TO CLAUDE?',
        body: `${row.project} will run every stage on Claude only, never on another vendor's runner. Clearing the lock later needs bin/protected-setting.sh.`,
        confirmLabel: 'LOCK',
      }, `${row.project} is locked to Claude.`);
    },
    async setCeiling(row, raw) {
      const v = checkCeiling(raw);
      if (!v.ok) return invalid(v.message);
      let body;
      if (v.value === 'off') body = `${row.project} drops its daily ceiling. The project budget still applies.`;
      else if (ZERO_RE.test(v.value)) body = `${row.project} gets a 0 dollar daily ceiling: it refuses every call until you raise it.`;
      else body = `${row.project} stops its Claude calls for the day at ${v.value} dollars. The lower of this and the project budget wins.`;
      return write(row, `${CEILING_KEY_PREFIX}${row.project}`, v.value,
        { title: 'SET THE DAILY CEILING?', body, confirmLabel: 'SET' },
        `${row.project} daily ceiling is now ${v.value}.`);
    },
    async set(row, raw) {
      const v = checkAccountLabel(raw);
      if (!v.ok) { note(false, v.message); return { status: 'invalid', message: v.message }; }
      const unpin = v.value === SHARED;
      const ok = await confirm({
        title: unpin ? 'UNPIN THIS PROJECT?' : 'PIN THIS PROJECT?',
        body: unpin
          ? `${row.project} goes back to the shared pool: its Claude calls are routed across the shared accounts again.`
          : `${row.project} will bill account ${v.value}. Every box runs its Claude calls on that account's token and never falls back to the shared accounts; a box without the token skips Claude for it.`,
        confirmLabel: unpin ? 'UNPIN' : 'PIN',
      });
      if (!ok) return { status: 'cancelled' };
      try {
        await writeSetting({ key: `${ACCOUNT_KEY_PREFIX}${row.project}`, value: v.value, actor: ACTOR });
      } catch (e) {
        const message = `${row.project} account refused — ${e && e.message ? e.message : e}`;
        note(false, message);
        return { status: 'failed', message };
      }
      if (refresh) refresh();
      note(true, unpin ? `${row.project} is back on the shared pool.` : `${row.project} now bills ${v.value}.`);
      return { status: 'written' };
    },
  };
}
