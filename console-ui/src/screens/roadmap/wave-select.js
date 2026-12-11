// BH-7243.3 owns this file.
// The FLESH OUT A WAVE bar: the board view mounts it with the ids of the
// ideas a person ticked. A click starts a wave (POST /api/roadmap/waves) and
// opens its page; a `reused` answer opens the wave that already exists for
// the same ideas. The cap is the worker's roadmap.wave_max_ideas row, read
// once per project when the first idea is ticked, not on mount: the board
// screen loads with its one roadmap read (roadmap-board.bh-7243 R2). The
// worker's 400 stays the authority, and its max_ideas updates the cap.
import { useEffect, useRef, useState } from 'preact/hooks';
import { html, navigate } from '../../router.js';
import { api, AuthError } from '../../api.js';

// Documented fallback for the settings row roadmap.wave_max_ideas (its seed
// value). Used until the cap read answers, and when it fails.
export const WAVE_MAX_FALLBACK = 8;

// project -> max_ideas, once read. A failed read leaves no entry, so the next
// first tick reads again.
const capMemo = new Map();
const capReads = new Map();
const validCap = (v) => Number.isInteger(v) && v >= 1;

function readCap(project) {
  if (capMemo.has(project)) return Promise.resolve(capMemo.get(project));
  if (!capReads.has(project)) {
    capReads.set(project, api.roadmapWaves(project, { limit: 0 }).then(
      (out) => {
        capReads.delete(project);
        // A cap a 400 already set is newer than this read: keep it.
        if (out && validCap(out.max_ideas) && !capMemo.has(project)) capMemo.set(project, out.max_ideas);
        return capMemo.get(project);
      },
      () => { capReads.delete(project); return undefined; }));
  }
  return capReads.get(project);
}

const BAR = 'display:flex;flex-wrap:wrap;align-items:center;gap:10px;margin:14px 0';
const TAP = 'min-height:44px;min-width:44px';

const errText = (e) => {
  if (e instanceof AuthError) return 'refused: this session may not start a wave';
  const why = e && e.body && e.body.error ? e.body.error : (e && e.message) || String(e);
  return e && e.status ? `${why} (http ${e.status})` : why;
};

export function WaveSelectBar({ project, selected }) {
  const ids = Array.isArray(selected) ? selected : [];
  const n = ids.length;
  const [max, setMax] = useState(() => capMemo.get(project) || WAVE_MAX_FALLBACK);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);
  // One start per click: the ref stops a second click before the re-render.
  const inFlight = useRef(false);
  const live = useRef(true);
  useEffect(() => { live.current = true; return () => { live.current = false; }; }, []);

  // No request while nothing is selected.
  const any = n > 0;
  useEffect(() => {
    if (!any) return undefined;
    let off = false;
    readCap(project).then((cap) => { if (!off && validCap(cap)) setMax(cap); });
    return () => { off = true; };
  }, [project, any]);

  const why = n === 0 ? 'Pick at least one idea.' : n > max ? `Pick at most ${max} ideas.` : null;

  const start = async () => {
    if (inFlight.current || why) return;
    inFlight.current = true;
    setBusy(true);
    setError(null);
    try {
      const out = await api.roadmapStartWave({ project, idea_ids: ids });
      const id = out && out.wave && out.wave.id;
      if (!id) throw new Error('the worker answered no wave id');
      navigate(`/roadmap/${encodeURIComponent(project)}/wave/${encodeURIComponent(id)}`);
    } catch (e) {
      if (e instanceof AuthError) window.dispatchEvent(new CustomEvent('dash:unauthorized'));
      const cap = e && e.body && e.body.max_ideas;
      if (validCap(cap)) {
        capMemo.set(project, cap);
        if (live.current) setMax(cap);
      }
      if (live.current) setError(errText(e));
    } finally {
      inFlight.current = false;
      if (live.current) setBusy(false);
    }
  };

  return html`
    <div data-wave-select style=${BAR} role="group" aria-label="flesh out a wave">
      <span>${n} selected</span>
      <button type="button" class="btn btn--primary" style=${TAP} data-action="flesh-out"
        disabled=${busy || !!why} onClick=${start}>FLESH OUT A WAVE</button>
      ${why ? html`<span class="knob__note">${why}</span>` : null}
      ${error ? html`<span class="knob__note knob__note--bad" style="max-width:none;overflow-wrap:anywhere" role="alert">${error}</span>` : null}
    </div>`;
}
