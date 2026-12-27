// harness-jobs — the inbound PR link of the hosted board (BH-8923).
//
// A `pull_request` delivery to POST /webhooks/github whose title or body has a
// line `Fixes <KEY>` / `Closes <KEY>` / `Refs <KEY>` for a ticket of the hosted
// board of the PR repo's project (a hosted ticket, source = 'hosted') gets:
//   - on open: a `PR: <url>` comment by the system actor; for Refs the comment
//     is `Refs PR <owner/repo>#<n>`, with no PR url, because
//     bin/merged-ticket-advance.sh moves a ticket on a comment that holds one,
//   - a `pr_linked` event (and its webhook fan-out, lib/hosted-board-webhooks.js),
//   - for Fixes/Fixed/Closes/Closed only: one wake row, kind `hosted-board-pr`,
//     key `<KEY>.pr<n>`, event `hosted-board.pr.<opened|merged>`.
// The worker never moves a ticket. The hub's wake loop hands the wake to
// bin/hosted-board-pr-link.sh, and bin/board-closeout.sh (pr-link mode) is the
// only mover. Doc: docs/HOSTED-BOARD-WEBHOOKS.md.
//
// ONCE. Each (repo, PR, opened|merged, KEY, moves or Refs) is one row in the once-ledger
// hosted_board_idem (UNIQUE (project, idem_key)), the FIRST statement of its
// batch. D1 runs a batch as one transaction, so a re-delivery, a new delivery
// id for the same action, or an `edited` after `opened` fails on that key and
// writes nothing. An edit from Refs to Fixes is a new key, so it still moves. Retention: the idem rule of BH-8918 (180 days).
//
// RETRY. A batch that fails for another reason runs once more. That is safe: if
// the first try did commit, the second fails on the ledger key.
//
// READS (only when the title or body names a key): the knob read and the
// project read in parallel, then one ticket read per hosted project of the
// repo (in parallel). Then one batch per found key. Never throws.

import { webhookKnobs, fanOutStmt } from "./hosted-board-webhooks.js";
import { EVENT_INSERT_SQL, IDEM_INSERT_SQL } from "./hosted-board.js";

// Fixes, Fixed, Closes, Closed move the ticket; Refs links only (plan A1).
export const KEYWORD_MOVES = { fixes: true, fixed: true, closes: true, closed: true, refs: false };

const KEY = "[A-Za-z][A-Za-z0-9]{0,15}-[1-9][0-9]{0,8}(?![A-Za-z0-9_])";
const LINK_RE = new RegExp(`\\b(fixes|fixed|closes|closed|refs)\\b:?\\s+(${KEY}(?:\\s*,\\s*${KEY})*)`, "gi");
const KEY_RE = new RegExp(KEY, "g");

// The hosted projects of a repo: a registry row whose board prefix is this
// worker's hosted board for that project (fleet.conf column 4). The projects
// table is a few dozen rows: no index.
export const PR_LINK_PROJECTS_SQL =
  "SELECT project FROM projects WHERE lower(repo) = lower(?1) AND board_api_prefix = '/api/hosted-board/' || project";
// The live HOSTED tickets of one project among the keys
// (ux_hosted_board_tickets_key). A mirrored ticket (source not 'hosted') is
// skipped like an unknown key: the hosted API refuses writes to it (plan A12).
export const PR_LINK_TICKETS_SQL =
  "SELECT id, key FROM hosted_board_tickets WHERE project = ?1 AND key IN (SELECT value FROM json_each(?2)) AND archived_at IS NULL AND source = 'hosted'";
// The wake's `minute` is the once bucket 'pr-link:<opened|merged>', not the
// webhook minute (the precedent is 'nudge:<dedupe>' in routes/wakes.js): the
// dedupe index is (repo, kind, key, minute) and the key is `<KEY>.pr<n>` for
// both actions, so an open and a merge in one minute must not share a bucket.
// The once-ledger above already makes each (PR, action, key) one batch.
const WAKE_SQL = `INSERT INTO wakes (repo, kind, key, event, minute, at) VALUES (?1,?2,?3,?4,?5,?6)
  ON CONFLICT(repo, kind, key, minute) DO NOTHING`;

export const WAKE_KIND = "hosted-board-pr";
export const SYSTEM_ACTOR = { kind: "system", id: "system", name: "GitHub PR link" };

// The links of a PR title and body: [{key, keyword, moves}], keys upper-cased,
// one row per key (a moving keyword beats Refs), first seen first, at most
// `max`. Fenced code blocks and HTML comments are not read.
export function prLinksOf(title, body, max = Infinity) {
  const strip = (s) => String(s ?? "")
    .replace(/```[\s\S]*?(```|$)/g, " ")
    .replace(/<!--[\s\S]*?(-->|$)/g, " ");
  const text = `${strip(title)}\n${strip(body)}`;
  const byKey = new Map();
  for (const m of text.matchAll(LINK_RE)) {
    const keyword = m[1].toLowerCase();
    const moves = KEYWORD_MOVES[keyword];
    for (const k of m[2].match(KEY_RE) || []) {
      const key = k.toUpperCase();
      const had = byKey.get(key);
      if (!had) byKey.set(key, { key, keyword, moves });
      else if (moves && !had.moves) byKey.set(key, { key, keyword, moves });
    }
  }
  return [...byKey.values()].slice(0, max);
}

// "opened" | "merged" | null for a pull_request payload (plan A4).
export function prActionOf(payload) {
  const a = String((payload && payload.action) || "");
  const p = (payload && payload.pull_request) || {};
  if (["opened", "reopened", "ready_for_review"].includes(a)) return "opened";
  if (a === "edited" && p.state === "open") return "opened";
  if (a === "closed" && p.merged === true) return "merged";
  return null;
}

const isDuplicate = (e) => /UNIQUE constraint failed: hosted_board_idem/.test(String(e && e.message));

function linkStmts(env, { project, row, link, repo, num, url, action, t }) {
  const idemKey = `pr-link:${repo}#${num}:${action}:${row.key}${link.moves ? "" : ":refs"}`;
  const note = link.moves ? `PR: ${url}` : `Refs PR ${repo}#${num}`;
  const stmts = [
    env.DB.prepare(IDEM_INSERT_SQL).bind(project, idemKey, "WEBHOOK", "/webhooks/github", "pr-link", 200, "{}", t),
  ];
  if (action === "opened") {
    stmts.push(
      env.DB.prepare(`INSERT INTO hosted_board_comments (id, project, ticket_id, author_kind, author_id, author_name, body, is_internal, created_at)
        VALUES (?1,?2,?3,?4,?5,?6,?7,0,?8)`)
        .bind(crypto.randomUUID(), project, row.id, SYSTEM_ACTOR.kind, SYSTEM_ACTOR.id, SYSTEM_ACTOR.name, note, t),
      env.DB.prepare(`UPDATE hosted_board_tickets SET comment_count=comment_count+1, last_activity_at=?1, updated_at=?1
        WHERE id=?2 AND project=?3`).bind(t, row.id, project),
    );
  }
  // The event, then its fan-out DIRECTLY after it (it reads last_insert_rowid()).
  stmts.push(
    env.DB.prepare(EVENT_INSERT_SQL).bind(project, row.id, "pr_linked", SYSTEM_ACTOR.id,
      JSON.stringify({ pr: url, number: num, action, keyword: link.keyword }), t),
    fanOutStmt(env, project, t),
  );
  if (link.moves) {
    stmts.push(env.DB.prepare(WAKE_SQL).bind(repo, WAKE_KIND, `${row.key}.pr${num}`, `hosted-board.pr.${action}`, `pr-link:${action}`, t));
  }
  return stmts;
}

// Records the links of one GitHub delivery. Never throws; the receiver's
// answer does not depend on it. -> { linked, duplicate, failed }.
export async function recordHostedBoardPrLinks(env, t, event, payload) {
  const out = { linked: 0, duplicate: 0, failed: 0 };
  try {
    if (event !== "pull_request") return out;
    const action = prActionOf(payload);
    if (!action) return out;
    const p = payload.pull_request || {};
    const links = prLinksOf(p.title, p.body);
    if (!links.length) return out;
    const repo = String((payload.repository && payload.repository.full_name) || "");
    const num = Number(payload.number ?? p.number);
    if (!repo || !Number.isInteger(num) || num < 1) return out;
    const url = typeof p.html_url === "string" && p.html_url.startsWith("https://")
      ? p.html_url : `https://github.com/${repo}/pull/${num}`;

    const [k, projects] = await Promise.all([
      webhookKnobs(env),
      env.DB.prepare(PR_LINK_PROJECTS_SQL).bind(repo).all(),
    ]);
    const capped = links.slice(0, k.prLinkKeysMax);
    const byKey = new Map(capped.map((l) => [l.key, l]));
    const keys = JSON.stringify([...byKey.keys()]);
    const found = await Promise.all((projects.results || []).map(async ({ project }) => {
      const r = await env.DB.prepare(PR_LINK_TICKETS_SQL).bind(project, keys).all();
      return (r.results || []).map((row) => ({ project, row }));
    }));

    await Promise.all(found.flat().map(async ({ project, row }) => {
      const link = byKey.get(row.key);
      try {
        const write = () => env.DB.batch(linkStmts(env, { project, row, link, repo, num, url, action, t }));
        await write().catch((e) => { if (isDuplicate(e)) throw e; return write(); });
        out.linked++;
      } catch (e) {
        if (isDuplicate(e)) { out.duplicate++; return; }
        out.failed++;
        console.warn(`hosted-board pr-link: ${project} ${row.key} ${repo}#${num} ${action} not linked: ${String((e && e.message) || e).slice(0, 200)}`);
      }
    }));
  } catch (e) {
    out.failed++;
    console.warn(`hosted-board pr-link: delivery not read: ${String((e && e.message) || e).slice(0, 200)}`);
  }
  return out;
}
