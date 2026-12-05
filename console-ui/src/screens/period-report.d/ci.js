// The CI period report (BH-9307, BH-9120.3). BH-9120.3 owns this file.
// totals = merge-queue batches completed in the period (count, billed
// minutes, wall time, failed), series = billed minutes per bucket, top rows =
// the newest mc.period.report_top_rows batches (fallback 20).
import { seriesBucket, logKnob } from '../../lib/log-period.js';

export const report = {
  title: 'CI',
  load: async (api, period, knobs) => {
    const res = await api.periodGet('/api/coord/ci-batches',
      { ...period, keep: { totals: 1, series: seriesBucket(period, Date.now()), limit: logKnob(knobs, 'report_top_rows') } });
    return {
      totals: res.totals, series: res.series || [],
      topRows: (res.rows || []).map((r) => ({
        id: r.run_id, repo: r.repo, conclusion: r.conclusion, billed_min: r.billed_min, completed_at: r.completed_at
      })),
      columns: ['id', 'repo', 'conclusion', 'billed_min', 'completed_at'],
      rowHref: (r) => `/ci?repo=${encodeURIComponent(r.repo)}`
    };
  }
};
