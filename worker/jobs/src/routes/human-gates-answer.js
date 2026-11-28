// human gate digest read and answer — BH-9581 section 3 (BH-9559 slice 2).
//
// GET /api/human-gates/open?order=digest&limit=N
//   The open gates for the daily digest: irreversible first, then
//   defaultable, each oldest created_at first. order is optional; only
//   'digest' is accepted. limit is 1..500, default the settings row
//   human_gate.open_max_rows. Two reads in one DB.batch, each on
//   idx_human_gates_open_created (status, gate_class, created_at) with
//   LIMIT limit+1, so `more` is known without a count.
//   200 {gates:[rows], more}. 400 on a bad order or limit.
//
// POST /api/human-gates/answer {id} | {repo, key}, answer | recommended:true, by
//   Exactly one of a non-blank answer or recommended: true (the stored answer
//   is then the row's own recommended column); else 400.
//   by is 'reply' (a ticket comment) or 'console' (the Gate g-<id> reply);
//   'default' is the sweep's alone and is a 400 here. Answers ONE open row:
//   by id, or by (repo, key) only when that ticket has exactly one open
//   answerable row (lane not hold/parked) on idx_human_gates_key; two or more
//   is changed 0 and `ambiguous: <n>` (the caller names the id). A hold or
//   parked row stays OPEN after an answer (BH-9581 review): the answer is
//   stored, asked_again_at = now and review_at moves one
//   human_gate.hold_review_days window, so the question comes back at its
//   next review date. Only removing the label closes it (POST /close).
//   A conductor row also stays OPEN after an answer (BH-9581 review): the
//   conductor re-derives its park every tick and no answer lifts it, so the
//   answer is stored as a note (answer, answered_by, asked_again_at = now)
//   and the row closes only when the park ends (mc_human_gate_ask -> /close).
//   A needs-human row stays OPEN the same way (BH-9581 review): the pause on
//   the ticket lifts on a `HUMAN-STEP-DONE:` comment (bin/lib/hold.sh), not
//   on this row, so the answer is a note. The row closes (-> /close) when
//   hgr_needs_human posts the tagged done for a `done: <what>` answer
//   (bin/lib/human-gate-release.d/needs-human.sh, BH-9581 r2), or when
//   bin/human-gate-sweep.sh reads a person's done on the thread. A noted row
//   is never defaulted (answered_by is set).
//   200 {changed, gates:[rows]} (changed 0 -> gates []).
//
// POST /api/human-gates/close {repo, key, lane, why, keep_reason?}
//   The cause of a gate went away (the hold label was removed, the PR left
//   its gated state, merged or closed): every open row of (repo, key, lane),
//   except the reason keep_reason, moves to status answered with answered_by
//   NULL (the system, not a person) and answer "closed: <why>", and its
//   question_fp gets the suffix ':closed:<id>', so the same question asked
//   again later is a new open row. It releases nothing. It also closes a
//   DEFAULTED row whose comment is not posted yet (comment_posted 0): the
//   sweep posts and releases only after that stamp, so nobody was told and
//   nothing ran (BH-9581 review: the client replied in plain words before the
//   sweep posted "No reply"). The answer route's answerId adds the same
//   suffix; so does the sweep's default. On
//   idx_human_gates_key. 200 {changed, gates:[rows]}.
// Schema: schema.d/202611121730-bh-9559-human-gates.sql.

import { json, d1Guarded } from "../lib/http.js";
import { settingsRows } from "../lib/settings-cache.js";
import { intSetting } from "./retention.js";
import { rowOut } from "./human-gates-sweep.js";

// Fallback of the settings row human_gate.open_max_rows (seeded 50), 1..500.
const OPEN_MAX_ROWS_DEFAULT = 50;
// The bound of a caller's ?limit= (the same 1..500 range as the row above).
const LIMIT_MAX = 500;
// Field caps are input validation (the size of one text cell), as in
// routes/human-gates.js, not limits on work.
const ANSWER_MAX = 1000;
const REPO_RE = /^[A-Za-z0-9._/-]{1,100}$/;
const KEY_RE = /^[A-Z]+-[0-9]+(\.[0-9]+)?$/;
const LANE_RE = /^[a-z][a-z-]{0,39}$/;
const REASON_RE = /^[a-z0-9_-]{0,64}$/;
const BY = new Set(["reply", "console"]);
// Fallback of the settings row human_gate.hold_review_days (seeded 7), 1..365.
const HOLD_REVIEW_DAYS_DEFAULT = 7;
const isoSeconds = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");

const byCreated = (a, b) => (a.created_at < b.created_at ? -1 : a.created_at > b.created_at ? 1 : a.id - b.id);

export const SQL = {
  // ?1 gate_class, ?2 limit + 1
  open: "SELECT * FROM human_gates WHERE status='open' AND gate_class=?1 ORDER BY created_at LIMIT ?2",
  // ?1 answer (null = the row's recommended), ?2 by, ?3 now, ?4 id. Not a hold/parked row.
  // question_fp gets ':closed:<id>' (as close does): a later re-ask of the
  // same question is a new open row, not this answered one restamped.
  answerId: `UPDATE human_gates SET status='answered', answer=COALESCE(?1, recommended), answered_by=?2, resolved_at=?3,
               question_fp = question_fp || ':closed:' || id
             WHERE status='open' AND id=?4 AND lane NOT IN ('hold','parked','conductor','needs-human') RETURNING *`,
  // ?1 answer, ?2 by, ?3 now, ?4 id. A conductor or needs-human row stays
  // open (the park or the pause lifts it, not the answer).
  answerNoteId: `UPDATE human_gates SET answer=COALESCE(?1, recommended), answered_by=?2, asked_again_at=?3
                 WHERE status='open' AND id=?4 AND lane IN ('conductor','needs-human') RETURNING *`,
  // ?1 answer, ?2 by, ?3 now, ?4 id, ?5 next review_at. A hold/parked row stays open.
  answerHoldId: `UPDATE human_gates SET answer=COALESCE(?1, recommended), answered_by=?2, asked_again_at=?3, review_at=?5
                 WHERE status='open' AND id=?4 AND lane IN ('hold','parked') RETURNING *`,
  // ?1 repo, ?2 key — the open answerable rows of one ticket.
  keyOpen: `SELECT id FROM human_gates WHERE repo=?1 AND key=?2 AND status='open'
            AND lane NOT IN ('hold','parked') ORDER BY id LIMIT 2`,
  // ?1 now, ?2 answer text, ?3 repo, ?4 key, ?5 lane, ?6 reason to keep ('' keeps none)
  // question_fp becomes '<fp>:closed:<id>' so a later re-ask of the same
  // question (the label put back, the PR parked again) inserts a NEW open row
  // through the contract upsert instead of stamping this closed one.
  close: `UPDATE human_gates SET status='answered', answer=?2, answered_by=NULL, resolved_at=?1,
            question_fp = question_fp || ':closed:' || id
          WHERE repo=?3 AND key=?4 AND lane=?5 AND reason <> ?6
            AND status IN ('open','defaulted') AND (status='open' OR comment_posted=0) RETURNING *`,
};

export const routes = [
  [
    "GET", "/api/human-gates/open",
    ({ env, url }) => {
      const order = url.searchParams.get("order");
      if (order !== null && order !== "digest") return json(400, { error: "order" });
      const lRaw = url.searchParams.get("limit");
      if (lRaw !== null && (!/^[0-9]{1,3}$/.test(lRaw) || Number(lRaw) < 1 || Number(lRaw) > LIMIT_MAX)) {
        return json(400, { error: "limit" });
      }
      return d1Guarded("human_gates", async () => {
        let limit = lRaw === null ? null : Number(lRaw);
        if (limit === null) {
          const { byKey } = await settingsRows(env);
          limit = intSetting(byKey, "human_gate.open_max_rows", OPEN_MAX_ROWS_DEFAULT, 1, LIMIT_MAX);
        }
        const [irr, def] = await env.DB.batch([
          env.DB.prepare(SQL.open).bind("irreversible", limit + 1),
          env.DB.prepare(SQL.open).bind("defaultable", limit + 1),
        ]);
        const all = [...((irr && irr.results) || []), ...((def && def.results) || [])];
        return json(200, { gates: all.slice(0, limit).map(rowOut), more: all.length > limit });
      });
    },
  ],
  [
    "POST", "/api/human-gates/answer",
    async ({ env, t, body }) => {
      const b = body && typeof body === "object" ? body : {};
      const byId = Number.isSafeInteger(b.id) && b.id > 0;
      const byKey = !byId && typeof b.repo === "string" && REPO_RE.test(b.repo)
        && typeof b.key === "string" && KEY_RE.test(b.key);
      if (!byId && !byKey) return json(400, { error: "id or repo+key" });
      // Exactly one of a non-blank answer or recommended: true (take the
      // row's own recommended text; the console's `Gate g-<id> 1`).
      const useRec = b.recommended === true;
      const hasAnswer = b.answer !== undefined && b.answer !== null;
      if (useRec === hasAnswer) return json(400, { error: "answer" });
      if (hasAnswer && (typeof b.answer !== "string" || b.answer.trim() === "" || b.answer.length > ANSWER_MAX)) {
        return json(400, { error: "answer" });
      }
      const answer = useRec ? null : b.answer;
      if (!BY.has(b.by)) return json(400, { error: "by" });
      return d1Guarded("human_gates", async () => {
        let id = byId ? b.id : null;
        if (!byId) {
          const open = (await env.DB.prepare(SQL.keyOpen).bind(b.repo, b.key).all()).results || [];
          if (open.length !== 1) return json(200, { changed: 0, gates: [], ...(open.length > 1 ? { ambiguous: open.length } : {}) });
          id = open[0].id;
        }
        let res = await env.DB.prepare(SQL.answerId).bind(answer, b.by, t, id).all();
        if (!(res.results || []).length) res = await env.DB.prepare(SQL.answerNoteId).bind(answer, b.by, t, id).all();
        if (!(res.results || []).length) {
          const { byKey: set } = await settingsRows(env);
          const days = intSetting(set, "human_gate.hold_review_days", HOLD_REVIEW_DAYS_DEFAULT, 1, 365);
          res = await env.DB.prepare(SQL.answerHoldId).bind(answer, b.by, t, id, isoSeconds(Date.parse(t) + days * 86400e3)).all();
        }
        const rows = (res.results || []).sort(byCreated);
        return json(200, { changed: rows.length, gates: rows.map(rowOut) });
      });
    },
  ],
  [
    "POST", "/api/human-gates/close",
    async ({ env, t, body }) => {
      const b = body && typeof body === "object" ? body : {};
      const keep = b.keep_reason === undefined || b.keep_reason === null ? "" : b.keep_reason;
      if (!(typeof b.repo === "string" && REPO_RE.test(b.repo) && typeof b.key === "string" && KEY_RE.test(b.key)
        && typeof b.lane === "string" && LANE_RE.test(b.lane) && typeof keep === "string" && REASON_RE.test(keep)
        && typeof b.why === "string" && b.why.trim() !== "" && b.why.length <= ANSWER_MAX)) {
        return json(400, { error: "repo, key, lane, why" });
      }
      return d1Guarded("human_gates", async () => {
        const res = await env.DB.prepare(SQL.close).bind(t, `closed: ${b.why}`, b.repo, b.key, b.lane, keep).all();
        const rows = (res.results || []).sort(byCreated);
        return json(200, { changed: rows.length, gates: rows.map(rowOut) });
      });
    },
  ],
];
