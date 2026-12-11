import { isStr } from '../coord-writes.js';

// idea_ids is an array of at most 50 id strings of at most 80 chars; every
// other field a string. The worker checks the ids themselves and the
// roadmap.wave_max_ideas cap.
const isWaveField = (k, v) => (k === 'idea_ids'
  ? Array.isArray(v) && v.length <= 50 && v.every((s) => typeof s === 'string' && s.length <= 80)
  : isStr(k, v));

export default [
  // BH-7243.3: start (or reuse) a roadmap wave over the selected ideas. The
  // proxy stamps the actor; every other field the browser sends is dropped.
  // claim, release and result are lane-only writes: they have no row here,
  // so a browser gets 405 on them.
  { method: 'POST', path: 'roadmap/waves', body: ['project', 'idea_ids'], ok: isWaveField }
];
