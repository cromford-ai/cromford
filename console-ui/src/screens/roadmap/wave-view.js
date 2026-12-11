// BH-7243.3 owns this file.
// The wave page (/roadmap/:project/wave/:id): one read of the wave and its
// source ideas, a skeleton until it answers, and a bounded poll while the
// shaping lane works (requested or shaping). The worker sends the poll
// interval and cap in the answer. Every slice of the draft shows its title,
// body, acceptance tests, spec refs, files, seam files and Blocked-by. Model
// text renders as text nodes only. This view does NOT render WaveActions:
// RoadmapWaveScreen (screens/Roadmap.js) mounts that bar once, under it.
import { useEffect, useRef, useState } from 'preact/hooks';
import { html, Link } from '../../router.js';
import { api, AuthError } from '../../api.js';
import { fmtNum } from '../../lib/format.js';
import { Section, Skeleton } from '../../ui/primitives.js';
import { PageHeadline } from '../../ui/line.js';

// Documented fallback for the poll the GET answer carries: ms from the
// settings row roadmap.wave_view_poll_s (10 s), max from the settings row
// roadmap.wave_view_poll_max (120 polls).
export const WAVE_VIEW_POLL_FALLBACK = { ms: 10000, max: 120 };
const posInt = (v) => Number.isInteger(v) && v >= 1;
export const pollOf = (out) => {
  const p = out && out.poll;
  return {
    ms: p && posInt(p.ms) ? p.ms : WAVE_VIEW_POLL_FALLBACK.ms,
    max: p && posInt(p.max) ? p.max : WAVE_VIEW_POLL_FALLBACK.max
  };
};

const WRAP = 'overflow-wrap:anywhere;word-break:break-word';
const LABEL = 'font-size:var(--fs-xs);color:var(--soft);letter-spacing:.04em;margin-top:8px';
const ideaPath = (project, id) => `/roadmap/${encodeURIComponent(project)}/idea/${encodeURIComponent(id)}`;
const LANE_STATUSES = new Set(['requested', 'shaping']);

const errText = (e) => {
  const why = e && e.body && e.body.error ? e.body.error : (e && e.message) || String(e);
  return e && e.status ? `${why} (http ${e.status})` : why;
};

const slicesOf = (w) => (w.draft && Array.isArray(w.draft.slices) ? w.draft.slices : []);

// The headline's second line: one sentence per status.
function statusLine(w) {
  const n = slicesOf(w).length;
  switch (w.status) {
    case 'requested': return 'Waiting for the shaping lane.';
    case 'shaping': return 'Drafting the wave now.';
    case 'draft': return `Draft ready. ${fmtNum(n)} ${n === 1 ? 'slice' : 'slices'}.`;
    case 'empty': return 'The model found nothing to build in these ideas.';
    case 'failed': return `Drafting failed: ${w.error || 'no error was recorded'}`;
    default: return `This wave is ${w.status}. ${fmtNum(n)} ${n === 1 ? 'slice' : 'slices'}.`;
  }
}

const Items = ({ label, items }) => html`
  <div style=${LABEL}>${label}</div>
  ${Array.isArray(items) && items.length
    ? html`<ul style=${`margin:4px 0;padding-left:20px;${WRAP}`}>${items.map((s, i) => html`<li key=${i}>${String(s)}</li>`)}</ul>`
    : html`<div class="knob__note">none</div>`}`;

function Slice({ s, n }) {
  const blocked = Array.isArray(s.blocked_by) && s.blocked_by.length ? s.blocked_by.map((p) => `slice ${p}`).join(', ') : 'none';
  return html`
    <li data-testid="wave-slice" style=${`margin:0 0 18px;${WRAP}`}>
      <strong>${n}. ${String(s.title || '')}</strong>
      ${s.body ? html`<p style=${`white-space:pre-wrap;margin:6px 0;${WRAP}`}>${String(s.body)}</p>` : null}
      <${Items} label="ACCEPTANCE TESTS" items=${s.acceptance_tests}/>
      <${Items} label="SPEC REFS" items=${s.spec_refs}/>
      <${Items} label="FILES" items=${s.files}/>
      <${Items} label="SEAM FILES" items=${s.seam_files}/>
      <div style=${LABEL}>BLOCKED BY</div>
      <div>${blocked}</div>
    </li>`;
}

export function RoadmapWaveView({ project, id }) {
  // state: {loading} | {wave, ideas, poll} | {missing} | {error}
  const [state, setState] = useState({ loading: true });
  const [gaveUp, setGaveUp] = useState(false);
  // Request versioning (D23): a late answer never overwrites a newer one.
  const seq = useRef(0);
  // True once THIS mount saw the lane hold the wave (requested or shaping).
  // WaveActions reads its wave once on mount, so a draft that lands after
  // that needs a reload before its approve bar shows.
  const sawLane = useRef(false);

  const read = async () => {
    const my = ++seq.current;
    try {
      const out = await api.roadmapWave(project, id);
      if (my !== seq.current) return;
      if (out && out.wave && LANE_STATUSES.has(out.wave.status)) sawLane.current = true;
      setState(out && out.wave
        ? { wave: out.wave, ideas: Array.isArray(out.ideas) ? out.ideas : [], poll: pollOf(out) }
        : { missing: true });
    } catch (e) {
      if (my !== seq.current) return;
      if (e instanceof AuthError) window.dispatchEvent(new CustomEvent('dash:unauthorized'));
      setState(e && e.status === 404 ? { missing: true } : { error: errText(e) });
    }
  };

  // The first read: once per wave. The cleanup bumps the version, so an
  // answer for the old wave (or after unmount) is dropped.
  useEffect(() => {
    setState({ loading: true });
    setGaveUp(false);
    sawLane.current = false;
    read();
    return () => { seq.current += 1; };
  }, [project, id]);

  // The poll: only while the lane has the wave. A move to any other status,
  // and an unmount, both run the cleanup, which stops it.
  const status = state.wave && state.wave.status;
  const polling = LANE_STATUSES.has(status);
  // The newest answer's poll settings; the loop reads them on each tick.
  const poll = useRef(WAVE_VIEW_POLL_FALLBACK);
  if (state.poll) poll.current = state.poll;
  useEffect(() => {
    if (!polling) return undefined;
    let off = false;
    let n = 0;
    let timer = null;
    const tick = async () => {
      if (off) return;
      if (n >= poll.current.max) { setGaveUp(true); return; }
      n += 1;
      await read();
      if (!off) timer = setTimeout(tick, poll.current.ms);
    };
    timer = setTimeout(tick, poll.current.ms);
    return () => { off = true; clearTimeout(timer); };
  }, [polling, project, id]);

  if (state.loading) {
    return html`
      <div class="page" data-testid="roadmap-wave-skeleton" aria-busy="true">
        <${PageHeadline} chip="Wave" line1=${project} line2="Reading the wave."/>
        <${Skeleton} rows=${3} height=${20}/>
      </div>`;
  }
  if (state.missing) {
    return html`
      <div class="page">
        <${PageHeadline} chip="Wave" line1=${project} line2=${`No wave with this id in ${project}.`}/>
      </div>`;
  }
  if (state.error) {
    return html`
      <div class="page">
        <${PageHeadline} chip="Wave" line1=${project} line2="The read failed."/>
        <span class="knob__note knob__note--bad" style=${`max-width:none;${WRAP}`} role="alert">Could not load the wave: ${state.error}</span>
      </div>`;
  }

  const w = state.wave;
  const titles = new Map(state.ideas.map((i) => [i.id, i.title]));
  const slices = slicesOf(w);
  const notes = w.draft && typeof w.draft.notes === 'string' ? w.draft.notes : '';
  return html`
    <div class="page">
      <${PageHeadline} chip="Wave" line1=${project} line2=${statusLine(w)}/>
      ${polling && gaveUp ? html`<span class="knob__note" role="status">Still shaping. Reload the page to check again.</span>` : null}
      ${w.status === 'draft' && sawLane.current ? html`
        <div style="display:flex;flex-wrap:wrap;align-items:center;gap:10px;margin:10px 0" role="status" data-wave-landed>
          <span>The draft is ready. Reload the page to approve or reject it.</span>
          <button type="button" class="btn" style="min-height:44px;min-width:44px" data-action="reload"
            onClick=${() => window.location.reload()}>RELOAD</button>
        </div>` : null}
      ${w.status === 'empty' && w.error ? html`<p style=${WRAP}>${w.error}</p>` : null}
      <${Section} title="SOURCE IDEAS" note="the ideas this wave was drafted from. Open one to read or edit it.">
        <ul style=${`margin:0;padding-left:20px;${WRAP}`}>
          ${(Array.isArray(w.idea_ids) ? w.idea_ids : []).map((iid) => html`
            <li key=${iid} style="min-height:44px;display:flex;align-items:center">
              <${Link} to=${ideaPath(project, iid)}>${titles.get(iid) || iid}<//>
            </li>`)}
        </ul>
      <//>
      ${slices.length ? html`
        <${Section} title="SLICES" note="one future build ticket each, in order.">
          <ol style="margin:0;padding-left:0;list-style:none">
            ${slices.map((s, i) => html`<${Slice} key=${i} s=${s} n=${i + 1}/>`)}
          </ol>
        <//>` : null}
      ${notes ? html`<${Section} title="NOTES"><p style=${`white-space:pre-wrap;${WRAP}`}>${notes}</p><//>` : null}
    </div>`;
}
