// The HOT FILES section of /p/<project> (BH-9925 slice C0), the pure half.
// Body shape from GET /api/hot-files (worker/jobs): { project, run: null |
// {...}, hot_files: [{ kind, name, changed_prs, pr_merges, share_pct,
// first_seen_day, last_seen_day, days_on_list, ... }], total, truncated }.
// `run.repo` is an owner/name slug or null, `run.ref_sha` the sha the list
// was measured at.
import { whenLabel } from './format.js';

const REPO = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
const SHA = /^[0-9a-f]{7,40}$/i;
const text = (v) => (v === null || v === undefined ? '' : String(v).trim());
const whole = (v) => { const n = Number(v); return text(v) !== '' && Number.isInteger(n) && n >= 0 ? n : null; };
const when = (iso, now) => {
  const w = whenLabel(iso, now);
  return w === 'never' || w === 'unreadable' ? 'at an unknown time' : w;
};

// The share of merged PRs, as "32 of 103 (31%)"; the percent is rounded down,
// the measurer's rule, so 21 of 103 never reads as 21%. A pair that is not two
// whole numbers is '—', never a guessed share.
export function shareText(changed, prs) {
  const c = whole(changed);
  const p = whole(prs);
  if (c === null || p === null || p === 0) return '—';
  return `${c} of ${p} (${Math.floor((c * 100) / p)}%)`;
}

// The sort value of SHARE OF PRS: the share itself, so 21 of 103 sorts above
// 20 of 200. A row with no share sorts last.
export const shareValue = (row) => {
  const c = whole(row && row.changed_prs);
  const p = whole(row && row.pr_merges);
  return c === null || p === null || p === 0 ? -1 : c / p;
};

// A `file` row links to its GitHub history at the measured sha, only when the
// run named a repo and a sha: without both there is no true URL, so it is null.
// A `function` row is a name inside many files: it never links.
export function hotFileCells(row, project, run) {
  const kind = text(row && row.kind);
  const name = text(row && row.name);
  const repo = text(run && run.repo);
  const sha = text(row && row.ref_sha) || text(run && run.ref_sha);
  const href = kind === 'file' && name && REPO.test(repo) && SHA.test(sha)
    ? `https://github.com/${repo}/commits/${sha}/${name.split('/').map(encodeURIComponent).join('/')}`
    : null;
  return { kind: kind === 'function' ? 'FUNCTION' : 'FILE', share: shareText(row && row.changed_prs, row && row.pr_merges), href };
}

// One line about the run the rows came from. Each branch is only reachable in
// the state it describes: a failed latest run never reads as "last measured".
export function hotFilesNote(run, now = Date.now()) {
  if (!run) return 'never measured';
  const detail = text(run.detail);
  if (run.status === 'ok') {
    const prs = whole(run.pr_merges);
    const days = whole(run.window_days);
    const pct = whole(run.share_pct);
    const scope = prs !== null && days !== null ? `, ${prs} merged PRs in ${days} days` : '';
    const rule = pct !== null ? `, hot above ${pct}%` : '';
    return `last measured ${when(run.run_at, now)}${scope}${rule}`;
  }
  const head = `latest run failed: ${text(run.status) || 'unknown'}${detail ? ` (${detail})` : ''}`;
  return run.last_ok_at
    ? `${head} — showing the list from ${when(run.last_ok_at, now)}`
    : `${head} — no successful run yet`;
}

// BH-11258: the TICKET cell. GET /api/hot-files puts ticket {id, key, url,
// status} | null on each row (the split ticket bin/hot-files-split-ticket.sh
// filed). text = the key, with " (closed)" when the ticket is closed; href =
// the url only when it is https (anything else never links); sort = the key.
// No ticket, or a ticket with no key, is '—' with an empty sort value, which
// the shared sort sinks to the bottom in both directions.
export function hotFileTicket(row) {
  const t = row && row.ticket;
  const key = text(t && t.key);
  if (!key) return { text: '—', href: null, sort: '' };
  const url = text(t.url);
  return {
    text: t.status === 'closed' ? `${key} (closed)` : key,
    href: /^https:\/\//i.test(url) ? url : null,
    sort: key
  };
}
