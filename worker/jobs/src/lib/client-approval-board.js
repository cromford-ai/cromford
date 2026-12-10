// The product board seam (BH-9900): the ONLY worker file that calls a product
// board. routes/client-approvals.js calls fetchApproval; tests replace
// globalThis.fetch with a stub (the signal-probe.js precedent).
//
// boardConfig(env, repo) -> {base, token} | null
//   Reads the worker secret CLIENT_APPROVAL_BOARDS, a JSON object keyed by the
//   lowercased owner/name: {"example-org/project-3": {"base": "https://…/api/feature-board",
//   "token": "…"}}. The base must be https:, with no userinfo, no port, no query
//   and no hash. A missing secret, bad JSON, no entry, a bad base or an empty
//   token is null. An operator sets the secret with `wrangler secret put`; a box
//   cannot write it, so a box cannot point the worker at a server that says
//   "approved".
// fetchApproval({base, token, pr, head, timeoutMs}) -> {status, body, error}
//   ONE GET {base}/approvals?prNumber=<pr>&headSha=<head> with
//   Authorization: Bearer <token>, redirect:'manual' (a redirect is an answer,
//   never followed, so the token never goes to a second host) and an
//   AbortController timeout. body is the parsed JSON of a 2xx answer, read to at
//   most 16 KB; BODY_UNREADABLE when it is not JSON or is larger. A thrown fetch
//   is {status:null, error:'timeout'|'network'}. Nothing here logs the token or
//   the body.
// classifyApproval({status, body, error}, {repo, pr, head}, {nameMax, reasonMax}) (pure)
//   -> {result:'pending'} | {result:'approved', approverName, approvalUrl}
//    | {result:'hold', approverName, reason} | {result:'mismatch'}
//    | {result:'board-error', board_status}
//   The decision rule: approved needs decision exactly `approved`, prNumber
//   equal as an integer ("12" is 12), headSha equal case-folded, and the
//   project or repo field, when present, equal to the repo or to its name part
//   case-folded. A 2xx object whose decision is not exactly approved or hold is
//   a board error; one with that decision but another PR, head or repo (or
//   none) is a mismatch.

// Fallback of the settings row client_approval_board.confirm_timeout_ms.
export const CONFIRM_TIMEOUT_MS_DEFAULT = 10000; // row client_approval_board.confirm_timeout_ms

// Input validation of one answer body, not a work limit: the board answers a
// few hundred bytes. A larger answer is a board error.
export const BODY_MAX_BYTES = 16 * 1024;
export const APPROVAL_URL_MAX = 500;
export const BODY_UNREADABLE = Symbol("body-unreadable");

const isObj = (v) => v !== null && typeof v === "object" && !Array.isArray(v);

export function boardConfig(env, repo) {
  const raw = env && env.CLIENT_APPROVAL_BOARDS;
  if (typeof raw !== "string" || raw.trim() === "") return null;
  let all;
  try { all = JSON.parse(raw); } catch { return null; }
  if (!isObj(all)) return null;
  const entry = all[String(repo || "").toLowerCase()];
  if (!isObj(entry) || typeof entry.base !== "string" || typeof entry.token !== "string") return null;
  const token = entry.token.trim();
  if (token === "" || /\s/.test(token)) return null;
  const rawBase = entry.base.trim();
  if (/[?#]/.test(rawBase)) return null;
  let u;
  try { u = new URL(rawBase); } catch { return null; }
  if (u.protocol !== "https:" || u.username || u.password || u.port || u.search || u.hash) return null;
  return { base: `${u.origin}${u.pathname.replace(/\/+$/, "")}`, token };
}

// The answer text, at most max bytes; null when it is longer.
async function readCapped(res, max) {
  if (!res.body) return "";
  const reader = res.body.getReader();
  const chunks = [];
  let n = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    n += value.byteLength;
    if (n > max) {
      try { await reader.cancel(); } catch { /* the answer is refused either way */ }
      return null;
    }
    chunks.push(value);
  }
  const buf = new Uint8Array(n);
  let at = 0;
  for (const c of chunks) { buf.set(c, at); at += c.byteLength; }
  return new TextDecoder().decode(buf);
}

export async function fetchApproval({ base, token, pr, head, timeoutMs }) {
  const url = `${base}/approvals?prNumber=${encodeURIComponent(String(pr))}&headSha=${encodeURIComponent(String(head))}`;
  const ms = Number.isInteger(timeoutMs) && timeoutMs > 0 ? timeoutMs : CONFIRM_TIMEOUT_MS_DEFAULT;
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), ms);
  try {
    const res = await fetch(url, {
      method: "GET",
      headers: { authorization: `Bearer ${token}`, accept: "application/json" },
      redirect: "manual",
      signal: ac.signal,
    });
    const status = res.status;
    if (status < 200 || status > 299) {
      try { await res.body?.cancel(); } catch { /* not read */ }
      return { status, body: null, error: null };
    }
    const text = await readCapped(res, BODY_MAX_BYTES);
    if (text === null) return { status, body: BODY_UNREADABLE, error: null };
    let body;
    try { body = JSON.parse(text); } catch { body = BODY_UNREADABLE; }
    return { status, body, error: null };
  } catch (e) {
    const name = e && e.name;
    return { status: null, body: null, error: name === "AbortError" || name === "TimeoutError" || ac.signal.aborted ? "timeout" : "network" };
  } finally {
    clearTimeout(timer);
  }
}

// An integer PR number from a number or a digit string, else null.
function prNumberOf(v) {
  if (typeof v === "number") return Number.isInteger(v) ? v : null;
  if (typeof v === "string" && /^\d{1,9}$/.test(v.trim())) return Number(v.trim());
  return null;
}

function repoMatches(v, repo) {
  if (v === undefined || v === null) return true;
  if (typeof v !== "string") return false;
  const got = v.trim().toLowerCase();
  const full = String(repo).toLowerCase();
  return got === full || got === full.split("/")[1];
}

const cut = (v, max) => (typeof v === "string" ? v.trim().slice(0, max).trim() : "");

function approvalUrlOf(v) {
  if (typeof v !== "string") return null;
  const s = v.trim();
  if (!s.startsWith("https://") || s.length > APPROVAL_URL_MAX || /\s/.test(s)) return null;
  try { return new URL(s).protocol === "https:" ? s : null; } catch { return null; }
}

export function classifyApproval(answer, { repo, pr, head }, { nameMax = 80, reasonMax = 500 } = {}) {
  const status = answer ? answer.status : null;
  if (!answer || status === null || status === undefined) return { result: "board-error", board_status: (answer && answer.error) || "network" };
  if (status === 404) return { result: "pending" };
  if (status < 200 || status > 299) return { result: "board-error", board_status: status };
  const b = answer.body;
  if (!isObj(b)) return { result: "board-error", board_status: status };
  if (b.decision !== "approved" && b.decision !== "hold") return { result: "board-error", board_status: status };
  const prOk = prNumberOf(b.prNumber) === pr;
  const headOk = typeof b.headSha === "string" && b.headSha.toLowerCase() === String(head).toLowerCase();
  if (!prOk || !headOk || !repoMatches(b.project, repo) || !repoMatches(b.repo, repo)) return { result: "mismatch" };
  const approverName = cut(b.approverName, nameMax);
  if (b.decision === "hold") {
    const reason = cut(b.reason ?? b.note, reasonMax);
    return { result: "hold", approverName: approverName || null, reason: reason || null };
  }
  if (approverName === "") return { result: "board-error", board_status: status };
  return { result: "approved", approverName, approvalUrl: approvalUrlOf(b.approvalUrl) };
}
