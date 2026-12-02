// The TABLE REPORT section of /p/<project> (BH-11259, slice C2 of BH-9925), the pure half.
// Body shape from GET /api/table-report (worker/jobs): { project, sections: [{ section,
// state, found, detail, box, run_at, last_ok_at }], rows: [{ section, name, value,
// age_days, detail, run_at }], total, limit, truncated, as_of }. `sections` [] means
// never measured. `value` is a column count (wide-table), runs in the window
// (idle-cron) or days since release (dry-run-retention); empty-table has none.
import { whenLabel } from './format.js';

const text = (v) => (v === null || v === undefined ? '' : String(v).trim());
const whole = (v) => { const n = Number(v); return text(v) !== '' && Number.isInteger(n) && n >= 0 ? n : null; };
const when = (iso, now) => {
  const w = whenLabel(iso, now);
  return w === 'never' || w === 'unreadable' ? 'at an unknown time' : w;
};

// The status-line label of each section, and the short label of its table cell.
const SECTIONS = {
  'empty-table': { status: 'EMPTY TABLES > 30 DAYS', short: 'EMPTY TABLE' },
  'wide-table': { status: 'TABLES > 40 COLUMNS', short: 'WIDE TABLE' },
  'idle-cron': { status: 'IDLE CRONS', short: 'IDLE CRON' },
  'dry-run-retention': { status: 'RETENTION JOBS IN DRY RUN', short: 'DRY-RUN RETENTION' }
};
export const sectionLabel = (section) => (SECTIONS[section] ? SECTIONS[section].status : text(section).toUpperCase() || 'UNKNOWN');
export const sectionShort = (section) => (SECTIONS[section] ? SECTIONS[section].short : text(section).toUpperCase() || 'UNKNOWN');

// A whole number, or '—' for null and anything that is not a whole number.
export const dash = (v) => { const n = whole(v); return n === null ? '—' : n; };

// One status line per section. Each branch is only reachable in the state it describes.
export function statusLine(s, now = Date.now()) {
  const label = sectionLabel(s && s.section);
  const state = text(s && s.state) || 'unknown';
  const detail = text(s && s.detail);
  if (state === 'not-configured') return `${label}: not-configured`;
  if (state === 'ok') {
    const found = whole(s.found);
    return `${label}: ok${found !== null ? `, ${found} found` : ''}${detail ? ` (${detail})` : ''}, measured ${when(s.run_at, now)}`;
  }
  const head = `${label}: ${state}${detail ? ` (${detail})` : ''}`;
  return s.last_ok_at ? `${head} — last good ${when(s.last_ok_at, now)}` : `${head} — no good run yet`;
}

// What the panel shows for a body:
//   'error'          a body without an array `sections` or an array `rows`
//   'not-measured'   sections []
//   'not-configured' every section is not-configured
//   'rows'           at least one row
//   'nothing-found'  no rows, and every section is ok
//   'status-only'    no rows, and some section is not ok
export function tableReportView(body) {
  if (!body || !Array.isArray(body.sections) || !Array.isArray(body.rows)) return 'error';
  const { sections, rows } = body;
  if (!sections.length) return 'not-measured';
  if (sections.every((s) => s && s.state === 'not-configured')) return 'not-configured';
  if (rows.length) return 'rows';
  if (sections.every((s) => s && s.state === 'ok')) return 'nothing-found';
  return 'status-only';
}
