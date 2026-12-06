// The COSTS period report (BH-9305, BH-9120.1). BH-9120.1 owns this file.
// totals = model calls in the period (calls as `total`, USD, input and output
// tokens), series = USD per bucket, top rows = the mc.period.report_top_rows
// (fallback 20) costliest calls, read through loadCostsPeriod so the report
// and the COSTS period section send the same query to GET /api/costs/period.
import { logKnob } from '../../lib/log-period.js';
import { periodQuery } from '../../lib/period.js';
import { loadCostsPeriod } from '../../lib/costs-period.js';

const COLUMNS = ['id', 'ts', 'project', 'ticket', 'stage', 'model', 'input_toks', 'output_toks', 'cost_usd'];

export const report = {
  title: 'COSTS',
  load: async (api, period, knobs) => {
    const res = await loadCostsPeriod(api, period,
      { sort: 'cost_usd', dir: 'desc', limit: logKnob(knobs, 'report_top_rows') });
    const t = res.totals || {};
    // A row with no ticket links to the COSTS screen of the same period.
    const costsHref = `/costs?${periodQuery({ from: period.from, to: period.to })}`;
    return {
      totals: { total: Number(t.calls) || 0, usd: t.usd, input_toks: t.input_toks, output_toks: t.output_toks },
      series: res.series || [],
      topRows: (res.rows || []).map((r) => ({
        id: `${r.box}/${r.row_hash}`, ts: r.ts, project: r.project, ticket: r.ticket ?? null,
        stage: r.stage, model: r.model, input_toks: r.input_toks, output_toks: r.output_toks, cost_usd: r.cost_usd
      })),
      columns: COLUMNS,
      rowHref: (r) => (r.ticket ? `/t/${encodeURIComponent(r.ticket)}` : costsHref)
    };
  }
};
