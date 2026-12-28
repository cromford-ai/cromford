// The DORA period report (BH-11340, the DORA part of #9306). BH-9120.2 owns this file.
// totals = merges, failed changes and departures in the period; series = merges
// per bucket; top rows = the slowest changes (lead time) of every project, at
// most mc.period.report_top_rows (fallback 20). A row opens its project. The
// worker's `slowest` is that list; projects[].slowest stops at 10 each, so it
// is only the fallback for a worker that does not send `slowest`.
import { seriesBucket, logKnob } from '../../lib/log-period.js';

export const report = {
  title: 'DORA',
  load: async (api, period, knobs) => {
    const res = await api.periodGet('/api/coord/metrics/dora',
      { from: period.from, to: period.to, keep: { series: seriesBucket(period, Date.now()) } });
    const t = res.totals || {};
    const merged = Number(t.merged) || 0;
    const topRows = (res.slowest || (res.projects || []).flatMap((p) => p.slowest || []))
      .filter((r) => r.lead_s !== null && r.lead_s !== undefined)
      .sort((a, b) => b.lead_s - a.lead_s)
      .slice(0, logKnob(knobs, 'report_top_rows'))
      .map((r) => ({ id: r.pr, project: r.project, pr: r.pr, lead_s: r.lead_s, merged_at: r.merged_at }));
    return {
      totals: { total: merged, merged, failed_changes: Number(t.bad) || 0, departures: Number(t.departures) || 0 },
      series: (res.series && res.series.merges) || [],
      topRows,
      columns: ['project', 'pr', 'lead_s', 'merged_at'],
      rowHref: (r) => (r.project ? `/p/${encodeURIComponent(r.project)}` : '/dora')
    };
  }
};
