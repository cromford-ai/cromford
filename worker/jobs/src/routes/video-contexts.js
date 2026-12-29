// video-contexts routes — BH-8844: the fleet store of a paid video transcript
// (schema.d/202612150028-bh-8844-video-contexts.sql). One row per media key.
// A box that finds ok/empty for a key in the once-ledger (kind video_media)
// reads this row and makes no download and no Deepgram call. Both routes sit
// behind the main bearer (HARNESS_SECRET), like every gated family; index.js
// answers 401 before a handler runs.
//
// GET /api/video-contexts?key=<media-key>
//   400 on a key that is not <provider>:<1-128 of [A-Za-z0-9_-]> (KEY_RE).
//   404 {error:"not_found"}. 200 {key, complete, context, updated_at}, context
//   parsed back to the object the writer sent. One statement, by the primary key.
//   Reader: vl_store_get in bin/lib/video-ledger.sh.
//
// PUT /api/video-contexts {key, complete, context, project, ticket}
//   400 on a bad key, a complete that is not 0/1/true/false, or a context that
//   is not a JSON object. 413 when the context JSON is longer than the settings
//   row video.context_max_chars (code fallback 1500000, under the 2,000,000-byte
//   D1 row). One upsert: a partial (complete 0) never replaces a complete row.
//   200 {key, complete, stored}: stored false means a complete row was already
//   there and stays, and complete is then 1.
//   Writer: vl_store_put in bin/lib/video-ledger.sh (exactly these 5 keys).

import { json, d1Guarded } from "../lib/http.js";

// The same rule is in vl_key_ok (bin/lib/video-ledger.sh).
const KEY_RE = /^(loom|youtube|upload|ghasset|gdrive|zoom|fathom|vimeo|att):[A-Za-z0-9_-]{1,128}$/;
// Fallback of the settings row video.context_max_chars (seeded 1500000 in
// schema.d/202612150028-bh-8844-video-contexts.sql).
const MAX_CHARS_KEY = "video.context_max_chars";
const MAX_CHARS_DEFAULT = 1500000;
// Input validation of the two free-text labels (one text cell each), not a
// limit on work.
const LABEL_MAX = 128;

export const SQL = {
  get: `SELECT media_key, context, complete, updated_at FROM video_contexts WHERE media_key = ?1`,
  maxChars: `SELECT value FROM settings WHERE key = ?1`,
  upsert: `INSERT INTO video_contexts (media_key, context, complete, chars, project, ticket, box, created_at, updated_at)
           VALUES (?1, ?2, ?3, ?4, ?5, ?6, NULL, ?7, ?7)
           ON CONFLICT(media_key) DO UPDATE SET
             context = excluded.context, complete = excluded.complete, chars = excluded.chars,
             project = COALESCE(excluded.project, video_contexts.project),
             ticket = COALESCE(excluded.ticket, video_contexts.ticket),
             updated_at = excluded.updated_at
           WHERE video_contexts.complete = 0 OR excluded.complete = 1`,
};

const bad = (field) => json(400, { error: field });
const isObj = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const label = (v) => (typeof v === "string" && v.trim() !== "" ? v.trim().slice(0, LABEL_MAX) : null);
const completeOf = (v) => (v === 1 || v === true ? 1 : v === 0 || v === false ? 0 : null);

export const routes = [
  [
    "GET", "/api/video-contexts",
    async ({ env, url }) => {
      const key = url.searchParams.get("key") || "";
      if (!KEY_RE.test(key)) return bad("key");
      return d1Guarded("video_contexts", async () => {
        const row = await env.DB.prepare(SQL.get).bind(key).first();
        if (!row) return json(404, { error: "not_found" });
        let context;
        try { context = JSON.parse(row.context); } catch { return json(503, { error: "video_contexts row is not JSON", key }); }
        return json(200, { key, complete: row.complete ? 1 : 0, context, updated_at: row.updated_at });
      });
    },
  ],
  [
    "PUT", "/api/video-contexts",
    async ({ env, t, body }) => {
      const b = isObj(body) ? body : {};
      if (typeof b.key !== "string" || !KEY_RE.test(b.key)) return bad("key");
      const complete = completeOf(b.complete);
      if (complete === null) return bad("complete must be 0 or 1");
      if (!isObj(b.context)) return bad("context must be an object");
      const text = JSON.stringify(b.context);
      return d1Guarded("video_contexts", async () => {
        const s = await env.DB.prepare(SQL.maxChars).bind(MAX_CHARS_KEY).first();
        const v = s ? String(s.value).trim() : "";
        const max = /^\d+$/.test(v) && Number(v) > 0 ? Number(v) : MAX_CHARS_DEFAULT;
        if (text.length > max) return json(413, { error: "context too large", chars: text.length, max });
        const res = await env.DB.prepare(SQL.upsert)
          .bind(b.key, text, complete, text.length, label(b.project), label(b.ticket), t).run();
        const stored = !!(res && res.meta && res.meta.changes);
        // Not stored only when the row was complete and this PUT was a partial.
        return json(200, { key: b.key, complete: stored ? complete : 1, stored });
      });
    },
  ],
];
