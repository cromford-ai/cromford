// video-frames routes — BH-8845: the fleet store of a video's kept JPEG stills
// (schema.d/202612242030-bh-8845-video-frames.sql). One row per (media key,
// time). A box that replays a paid video (video_contexts, BH-8844) reads its
// images here and makes no download. Both routes sit behind the main bearer
// (HARNESS_SECRET); index.js answers 401 before a handler runs.
//
// GET /api/video-frames?key=<media-key>
//   200 {key, frames: [{at_ms, chars}]} in time order, never the bytes; at most
//   video.frame_list_max rows. An unknown key is 200 with [].
// GET /api/video-frames?key=<media-key>&at_ms=<int>
//   200 {key, at_ms, jpeg_b64}, or 404 {error:"not_found"}.
//   400 on a bad key or at_ms. Reader: vf_pull in bin/lib/video-frames.sh.
//
// PUT /api/video-frames {key, at_ms, jpeg_b64, project, ticket}
//   One frame per request, one upsert on (media_key, at_ms). 400 on a bad key,
//   an at_ms that is not a whole number in range, or a value that is not the
//   base64 of a JPEG. 413 above video.frame_store_max_chars.
//   200 {key, at_ms, stored: true}. Writer: vf_push (exactly these 5 keys).

import { json, d1Guarded } from "../lib/http.js";

// The same rule is in vl_key_ok (bin/lib/video-ledger.sh).
const KEY_RE = /^(loom|youtube|upload|ghasset|gdrive|zoom|fathom|vimeo|att):[A-Za-z0-9_-]{1,128}$/;
// "/9j/" is the base64 of FF D8 FF, the first three bytes of every JPEG.
const JPEG_B64_RE = /^\/9j\/[A-Za-z0-9+/]*={0,2}$/;
// Input validation, not limits on work: a time mark below 10^9 ms (11 days),
// and one text cell for each label.
const AT_MS_RE = /^\d{1,9}$/;
const LABEL_MAX = 128;

// Fallbacks of the settings rows of the same name (seeded with these values).
export const DEFAULTS = {
  "video.frame_store_max_chars": 1000000,
  "video.frame_list_max": 200,
};

export const SQL = {
  setting: `SELECT value FROM settings WHERE key = ?1`,
  list: `SELECT at_ms, chars FROM video_frames WHERE media_key = ?1 ORDER BY at_ms LIMIT ?2`,
  one: `SELECT at_ms, jpeg_b64 FROM video_frames WHERE media_key = ?1 AND at_ms = ?2`,
  upsert: `INSERT INTO video_frames (media_key, at_ms, chars, project, ticket, created_at, jpeg_b64)
           VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
           ON CONFLICT(media_key, at_ms) DO UPDATE SET
             chars = excluded.chars, created_at = excluded.created_at, jpeg_b64 = excluded.jpeg_b64,
             project = COALESCE(excluded.project, video_frames.project),
             ticket = COALESCE(excluded.ticket, video_frames.ticket)`,
};

const bad = (field) => json(400, { error: field });
const label = (v) => (typeof v === "string" && v.trim() !== "" ? v.trim().slice(0, LABEL_MAX) : null);

async function knob(env, key) {
  const row = await env.DB.prepare(SQL.setting).bind(key).first();
  const v = row ? String(row.value).trim() : "";
  return /^\d+$/.test(v) && Number(v) > 0 ? Number(v) : DEFAULTS[key];
}

export const routes = [
  [
    "GET", "/api/video-frames",
    async ({ env, url }) => {
      const key = url.searchParams.get("key") || "";
      if (!KEY_RE.test(key)) return bad("key");
      const at = url.searchParams.get("at_ms");
      if (at !== null && !AT_MS_RE.test(at)) return bad("at_ms");
      return d1Guarded("video_frames", async () => {
        if (at !== null) {
          const row = await env.DB.prepare(SQL.one).bind(key, Number(at)).first();
          return row ? json(200, { key, at_ms: row.at_ms, jpeg_b64: row.jpeg_b64 }) : json(404, { error: "not_found" });
        }
        const max = await knob(env, "video.frame_list_max");
        const { results } = await env.DB.prepare(SQL.list).bind(key, max).all();
        return json(200, { key, frames: results.map((r) => ({ at_ms: r.at_ms, chars: r.chars })) });
      });
    },
  ],
  [
    "PUT", "/api/video-frames",
    async ({ env, t, body }) => {
      const b = body !== null && typeof body === "object" && !Array.isArray(body) ? body : {};
      if (typeof b.key !== "string" || !KEY_RE.test(b.key)) return bad("key");
      if (!Number.isInteger(b.at_ms) || !AT_MS_RE.test(String(b.at_ms))) return bad("at_ms");
      const img = b.jpeg_b64;
      // A length that is not a multiple of 4 is a cut-off value.
      if (typeof img !== "string" || img.length % 4 !== 0 || !JPEG_B64_RE.test(img)) return bad("jpeg_b64 must be the base64 of a JPEG");
      return d1Guarded("video_frames", async () => {
        const max = await knob(env, "video.frame_store_max_chars");
        if (img.length > max) return json(413, { error: "frame too large", chars: img.length, max });
        await env.DB.prepare(SQL.upsert)
          .bind(b.key, b.at_ms, img.length, label(b.project), label(b.ticket), t, img).run();
        return json(200, { key: b.key, at_ms: b.at_ms, stored: true });
      });
    },
  ],
];
