// What a one-project machine token may do (BH-11971, BH-11951.1). DEFAULT DENY:
// a request with no row here is 403. This is code and not a settings row,
// because the fleet bearer can write a settings row.
//
// A row is [method, matcher signature, bind, extra...]. The route is found
// first, with the worker's own matchRoute, and the row by that route's
// signature, so a path cannot match a row and run another handler. `bind` says
// how the request is tied to the token's project p. Each extra is one more
// check, for a handler that also takes an id or a name that can reach another
// project's row. Every bind and extra answers true, or the request is 403.
//
// Two rules hold for EVERY row, shared ones too: each project that the query,
// the body or a body.rows[] entry names must equal p, and a query parameter
// that a check reads must be there exactly once. An unknown id is 403, not 404.
//
// A token of role lead has its own rows for some routes (LEAD_POLICY in
// machine-token-roles.js). They come before the rows here.
//
// Before you add a row, read its handler: bind the field the handler uses, and
// every other field that can name another project.
// worker/jobs/test/fixtures/machine-token-refused.bh-11951.txt lists the calls
// of a builder that are refused on purpose.
import { matchRoute, matcherSignature } from "./router.js";
import { json, readBody } from "./http.js";
import { ensureColumns, ensureTable } from "./core.js";
import { verifyMachineToken } from "./machine-token.js";
import { LEAD_POLICY, field, fixRound, given, id1, isObj, machineHolder, param, plainId } from "./machine-token-roles.js";
import { SERVICE_MANAGED_KEYS, isProtectedSetting } from "../routes/verdicts.js";
import { participantAuth } from "../routes/participants.js";

const REFUSED = { error: "not allowed for this machine token" };

// One row each, by primary key (test P13 runs EXPLAIN on every one).
export const LOOKUPS = {
  job: "SELECT project FROM jobs WHERE id=?1",
  phase: "SELECT j.project FROM job_phases p JOIN jobs j ON j.id=p.job_id WHERE p.id=?1",
  guard: "SELECT project FROM call_guard WHERE call_id=?1",
  alert: "SELECT project FROM alerts WHERE id=?1",
  repo: "SELECT repo FROM registry_projects WHERE project=?1",
  leadreq: "SELECT * FROM lead_review_requests WHERE id=?1",
};
const lookup = (c, name, id) => c.env.DB.prepare(LOOKUPS[name]).bind(id).first();

// The named segment of the path, as the handler decodes it. A torn escape
// throws, and the dispatcher reads that as a refusal.
const tail = (c, prefix) => decodeURIComponent(c.path.slice(prefix.length));

function namesAnother(c) {
  const rows = field(c, "rows");
  const named = [...c.url.searchParams.getAll("project"), field(c, "project"),
    ...(Array.isArray(rows) ? rows.filter(isObj).map((r) => r.project) : [])];
  return named.some((v) => given(v) && v !== c.p);
}

// ── binds ─────────────────────────────────────────────────────────────────
const shared = () => true;
const query = (c) => param(c, "project") === c.p;
const body = (c) => field(c, "project") === c.p;
const rows = (c) => {
  const r = field(c, "rows");
  return Array.isArray(r) && r.length > 0 && r.every((x) => isObj(x) && x.project === c.p);
};
const segment = (c) => id1(c) === c.p;
const routingOf = (c) => tail(c, "/api/routing/") === c.p;

const ownJob = async (c, id) => { const r = await lookup(c, "job", id); return Boolean(r) && r.project === c.p; };
const job = (c) => ownJob(c, id1(c));
const jobField = (c) => plainId(field(c, "job_id"), 200) && ownJob(c, c.body.job_id);
const phase = async (c) => { const r = await lookup(c, "phase", id1(c)); return Boolean(r) && r.project === c.p; };
const guard = async (c) => {
  if (!plainId(field(c, "call_id"), 128)) return false;
  await ensureTable(c.env, "call_guard");
  const r = await lookup(c, "guard", c.body.call_id);
  return Boolean(r) && r.project === c.p;
};

// A repo is p's when the token says so: the hub signs it, from its fleet.conf.
// A token with no repo claim asks registry_projects, which is empty on a fleet
// that still reads the file (BH-12113). GitHub reads owner/name without case, so
// this does too.
async function ownRepo(c, repo) {
  if (typeof repo !== "string" || !repo) return false;
  const r = c.repo ? { repo: c.repo } : await lookup(c, "repo", c.p);
  return Boolean(r && r.repo) && String(r.repo).toLowerCase() === repo.toLowerCase();
}
const PR_URL_RE = /^https:\/\/github\.com\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\/pull\/[0-9]+$/;
const ownPrUrl = (c, url) => { const m = PR_URL_RE.exec(url ?? ""); return m ? ownRepo(c, m[1]) : false; };
const repoQuery = (c) => ownRepo(c, param(c, "repo"));
const repoBody = (c) => ownRepo(c, field(c, "repo"));
const prQuery = (c) => ownPrUrl(c, param(c, "pr"));

async function leadRow(c, id) {
  await ensureTable(c.env, "lead_review_requests");
  await ensureColumns(c.env, "lead_review_requests");
  const row = await lookup(c, "leadreq", id);
  return row && (await ownRepo(c, row.repo)) ? row : null;
}
const leadRead = async (c) => Boolean(await leadRow(c, id1(c)));
// With no x-participant-token the claim route takes its caller for a trusted
// box. A machine token is not one, so the header must be there; the route then
// checks it.
const leadClaim = async (c) => c.req.headers.has("x-participant-token") && leadRead(c);
// These three routes check only job_id, and GET answers job_id. So the check
// is here: an approved lead reviewer, on the claim that it holds itself.
const leadHeld = async (c) => {
  const row = await leadRow(c, id1(c));
  if (!row) return false;
  const who = await participantAuth(c.req, c.env, "lead-review");
  return who.ok && Boolean(who.machine.name) && row.participant === who.machine.name;
};

// `<p>/KEY`, `<p>#N` and `<p> KEY` are the forms the builder's scripts write.
const ledgerKey = (c, key) => typeof key === "string" && ["/", "#", " "].some((sep) => key.startsWith(c.p + sep));
const ledgerQuery = (c) => ledgerKey(c, param(c, "key"));
const ledgerBody = (c) => ledgerKey(c, field(c, "key"));

const closedSetting = (key) => key.endsWith(".sig") || isProtectedSetting(key) || SERVICE_MANAGED_KEYS.includes(key);
const openSetting = (c) => !closedSetting(tail(c, "/api/settings/"));
const flagScope = (c) => !c.url.searchParams.has("scope") || ["fleet", c.p].includes(param(c, "scope"));

// ── extras ────────────────────────────────────────────────────────────────
// Absent, or a new id, or a row of p: an upsert on an id must not take over
// another project's row.
const newOrOwn = (name, table, value, max) => async (c) => {
  const id = value(c);
  if (!given(id)) return true;
  if (!plainId(id, max)) return false;
  await ensureTable(c.env, table);
  const r = await lookup(c, name, id);
  return !r || r.project === c.p;
};
const jobIdFree = newOrOwn("job", "jobs", (c) => field(c, "id"), 1024);
const jobRefFree = newOrOwn("job", "jobs", (c) => field(c, "job_id"), 128);
const callIdFree = newOrOwn("guard", "call_guard", (c) => field(c, "call_id"), 128);
const alertIdFree = newOrOwn("alert", "alerts", (c) => field(c, "id"), 120);
const alertIdGiven = (c) => given(field(c, "id"));
const noBox = (c) => !c.url.searchParams.has("box"); // with a box the route reads every project's rounds
const repoIfNamed = (c) => !given(field(c, "repo")) || repoBody(c);
// A pr_url artifact is how GET /api/verdict finds a PR's build, so it must name
// p's repo. The kind is read the way the handler reads it.
const ownPrArtifact = (c) => (String(field(c, "artifact_kind") || "").trim().slice(0, 64) !== "pr_url"
  || ownPrUrl(c, typeof field(c, "artifact_ref") === "string" ? c.body.artifact_ref.trim() : null));
// The gate facts of a lead verdict have one writer, POST /api/verdicts.
const noVerdictFact = (c) => !given(field(c, "lead_verdict_word")) && !given(field(c, "lead_verdict_sha"));
// The probes that a build may file (HP_PROBES, bin/lib/hub-probes/common.sh).
// The route also takes the console's own, such as repo-create.
const BUILD_PROBES = ["app-status-write", "app-permissions", "app-installation-repos", "d1-count"];
const ownProbe = (c) => {
  const probe = field(c, "probe"), args = field(c, "args");
  if (!BUILD_PROBES.includes(probe) || !Array.isArray(args)) return false;
  return probe !== "app-status-write" || ownRepo(c, args[0]);
};

// ── the table ─────────────────────────────────────────────────────────────
const JOB = (rest = "") => String.raw`re:/^\/api\/jobs\/([^/]+)${rest}$/`;
const LEAD = (rest = "") => String.raw`re:/^\/api\/lead-reviews\/([^/]+)${rest}$/`;

export const POLICY = [
  // Shared config, read only.
  ["GET", "prefix:/api/catalog/", shared],
  ["GET", "prefix:/api/model-routes/", shared],
  ["GET", "prefix:/api/retry-policies/", shared],
  ["GET", "/api/model-prices", shared],
  ["GET", "/api/route-rules", shared],
  ["GET", "/api/rules", shared],
  ["GET", "/api/contracts", shared],
  ["GET", "/api/review-gate", shared],
  ["GET", "/api/cooldowns", shared],
  ["GET", "/api/participants/whoami", shared], // the route checks x-participant-token
  ["GET", "/api/machine-token/self", shared],
  ["GET", "/api/settings", shared], // the answer is filtered: openSettings()
  ["GET", "prefix:/api/settings/", openSetting],
  ["GET", "prefix:/api/flags/", flagScope],

  // The project is in the path.
  ["GET", "prefix:/api/routing/", routingOf],
  ["GET", String.raw`re:/^\/api\/triage-state\/([^/]+)\/([^/]+)$/`, segment],

  // The project is in the query.
  ["GET", "/api/queue", query],
  ["GET", "/api/jobs", query],
  ["GET", "/api/artifacts", query],
  ["GET", "/api/file-claims", query],
  ["GET", "/api/preplans", query],
  ["GET", "/api/triage-state", query],
  ["GET", "/api/machines", query],
  ["GET", "/api/pool/records", query],
  ["GET", "/api/migration-numbers/holder", query],
  ["GET", "/api/metrics/llm-spend", query],
  ["GET", "/api/metrics/cost-rows", query],
  ["GET", "/api/hub-probe", query],
  ["GET", "/api/conflict-hotspots", query],
  ["GET", "/api/fix-rounds", query, noBox],
  ["GET", "/api/call-guard", query],
  ["GET", "/api/merge-queue", query],
  ["GET", "/api/route-shadow", query],
  ["GET", "/api/route-shadow/bounce", query],
  ["GET", "/api/contract-changes", query],

  // The project is in the body.
  ["POST", "/api/jobs", body, jobIdFree],
  ["POST", "/api/queue", body],
  ["PATCH", "/api/queue", body],
  ["POST", "/api/queue/claim", body],
  ["POST", "/api/preplans", body],
  ["POST", "/api/preplans/retire", body],
  ["POST", "/api/alert-lines", body],
  ["POST", "/api/alerts/note", body, alertIdGiven, alertIdFree],
  ["POST", "/api/lane-starts", body],
  ["POST", "/api/pool/records", body],
  ["POST", "/api/context-packs", body],
  ["POST", "/api/route-shadow", body],
  ["POST", "/api/hub-probe", body, ownProbe],
  ["POST", "/api/call-guard/claim", body, callIdFree],
  ["POST", "/api/agent-call-ledger/begin", body],
  ["POST", "/api/agent-call-ledger/finish", body],
  ["POST", "/api/merge-queue", body, repoIfNamed],
  ["PATCH", "/api/merge-queue", body],
  ["PUT", "/api/triage-state", body],
  ["PUT", "/api/pool-state/claim-machine", body],
  ["POST", "/api/machine-token/console/api/beat", body],
  ["POST", "/api/metrics/cost-rows", rows],
  ["POST", "/api/cost/live", rows],

  // The project comes from a row, by primary key.
  ["PATCH", JOB(), job],
  ["POST", JOB(String.raw`\/events`), job],
  ["POST", JOB(String.raw`\/heartbeat`), job],
  ["POST", JOB(String.raw`\/retry`), job],
  ["POST", JOB(String.raw`\/transcript`), job], // the write only; a read stays refused
  ["GET", JOB(String.raw`\/phases`), job],
  ["POST", JOB(String.raw`\/phases`), job],
  ["POST", JOB(String.raw`\/phases\/close`), job],
  ["GET", JOB(String.raw`\/artifacts`), job],
  ["PUT", JOB(String.raw`\/artifacts`), job, ownPrArtifact],
  ["PUT", JOB(String.raw`\/file-claim`), job],
  ["PATCH", String.raw`re:/^\/api\/phases\/(\d+)$/`, phase],
  ["POST", "/api/steer/take", jobField],
  ["POST", "/api/steer/settle", jobField],
  ["POST", "/api/call-guard/settle", guard],
  ["POST", "/api/fix-rounds/finish", fixRound], // the one round that the token's key names
  ["POST", "/api/fix-rounds/requeue", fixRound],

  // The request names a repo, and ownRepo says whose it is.
  ["GET", "/api/pr-attempts", repoQuery],
  ["GET", "/api/pr-records", repoQuery],
  ["GET", "/api/pr-owners", repoQuery],
  ["GET", "/api/pr-state", repoQuery],
  ["GET", "/api/pr-state/needs-review", repoQuery],
  ["GET", "/api/verdicts", repoQuery],
  ["GET", "/api/issue-records", repoQuery],
  ["GET", "/api/lead-reviews", repoQuery],
  ["GET", "/api/client-approvals", repoQuery],
  ["GET", "/api/verdict", prQuery],
  ["GET", "/api/verdict/history", prQuery],
  ["PUT", "/api/pr-attempts", repoBody],
  ["PUT", "/api/pr-records", repoBody],
  ["PUT", "/api/pr-owners", repoBody],
  ["POST", "/api/pr-state-events", repoBody, noVerdictFact],
  ["POST", "/api/wakes/lane", repoBody],

  // One lead review request of p's repo.
  ["GET", LEAD(), leadRead],
  ["POST", LEAD(String.raw`\/claim`), leadClaim, jobRefFree],
  ["POST", LEAD(String.raw`\/heartbeat`), leadHeld],
  ["POST", LEAD(String.raw`\/release`), leadHeld],
  ["POST", LEAD(String.raw`\/result`), leadHeld],

  // A ledger row has no project column; its key starts with the project.
  ["GET", "/api/ledger", ledgerQuery],
  ["PUT", "/api/ledger", ledgerBody, jobRefFree],
  ["POST", "/api/ledger/claim", ledgerBody],
];
const byRoute = (table) => new Map(table.map(([method, pattern, ...checks]) => [`${method} ${pattern}`, checks]));
const BY_ROUTE = byRoute(POLICY);
const LEAD_BY_ROUTE = byRoute(LEAD_POLICY);

async function allowed(c, checks) {
  if (namesAnother(c)) return false;
  try {
    for (const check of checks) if ((await check(c)) !== true) return false;
    return true;
  } catch (e) {
    if (e instanceof URIError) return false; // a torn escape in the path
    throw e;
  }
}

// GET /api/settings without the rows that guard a verdict or a merge.
async function openSettings(res) {
  if (res.status !== 200) return res;
  const b = await res.json();
  return json(200, { ...b, settings: (b.settings || []).filter((r) => !closedSetting(String(r.key))) });
}

// machineTokenDispatch <ctx> <routes> — null when the bearer is not an hmt1
// token (the body is then unread), else the answer. index.js asks before it
// reads any other credential of the request.
export async function machineTokenDispatch({ req, env, url, path, t }, routes) {
  const token = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "").trim();
  if (!token.startsWith("hmt1.")) return null;
  const claims = await verifyMachineToken(token, env.HARNESS_SECRET, Math.floor(Date.now() / 1000));
  if (!claims) return json(401, { error: "unauthorized" });
  const hit = matchRoute(routes, req.method, path);
  const pattern = hit ? matcherSignature(hit.entry[1]) : "unknown";
  const row = `${req.method} ${pattern}`;
  const lead = claims.r === "lead";
  const checks = (lead && LEAD_BY_ROUTE.get(row)) || BY_ROUTE.get(row);
  const requestBody = checks ? await readBody(req) : null;
  const ctx = { req, env, url, path, t, body: requestBody, m: hit ? hit.m : null,
    ...(lead ? { machineHolder: await machineHolder(token) } : {}) };
  if (!checks || !(await allowed({ ...ctx, ...claims }, checks))) {
    console.warn(`machine-token refused ${req.method} ${pattern} project=${claims.p}`);
    return json(403, REFUSED);
  }
  const res = await hit.handler({ ...ctx, machineToken: claims });
  return pattern === "/api/settings" ? openSettings(res) : res;
}
