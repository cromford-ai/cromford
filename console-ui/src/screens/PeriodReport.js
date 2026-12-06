// The printable period report (BH-9305, BH-9120.1): /reports/period?screen=<id>&from=&to=.
// `screen` picks a seam of REPORTS (src/screens/period-report.d/). A null or
// unknown seam says so. No `from` in the URL uses the default period
// (useLogPeriod). LogReportPanel draws the totals, the PeriodChart, the top
// rows and the Print button; period-report.css hides the app shell in print.

import { html, Link, useSearchParam } from '../router.js';
import { Empty, Skeleton } from '../ui/primitives.js';
import { PageHeadline } from '../ui/line.js';
import { periodQuery } from '../lib/period.js';
import { useLogPeriod, LogReportPanel } from '../lib/log-period.js';
import { REPORTS } from './period-report.d/index.js';

// The screen each seam reports on, for the back link.
const SCREENS = {
  costs: ['/costs', 'COSTS'], outcomes: ['/outcomes', 'OUTCOMES'], dora: ['/dora', 'DORA'],
  ci: ['/ci', 'CI'], utilization: ['/utilization', 'UTIL'], jobs: ['/jobs', 'JOBS'],
  lanes: ['/lane-runs', 'LANES'], history: ['/history', 'HISTORY'], commands: ['/history/commands', 'COMMAND LOG']
};

export function PeriodReportScreen() {
  const screen = useSearchParam('screen') || '';
  const { period, knobs } = useLogPeriod();
  const report = Object.prototype.hasOwnProperty.call(REPORTS, screen) ? REPORTS[screen] : null;
  const target = Object.prototype.hasOwnProperty.call(SCREENS, screen) ? SCREENS[screen] : null;
  let body;
  if (!report) body = html`<${Empty} title="No period report for this screen yet" note="pick a report from a screen's Period report link."/>`;
  else if (!period) body = html`<${Skeleton} rows=${4} height=${20}/>`;
  else body = html`<${LogReportPanel} report=${report} period=${period} knobs=${knobs}/>`;
  const back = target
    ? html`<${Link} to=${`${target[0]}${period ? `?${periodQuery(period)}` : ''}`} class="btn btn--sm period-report__back">← ${target[1]}<//>`
    : null;
  return html`
    <div class="page period-report" data-screen="period-report">
      ${back ? html`<div class="period-report__nav">${back}</div>` : null}
      <${PageHeadline} chip="Period report" line1=${report ? `${report.title} in a period.` : 'No report picked.'}
        line2=${period ? `${period.from} → ${period.to || 'now'}` : 'Reading the period.'}/>
      ${body}
    </div>`;
}
