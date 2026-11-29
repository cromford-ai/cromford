// BH-9395: one line per staff finding. The pure half of the state text the
// /staff/<agent> OPEN FINDINGS rows, the ACTIVITY `state` rows and the
// /staff/finding/<id> STATE HISTORY show. The fields come from the jobs
// worker: GET /api/staff/findings (state, state_at, seen_count,
// first_seen_at, last_checked_at; routes/staff-screen.js) and the activity
// event `finding.state` (state, severity, reason, title;
// routes/staff-activity.js). Every time is UTC. An unparseable time is n/a,
// never "now".

const parse = (iso) => (typeof iso === 'string' ? Date.parse(iso) : NaN);
const pad = (n) => String(n).padStart(2, '0');

// HH:MMZ of an ISO time, or 'n/a'.
export function hhmmz(iso) {
  const t = parse(iso);
  if (Number.isNaN(t)) return 'n/a';
  const d = new Date(t);
  return `${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}Z`;
}

// YYYY-MM-DD HH:MMZ of an ISO time, or 'n/a'.
export function ymdhmz(iso) {
  const t = parse(iso);
  if (Number.isNaN(t)) return 'n/a';
  const d = new Date(t);
  return `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())} ${hhmmz(iso)}`;
}

// The state line after a finding's title. '' when the finding has no state
// row yet (a finding no tick has seen since BH-9395).
export function stateLine(f) {
  if (!f || typeof f !== 'object') return '';
  if (f.state === 'on') {
    const n = Number.isInteger(f.seen_count) ? f.seen_count : null;
    const seen = n !== null && f.first_seen_at
      ? ` (seen ${n} ${n === 1 ? 'time' : 'times'} since ${ymdhmz(f.first_seen_at)})` : '';
    return `— still on, last checked ${hhmmz(f.last_checked_at)}${seen}`;
  }
  if (f.state === 'off') return `— off, cleared at ${hhmmz(f.state_at)}`;
  return '';
}

// The WHAT text of a finding.state timeline event.
export function stateEventSummary(e) {
  const title = e && typeof e.title === 'string' && e.title ? e.title : 'finding';
  if (!e) return title;
  if (e.reason === 'cleared') return `${title} — off, cleared at ${hhmmz(e.ts)}`;
  if (e.reason === 'severity') return `${title} — severity ${e.severity || 'none'}`;
  if (e.reason === 'reopened') return `${title} — on again`;
  return `${title} — ${e.state || 'state changed'}`;
}
