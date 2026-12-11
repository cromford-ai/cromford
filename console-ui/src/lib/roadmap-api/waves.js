// BH-7243.3 owns this file.
// The roadmap wave calls, spread into `api` (src/api.js). The start goes
// through the coord proxy, which stamps the actor; a `reused:true` answer is
// the wave that already exists for the same ideas. roadmapWaves with limit 0
// reads only max_ideas (the roadmap.wave_max_ideas settings row).
export const wavesApi = ({ get, post, coordPath }) => ({
  roadmapStartWave: ({ project, idea_ids }) => post(coordPath('/api/roadmap/waves'), { project, idea_ids }),
  roadmapWave: (project, id) =>
    get(coordPath(`/api/roadmap/waves/${encodeURIComponent(id)}?${new URLSearchParams({ project })}`)),
  roadmapWaves: (project, { limit } = {}) =>
    get(coordPath(`/api/roadmap/waves?${new URLSearchParams({ project, ...(limit === undefined ? {} : { limit: String(limit) }) })}`))
});
