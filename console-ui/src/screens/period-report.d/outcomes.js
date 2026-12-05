// The OUTCOMES period report (BH-9306, BH-9120.2). BH-9120.2 owns this file.
// totals = the period's tiles (lib/outcomes.js flatTotals): `total` is the
// rows the four ranged tables hold, then merged, findings, did not hold, main
// went red. series = findings per bucket. top rows = the newest findings, at
// most mc.period.report_top_rows (fallback 20). Each row opens /outcomes for
// its repo, in the same period.
import { seriesBucket, logKnob } from '../../lib/log-period.js';
import { periodQuery } from '../../lib/period.js';
import { flatTotals, repoFromPrUrl, prNumber, outcomeLabel } from '../../lib/outcomes.js';

export const report = {
  title: 'OUTCOMES',
  load: async (api, period, knobs) => {
    const res = await api.periodGet('/api/outcomes/summary',
      { ...period, compare: true, keep: { series: seriesBucket(period, Date.now()) } });
    const t = flatTotals(res.totals);
    const rows = (res.outcomes || []).filter((o) => o && o.pr && o.outcome)
      .slice(0, logKnob(knobs, 'report_top_rows'))
      .map((o) => {
        const repo = repoFromPrUrl(o.pr) || o.repo || '';
        const n = prNumber(o.pr);
        return {
          id: `${repo.split('/')[1] || repo} #${n === null ? '?' : n} ${outcomeLabel(o.outcome)}`,
          repo, outcome: outcomeLabel(o.outcome), day: o.day || null, recorded: o.created_at || null
        };
      });
    return {
      totals: { total: t.total, merged: t.merged, findings: t.findings, did_not_hold: t.did_not_hold, main_red: t.main_red },
      series: (res.series && res.series.outcomes) || [],
      topRows: rows,
      columns: ['id', 'repo', 'outcome', 'day', 'recorded'],
      rowHref: (r) => `/outcomes?${periodQuery({ from: period.from, to: period.to }, { repo: r.repo })}`
    };
  }
};
