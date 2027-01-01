// What a machine token may do because of the one thing its key names (BH-12116).
// A row here has the form of a POLICY row (machine-token-policy.js), which also
// loads this file. This file imports nothing from it, so there is no cycle.
//
// LEAD_POLICY: a token of role lead does ONE review, of the repo, the PR and the
// full head that it names. For such a token a row here replaces the POLICY row
// of the same route; every other route keeps its POLICY row.
//
// fixRound: a build token with the key FXR-<id>-<ck8>[-r<n>] ends that one fix
// round (bin/lib/fix-round-pool.sh writes the key).
import { ensureColumns, ensureTable, hexOf } from "./core.js";

// One row each, by primary key (test L12b runs EXPLAIN on every one).
export const ROLE_LOOKUPS = {
  review: "SELECT repo, pr, head_sha, participant FROM lead_review_requests WHERE id=?1",
  job: "SELECT project, kind, ticket_id FROM jobs WHERE id=?1",
  round: "SELECT project, cap_key FROM fix_round_jobs WHERE id=?1",
};
const lookup = (c, name, id) => c.env.DB.prepare(ROLE_LOOKUPS[name]).bind(id).first();
const sha256 = async (s) => hexOf(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)));

// ── readers of a request, for both tables ─────────────────────────────────
export const isObj = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
export const given = (v) => v !== undefined && v !== null;
export const field = (c, name) => (isObj(c.body) ? c.body[name] : undefined);
// The one value of a query parameter; null when it is absent or repeated.
export const param = (c, name) => { const v = c.url.searchParams.getAll(name); return v.length === 1 ? v[0] : null; };
export const id1 = (c) => decodeURIComponent(c.m[1]);
// An id the handler would cut or coerce is not the id that was checked.
export const plainId = (v, max) => typeof v === "string" && v !== "" && v.length <= max;

// machineHolder <token> — the name of the machine that holds a review. A token
// is minted before its machine exists, so it cannot name one, but each machine
// has its own token. A participant name has no colon, so it is never equal.
export const machineHolder = async (token) => `machine:${(await sha256(token)).slice(0, 24)}`;

// ── one lead review ───────────────────────────────────────────────────────
const prText = (c) => c.k.split("-")[1]; // verifyMachineToken checked LR-<pr>-<head8>
// GitHub reads owner/name without case, and so does this.
const sameRepo = (c, repo) => typeof repo === "string" && repo.toLowerCase() === c.repo.toLowerCase();
const samePr = (c, pr) => Number.isInteger(pr) && String(pr) === prText(c);

const reviewBody = (c) => sameRepo(c, field(c, "repo")) && samePr(c, field(c, "pr")) && field(c, "head_sha") === c.head;
const reviewQuery = (c) => sameRepo(c, param(c, "repo")) && param(c, "pr") === prText(c) && param(c, "head") === c.head;
// With no head the route lists the PR: a carried answer names an older head.
const reviewList = (c) => (c.url.searchParams.has("head") ? reviewQuery(c) : sameRepo(c, param(c, "repo")) && param(c, "pr") === prText(c));

async function reviewRow(c) {
  await ensureTable(c.env, "lead_review_requests");
  await ensureColumns(c.env, "lead_review_requests");
  const row = await lookup(c, "review", id1(c));
  return row && sameRepo(c, row.repo) && samePr(c, row.pr) && row.head_sha === c.head ? row : null;
}
const reviewOwn = async (c) => Boolean(await reviewRow(c));
const reviewHeld = async (c) => {
  const row = await reviewRow(c);
  return Boolean(row) && row.participant === c.machineHolder;
};
// The holder is this machine; a participant's claim goes with its own token.
const noParticipant = (c) => !c.req.headers.has("x-participant-token");
// Absent, or a new id, or a job of p. The handler trims the id, so a blank at an
// end would hide another project's job from this check.
const jobRefOwn = async (c) => {
  const id = field(c, "job_id");
  if (!given(id)) return true;
  if (!plainId(id, 128) || id !== id.trim()) return false;
  const job = await lookup(c, "job", id);
  return !job || job.project === c.p;
};
// The job that lead-review.sh opened for this head (its key is lr-<pr>-<sha12>).
const reviewJob = async (c) => {
  const job = await lookup(c, "job", id1(c));
  return Boolean(job) && job.project === c.p && job.kind === "lead_review" && job.ticket_id === `lr-${prText(c)}-${c.head.slice(0, 12)}`;
};

// Gate 52 (bin/lib/lead-gates.d/52-ticket-replay.sh) posts a stored MERGE on
// ANOTHER PR, found by ticket key and patch fingerprint, and this token names
// neither. So it stores only a BLOCK, which is never replayed: that PR then
// gets a full review.
const blockWord = (c) => field(c, "verdict") === "BLOCK";

const LEAD = (verb) => String.raw`re:/^\/api\/lead-reviews\/([^/]+)\/${verb}$/`;

export const LEAD_POLICY = [
  ["POST", "/api/lead-reviews/start", noParticipant, reviewBody, jobRefOwn],
  ["POST", LEAD("claim"), noParticipant, reviewOwn, jobRefOwn],
  ["POST", LEAD("heartbeat"), reviewHeld],
  ["POST", LEAD("release"), reviewHeld],
  ["POST", LEAD("result"), reviewHeld],
  ["POST", "/api/lead-ticket-verdicts", reviewBody, blockWord],
  ["GET", "/api/review-plan/context", reviewQuery],
  ["GET", "/api/review-plan/ready", reviewQuery],
  ["GET", "/api/review-plan", reviewList],
  ["POST", "/api/review-plan", reviewBody],
  ["POST", "/api/review-plan/claim", reviewBody],
  ["POST", "/api/review-plan/result", reviewBody],
  ["GET", String.raw`re:/^\/api\/jobs\/([^/]+)\/transcripts$/`, reviewJob],
  ["GET", String.raw`re:/^\/api\/jobs\/([^/]+)\/transcript$/`, reviewJob],
];

// ── one fix round ─────────────────────────────────────────────────────────
const ROUND_KEY_RE = /^FXR-([1-9][0-9]*)-([0-9a-f]{8})(?:-r[1-9][0-9]*)?$/;
export async function fixRound(c) {
  const key = c.r === "build" ? ROUND_KEY_RE.exec(c.k) : null;
  const id = field(c, "id");
  if (!key || !Number.isSafeInteger(id) || String(id) !== key[1]) return false;
  await ensureTable(c.env, "fix_round_jobs");
  const row = await lookup(c, "round", id);
  return Boolean(row) && row.project === c.p && (await sha256(row.cap_key)).slice(0, 8) === key[2];
}
