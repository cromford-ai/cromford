import { useMemo, useRef } from 'preact/hooks';
import { html, Link, useSearchParam, currentSearch } from '../router.js';
import { PageHeadline } from '../ui/line.js';
import { api } from '../api.js';
import { useApi } from '../lib/hooks.js';
import { SortableTable } from '../ui/SortableTable.js';
import { Section, Stat, Skeleton, Empty, ErrorBox, ProjectLink } from '../ui/primitives.js';
import { safeHttpsUrl, minutesSince, fmtNum } from '../lib/format.js';
import {
  projectRows, slowRows, basisNote, fmtSeconds, fmtRate, fmtFrequency, isThin, THIN_SAMPLE,
  doraDelta, doraSeriesCharts, legacyDaysPeriod
} from '../lib/dora.js';
import { parsePeriodQuery, previousPeriod, csvHref } from '../lib/period.js';
import { seriesBucket, logPollMs, logHref, LogReportPanel, useLogPeriod } from '../lib/log-period.js';
import { PeriodPicker } from '../ui/PeriodPicker.js';
import { PeriodChart } from '../ui/PeriodChart.js';
import { report as doraReport } from './period-report.d/dora.js';

// DORA is the screen for the question no other tab asks: where is the TIME
// going? FLEET says what the machines are, NOW says what they are doing,
// OUTCOMES says whether the work held — and none of them can tell you that a
// change takes four days from ticket to main and three of those are spent
// approved, waiting to merge.
//
// EVERY NUMBER NAMES ITS SOURCE. The worker computes each metric and ships an
// `evidence` string with it (which table, which column, which join); this
// screen renders that string in the cell's title and never recomputes a metric
// of its own. A panel deriving its own figures beside an endpoint deriving
// different ones is two answers to one question.
//
// AND IT SAYS WHERE EACH CLOCK STOPS. bin/deploy-train.sh now records every
// verified production departure as a `deploy` ledger row, so lead time ends at
// production and LANDINGS counts departures FOR THE PROJECTS THAT RUN A TRAIN.
// A project without one still ends at the merge, and both facts are a banner on
// this page rather than a footnote — the alternative is one column meaning two
// different things, which is a number people act on that means something other
// than what it says.

const REFRESH_MS = 60000;
const DEFAULT_DAYS = 14;
// BH-11340: the screen reads a period (?from=&to=), not a fixed window. The
// worker route is GET /api/metrics/dora through the coord proxy.
const DORA_PATH = '/api/coord/metrics/dora';

// A reading aid, not a gate. Deliberately NOT the review gate's threshold: that
// number is a DB row that parks repos, and a second copy of it here would drift
// from the one that binds.
const CFR_WARN = 0.15;

// A duration with no samples behind it renders as `—`, never "0s". Zero is the
// most flattering wrong answer a lead-time cell can give.
const dur = (s, n, evidence) => (!n
  ? html`<span class="na" title=${evidence || 'not measurable in this window'}>—</span>`
  : html`<span class="num" title=${evidence || ''}>${fmtSeconds(s)}</span>`);

// `noun` is [singular, plural]: a count reads "8 merges", but 0 stays a bare 0.
const sampleCell = (n, what, noun) => {
  if (!n) return html`<span class="na" title=${`nothing ${what} could be measured in this window`}>0</span>`;
  const text = noun ? `${fmtNum(n)} ${n === 1 ? noun[0] : noun[1]}` : n;
  return isThin(n)
    ? html`<span class="num" style="color:var(--amber)"
        title=${`only ${fmtNum(n)} sample${n === 1 ? '' : 's'} — under ${THIN_SAMPLE} a p90 is just the slowest one of them`}>${text}</span>`
    : html`<span class="num">${text}</span>`;
};

// Every sort accessor below is the RAW number, never the formatted string:
// sorting on "2h" vs "3d" is alphabetical and produces a table whose header
// arrow points one way while the rows say another.
export function projectColumns(ev, days) {
  return [
    {
      key: 'project', label: 'PROJECT', sort: (r) => r.project,
      cell: (r) => (r.project
        ? html`<${ProjectLink} project=${r.project}/>`
        : html`<span class="na" title="no job artifact and no merge-queue row names a project for this repo">unattributed</span>`)
    },
    {
      key: 'leadP50', label: 'TIME FROM START TO MERGE, MEDIAN', raw: 'LEAD p50', sort: (r) => r.leadP50, align: 'right',
      cell: (r) => dur(r.leadP50, r.leadN, ev('lead_time'))
    },
    {
      key: 'leadP90', label: 'TIME FROM START TO MERGE, SLOWEST 1 IN 10', raw: 'LEAD p90', sort: (r) => r.leadP90, align: 'right',
      cell: (r) => dur(r.leadP90, r.leadN, ev('lead_time'))
    },
    {
      key: 'leadN', label: 'BASED ON', unit: 'merges', raw: 'LEAD n', sort: (r) => r.leadN, align: 'right',
      cell: (r) => html`<span title=${basisNote(r)}>${sampleCell(r.leadN, 'a lead time', ['merge', 'merges'])}</span>`
    },
    {
      key: 'perDay', label: 'MERGES PER DAY', raw: 'LANDINGS', sort: (r) => r.perDay, align: 'right',
      // The title is the worker's own basis string, not a sentence of this
      // screen's: the figure means verified production departures for a project
      // whose deploy train records them and merges for one that has none, and a
      // hardcoded label can only ever be right about one of those.
      cell: (r) => html`<span class="num"
        title=${`${r.freqDeployVerified
          ? `${fmtNum(r.freqCount)} verified departure${r.freqCount === 1 ? '' : 's'} carrying ${fmtNum(r.merged)} merge${r.merged === 1 ? '' : 's'}${r.freqFailed ? `, ${fmtNum(r.freqFailed)} that never arrived` : ''}`
          : `${fmtNum(r.merged)} merge${r.merged === 1 ? '' : 's'}`} over ${fmtNum(days)}d — ${r.freqBasis || ''}. ${ev('deployment_frequency')}`}>
        ${fmtFrequency(r.perDay)}</span>`
    },
    {
      key: 'cfr', label: 'FAILED CHANGES', unit: '%', raw: 'CHANGE FAIL', sort: (r) => r.cfr, align: 'right',
      cell: (r) => (r.cfr === null
        ? html`<span class="na" title="nothing merged in this window, so there is no rate to have">—</span>`
        : html`<span class="num" style=${r.cfr >= CFR_WARN ? 'color:var(--amber)' : ''}
            title=${`${r.bad} of ${r.merged} merges did not hold — reverted or reopened, counted once per PR. ${r.mainRed} main-red reported separately and NOT in this rate. ${ev('change_failure')}`}>
            ${fmtRate(r.cfr)}</span>`)
    },
    {
      key: 'ttrP50', label: 'TIME TO RESTORE, MEDIAN', raw: 'RESTORE p50', sort: (r) => r.ttrP50, align: 'right',
      cell: (r) => dur(r.ttrP50, r.ttrN, ev('time_to_restore'))
    },
    {
      key: 'ttrP90', label: 'TIME TO RESTORE, SLOWEST 1 IN 10', raw: 'RESTORE p90', sort: (r) => r.ttrP90, align: 'right',
      cell: (r) => dur(r.ttrP90, r.ttrN, ev('time_to_restore'))
    },
    {
      key: 'unrestored', label: 'OPEN FAILURES', raw: 'OPEN FAIL', sort: (r) => r.unrestored, align: 'right',
      cell: (r) => (r.unrestored
        ? html`<span class="num" style="color:var(--red-lt)"
            title="failures with nothing merged into that repo since — NOT restored, rather than restored instantly">${r.unrestored}</span>`
        : html`<span class="na">0</span>`)
    },
    {
      key: 'laneP50', label: 'APPROVAL TO MERGE, MEDIAN', raw: 'APPROVE→MERGE p50', sort: (r) => r.laneP50, align: 'right',
      cell: (r) => dur(r.laneP50, r.laneN, ev('merge_lane'))
    },
    {
      key: 'laneP90', label: 'APPROVAL TO MERGE, SLOWEST 1 IN 10', raw: 'APPROVE→MERGE p90', sort: (r) => r.laneP90, align: 'right',
      cell: (r) => dur(r.laneP90, r.laneN, ev('merge_lane'))
    },
    {
      key: 'laneN', label: 'BASED ON', unit: 'approvals', raw: 'LANE n', sort: (r) => r.laneN, align: 'right',
      cell: (r) => sampleCell(r.laneN, 'a merge lane', ['approval', 'approvals'])
    }
  ];
}

export function slowColumns() {
  return [
    {
      key: 'pr', label: 'PR', sort: (r) => r.leadS,
      cell: (r) => {
        const href = safeHttpsUrl(r.pr);
        const label = r.repo && r.number ? `${r.repo.split('/')[1]} #${r.number}` : (r.pr || '—');
        return href
          ? html`<a href=${href} target="_blank" rel="noopener noreferrer" class="cell-name">${label}</a>`
          : html`<span class="na">${label}</span>`;
      }
    },
    {
      key: 'project', label: 'PROJECT', sort: (r) => r.project,
      cell: (r) => (r.project ? html`<${ProjectLink} project=${r.project}/>` : html`<span class="na">—</span>`)
    },
    {
      key: 'leadS', label: 'TIME FROM START TO MERGE', raw: 'LEAD', sort: (r) => r.leadS, align: 'right',
      // Both ends of the clock in one title. Two rows in this list can stop on
      // different ones, so neither half may be assumed from the table's header.
      cell: (r) => html`<span class="num"
        title=${`${r.basis === 'pr_first_seen'
          ? 'from when the merge conductor first saw this PR — no build job claims it'
          : 'from when the build job was created'} → ${r.end === 'deploy_verified'
            ? `production verified serving it at ${r.deployedAt || 'the recorded departure'}`
            : 'the merge (no verified production departure recorded for it)'}`}>${fmtSeconds(r.leadS)}</span>`
    },
    {
      key: 'laneS', label: 'APPROVAL TO MERGE', raw: 'APPROVE→MERGE', sort: (r) => r.laneS, align: 'right',
      cell: (r) => (r.laneS === null
        ? html`<span class="na" title="no APPROVE verdict artifact is bound to this PR's job — merged by hand, or approved before that artifact existed">—</span>`
        : html`<span class="num">${fmtSeconds(r.laneS)}</span>`)
    },
    {
      key: 'ticketId', label: 'TICKET', sort: (r) => r.ticketId,
      cell: (r) => (r.ticketId && r.project
        ? html`<${Link} to=${`/p/${encodeURIComponent(r.project)}`} class="cell-name">${r.ticketId}<//>`
        : html`<span class="na">${r.ticketId || '—'}</span>`)
    },
    {
      key: 'jobId', label: 'JOB', sort: (r) => r.jobId,
      cell: (r) => (r.jobId
        ? html`<${Link} to=${`/jobs/${encodeURIComponent(r.jobId)}`} class="cell-name">${r.jobId}<//>`
        : html`<span class="na" title="no coordination job recorded this PR — opened by hand, or before the jobs DB">—</span>`)
    },
    {
      key: 'mergedAt', label: 'MERGED', sort: (r) => minutesSince(r.mergedAt), align: 'right',
      cell: (r) => html`<span class="num" title=${r.mergedAt || ''}>${(r.mergedAt || '—').slice(0, 10)}</span>`
    }
  ];
}

// The two tables are EXPORTED components rather than inline markup so a test
// can render the real thing and read the HTML back — "the headers sort and
// every identity cell links" becomes a thing observed, not assumed. Same
// pattern as KANBAN's PipelineList.
export function DoraProjectTable({ rows, days = DEFAULT_DAYS, evidence = {}, empty }) {
  const ev = (k) => (evidence[k] && evidence[k].evidence) || '';
  return html`<${SortableTable} columns=${projectColumns(ev, days)} rows=${rows}
    rowKey=${(r) => r.project || 'unattributed'}
    rowClass=${(r) => (r.cfr !== null && r.cfr >= CFR_WARN ? 'row--warn' : '')}
    defaultSort="leadP90" defaultDir="desc"
    empty=${empty}/>`;
}

export function DoraSlowestTable({ rows, empty }) {
  return html`<${SortableTable} columns=${slowColumns()} rows=${rows}
    rowKey=${(r) => r.pr}
    defaultSort="leadS" defaultDir="desc"
    empty=${empty}/>`;
}

// The period on the page, in words: "2026-10-01 to 2026-11-01" (UTC, `to`
// exclusive) or "... to now" for an open range.
const periodLabel = (p) => `${p.from.slice(0, 10)} to ${p.to ? p.to.slice(0, 10) : 'now'}`;

// The delta of a tile against the previous period, formatted with the tile's
// own formatter. Null (no compare, or either side not measured) renders nothing.
const deltaOf = (cur, prev, fmt) => {
  const d = doraDelta(cur, prev);
  if (d === null) return null;
  const sign = d > 0 ? '+' : d < 0 ? '−' : '±';
  return html`<span class="stat__delta" style="font-size:11px;margin-left:6px;color:var(--faint)"
    title="change against the previous period of the same length">${sign}${fmt(Math.abs(d))}</span>`;
};
const tile = (main, delta) => (delta ? html`<span>${main}${delta}</span>` : main);

export function DORAScreen() {
  const project = useSearchParam('project');
  // The period: ?from=&to= (the picker and the side menu write it); else an
  // old ?days=N link as an open range of N days; else the
  // mc.period.default_preset knob through useLogPeriod (a failed knob read
  // uses last_7_days). Heard here so a search-only navigate re-renders.
  const { period: urlOrDefault, knobs } = useLogPeriod();
  useSearchParam('compare');
  const daysParam = useSearchParam('days');
  const reportOpen = useSearchParam('report') === '1';
  const search = currentSearch();
  // Held for the life of the link: a `from` that moved with the clock would be
  // a deps change on every poll, and useApi clears the page on a deps change.
  const legacy = useMemo(() => legacyDaysPeriod(daysParam, Date.now()), [daysParam]);
  const period = (parsePeriodQuery(search) ? urlOrDefault : legacy) || urlOrDefault;
  const pFrom = period ? period.from : null;
  const pTo = period ? period.to : null;
  const bucket = period ? seriesBucket(period, Date.now()) : null;
  // The previous period of the same length, for the tile deltas. An open
  // range ends at the minute it was opened, held for the same reason as above.
  const compare = Boolean(period && period.compare);
  const prev = useMemo(() => (compare
    ? previousPeriod({ from: pFrom, to: pTo }, Math.floor(Date.now() / 60000) * 60000) : null), [compare, pFrom, pTo]);

  // The period read and the compare read start together (two useApi, no
  // await between them). The period is a SERVER parameter: the worker's
  // percentiles are computed over it, so a change refetches, and useApi clears
  // the old answer on a deps change. A range that ended does not poll.
  const out = useApi(() => (pFrom
    ? api.periodGet(DORA_PATH, { from: pFrom, to: pTo, keep: { project: project || null, series: bucket } })
    : new Promise(() => {})), [pFrom, pTo, bucket, project], { intervalMs: logPollMs(period, Date.now(), REFRESH_MS) });
  const prevOut = useApi(() => (prev
    ? api.periodGet(DORA_PATH, { from: prev.from, to: prev.to, keep: { project: project || null } })
    : Promise.resolve(null)), [prev && prev.from, prev && prev.to, project]);

  const data = out.data || {};
  const allRows = projectRows(data);
  const rows = allRows.filter((r) => !project || r.project === project);
  // Every project of the period, also when one is picked: the read is filtered,
  // so its own rows name only the picked one. The last list stays while a new
  // read loads. (A worker without `project_names` gives the rows' names.)
  const chipNames = useRef([]);
  if (out.data) chipNames.current = data.project_names || allRows.map((r) => r.project).filter(Boolean);
  const slow = slowRows(rows, { limit: project ? 25 : 10 });
  const totals = data.totals || {};
  const pt = (prevOut.data && prevOut.data.totals) || null;
  const gaps = data.gaps || [];
  // Which projects on screen actually reach production. Named, not implied:
  // "some of these are deploy-verified" is not something a reader can act on.
  const deployed = rows.filter((r) => r.deployVerified && r.project).map((r) => r.project);
  // The evidence strings are identical on every project row (they name tables,
  // not values), so the first row is the whole vocabulary.
  const evidence = (data.projects && data.projects[0]) || {};
  // The worker's own window length (to - from, in days) for the per-day cells.
  const days = data.window && Number.isFinite(Number(data.window.days))
    ? Math.round(Number(data.window.days) * 10) / 10 : DEFAULT_DAYS;
  const label = period ? periodLabel(period) : 'this period';

  const chip = (text, active, to) => html`
    <${Link} to=${to} class=${active ? 'tab tab--on' : 'tab'} aria-current=${active ? 'true' : undefined}>${text}<//>`;

  const loading = out.loading && !out.data;
  const failed = out.error && !out.data;
  const cfrTotal = totals.change_failure_rate;
  // "no data for this period" only when the read succeeded and nothing merged
  // and nothing failed in it; a failed read is the ErrorBox, never "no data".
  const empty = Boolean(out.data) && !Number(totals.merged) && !Number(totals.bad);
  const d = (k, fmt, sub) => (pt ? deltaOf(sub ? sub(totals) : totals[k], sub ? sub(pt) : pt[k], fmt) : null);
  const p50 = (t) => t.lead_time && t.lead_time.p50_s;

  return html`
    <div class="page">
      <${PageHeadline} chip="DORA"
        line1=${out.data ? (empty ? `No merges, ${label}.` : `${totals.merged ?? 0} merged, ${label}. ${fmtFrequency(totals.deploys_per_day)} a day.`) : failed ? 'The DORA read failed.' : 'Reading the delivery numbers.'}
        line2=${out.data && !empty ? `Median start to merge: ${fmtSeconds(p50(totals))}.` : ''}/>
      <div style="display:flex;align-items:center;gap:12px;flex-wrap:wrap">
        <span style="font-size:11px;color:var(--faint)">
          where the time goes. Lead time, how often we land, how often a landing
          comes back, how long until the next one — per project, over a period,
          each number naming the table it came from.
        </span>
      </div>

      <${PeriodPicker} period=${period} knobs=${knobs} oldest=${data.oldest || null} bucket=${true} compare=${true}/>
      <div class="dora-toolbar" style="display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin:10px 0">
        ${period ? html`<a class="btn btn--sm" href=${csvHref(DORA_PATH, { from: pFrom, to: pTo, keep: { project: project || null } })} download>Download CSV</a>` : null}
        ${chip('Period report', reportOpen, logHref('/dora', search, { report: reportOpen ? null : '1' }))}
      </div>
      ${reportOpen && period ? html`<${LogReportPanel} report=${doraReport} period=${period} knobs=${knobs}/>` : null}

      ${failed
        ? null
        : empty
          ? html`<${Empty} title="no data for this period"
              note=${`No PR in the harness-jobs merge ledger merged ${label}${project ? ` for ${project}` : ''}, and no change failed. A wider period may show more.`}/>`
          : html`
      <div class="stats stats--6">
        <${Stat} label=${'MERGED'} value=${out.data ? tile(fmtNum(totals.merged ?? 0), d('merged', fmtNum)) : '…'}/>
        <${Stat} label="START TO MERGE, MEDIAN" value=${out.data ? tile(fmtSeconds(p50(totals)), d(null, fmtSeconds, p50)) : '…'} tone="sm"/>
        <${Stat} label="START TO MERGE, SLOWEST 1 IN 10" value=${out.data ? fmtSeconds(totals.lead_time && totals.lead_time.p90_s) : '…'} tone="sm"/>
        <${Stat} label="MERGES PER DAY" value=${out.data ? fmtFrequency(totals.deploys_per_day) : '…'} tone="sm"/>
        <${Stat} label="FAILED CHANGES" value=${out.data ? tile(fmtRate(cfrTotal), d('change_failure_rate', fmtRate)) : '…'}
          tone=${cfrTotal !== null && cfrTotal !== undefined && cfrTotal >= CFR_WARN ? 'warn' : null}/>
        <${Stat} label="APPROVAL TO MERGE, MEDIAN"
          value=${out.data ? fmtSeconds(totals.merge_lane && totals.merge_lane.p50_s) : '…'} tone="sm"/>
      </div>`}

      ${out.data && !empty && data.series ? html`
        <div class="dora-charts" style="display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,280px),1fr));gap:12px">
          ${doraSeriesCharts(data.series).map((c) => html`
            <${Section} key=${c.key} title=${c.title} note=${`per ${bucket}`}>
              <${PeriodChart} series=${c.series} bucket=${bucket} format=${c.format}/>
            <//>`)}
        </div>` : null}

      ${out.data ? (deployed.length
        ? html`
          <div class="banner">
            <span>
              <b>${deployed.join(', ')} measure${deployed.length === 1 ? 's' : ''} to PRODUCTION.</b>
              <code>bin/deploy-train.sh</code> records each verified departure, so for those
              projects LEAD ends when production actually served the change and LANDINGS counts
              departures rather than merges. Every other project still ends at the merge —
              the BASED ON column says how many merges each figure uses. ${fmtNum(gaps.length)} gap${gaps.length === 1 ? '' : 's'} named at the bottom of this page.
            </span>
          </div>`
        : html`
          <div class="banner banner--warn">
            <span>
              <b>These end at the MERGE, not at the deploy.</b>
              <code>bin/deploy-train.sh</code> verifies that production serves the merged sha and
              writes a <code>deploy</code> ledger row for it, but no departure was recorded in this
              period. So LEAD stops at main, and LANDINGS counts merges, which OVERCOUNTS departures
              because a train carries a batch. ${fmtNum(gaps.length)} gap${gaps.length === 1 ? '' : 's'} named at the bottom of this page.
            </span>
          </div>`) : null}

      <${Section} title="PROJECT" note="in the URL, so a filtered view is a link you can send">
        <div class="tabs" style="flex-wrap:wrap">
          ${chip('ALL PROJECTS', !project, logHref('/dora', search, { project: null }))}
          ${chipNames.current.map((name) => chip(name, project === name, logHref('/dora', search, { project: name })))}
        </div>
      <//>

      <${Section} title="PER PROJECT"
        note=${out.data
          ? `${fmtNum(rows.length)} project${rows.length === 1 ? '' : 's'} landed something, ${label} · hover any figure for the table it came from`
          : 'loading'}>
        ${loading
          ? html`<${Skeleton} rows=${5} height=${20}/>`
          : failed
            ? html`<${ErrorBox} error=${out.error} onRetry=${out.reload}/>`
            : html`<${DoraProjectTable} rows=${rows} days=${days} evidence=${evidence}
                empty=${html`<${Empty} title="NOTHING LANDED IN THIS PERIOD"
                  note=${`No PR in the harness-jobs merge ledger merged ${label}${project ? ` for ${project}` : ''}. A wider period may show more — an empty table here is not a fast fleet.`}/>`}/>`}
      <//>

      <${Section} title="SLOWEST CHANGES"
        note=${out.data
          ? `the ${fmtNum(slow.length)} longest lead time${slow.length === 1 ? '' : 's'} on screen · every row opens its PR, its project and the job that built it`
          : 'loading'}>
        ${loading
          ? html`<${Skeleton} rows=${4} height=${20}/>`
          : html`<${DoraSlowestTable} rows=${slow}
              empty=${html`<${Empty} title="NO LEAD TIME MEASURABLE"
                note="A lead time needs a start: the build job that opened the PR, or the conductor's first sighting of it. Merges with neither are excluded rather than counted at zero."/>`}/>`}
      <//>

      <${Section} title="WHAT THIS CANNOT MEASURE YET"
        note="named on purpose — a metric the fleet cannot compute is reported as missing, never estimated">
        ${gaps.length
          ? html`<div style="display:flex;flex-direction:column;gap:10px">
              ${gaps.map((g) => html`
                <div class="banner" key=${g.metric} style="align-items:flex-start">
                  <span>
                    <b>${g.metric}</b> — missing: <b>${g.missing}</b><br/>
                    <span style="color:var(--faint)">${g.why}</span><br/>
                    <span style="color:var(--faint)">would need: ${g.would_need}</span>
                  </span>
                </div>`)}
            </div>`
          : loading
            ? html`<${Skeleton} rows=${2} height=${20}/>`
            : html`<${Empty} title="NO GAPS REPORTED"
                note="The endpoint ships its own gap list. An empty one means every metric above is computed from a real ledger."/>`}
      <//>
    </div>`;
}
