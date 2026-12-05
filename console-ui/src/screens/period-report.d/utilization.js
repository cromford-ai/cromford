// The UTIL period report (BH-9307, BH-9120.3). BH-9120.3 owns this file.
// totals = project-hours in the period by verdict, series = idle
// project-hours (starved, paused, blocked) per bucket, top rows = the
// projects with the most idle hours, at most mc.period.report_top_rows
// (fallback 20).
import { seriesBucket, logKnob } from '../../lib/log-period.js';

const idle = (r) => r.starved + r.paused + r.blocked;

export const report = {
  title: 'UTIL',
  load: async (api, period, knobs) => {
    const res = await api.periodGet('/api/coord/utilization',
      { ...period, keep: { series: seriesBucket(period, Date.now()) } });
    const rows = (res.rows || []).map((r) => ({ id: r.project, idle: idle(r), hours: r.hours, starved: r.starved,
      paused: r.paused, blocked: r.blocked, busy: r.busy, saturated: r.saturated }));
    rows.sort((a, b) => b.idle - a.idle || (a.id < b.id ? -1 : 1));
    return {
      totals: res.totals, series: res.series || [],
      topRows: rows.slice(0, logKnob(knobs, 'report_top_rows')),
      columns: ['id', 'idle', 'hours', 'starved', 'paused', 'blocked', 'busy', 'saturated'],
      rowHref: (r) => `/p/${encodeURIComponent(r.id)}`
    };
  }
};
