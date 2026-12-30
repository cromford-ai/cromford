// Who is calling (BH-11974, part of BH-11954).
//
// HARNESS_SECRET is one string that every machine holds, so on its own it says
// nothing about the caller. A caller token says who: the hub mints it
// (routes/caller.js), the worker signs it, and only the worker can verify it.
//
//   hc1.<base64url JSON>.<hex HMAC-SHA256>      sent as Authorization: Bearer
//
// Claims: k kind, n name, p project names (["*"] for hub and operator only), j
// job or purpose (optional), iat and exp in epoch seconds. The HMAC key is
// sigKeyOf(env), the key verdict and setting signatures use, and the signed
// text starts with its own prefix, so none of the three verifies as another.
// The check reads no D1.
//
// index.js asks callerOf, then allowCaller with the route's rule, and passes
// the caller to the handler. A handler whose rule says `:own` binds the row
// itself, with ownBox or ownProject.
import { hmacSha256Hex, hexEqual, laneName } from "./core.js";
import { bearerOk, json } from "./http.js";
import { normActor } from "./box-command-args.js";
import { ownerProof } from "./owner-proof.js";
import { leadTokenOk, sigKeyOf } from "../routes/verdicts.js";
import { TOKEN_KINDS } from "./route-families.js";
import { tokenRevoked } from "./caller-policy.js";
import { participantCaller } from "./caller-participant.js";

// Wire-format bounds of the token, not business parameters.
const MAX_PROJECTS = 40;
const TOKEN_RE = /^hc1\.([A-Za-z0-9_-]{1,8192})\.([0-9a-f]{64})$/;
const JOB_RE = /^[a-z0-9-]{1,64}$/;
const ANY_PROJECT = ["hub", "operator"];

const sigMessage = (b64) => `bh-caller-v1\n${b64}`;
const seconds = (t) => Math.floor(Date.parse(t) / 1000);
const exactName = (v) => typeof v === "string" && v !== "" && laneName(v) === v;

function encode(claims) {
  let bin = "";
  for (const b of new TextEncoder().encode(JSON.stringify(claims))) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
function decode(b64) {
  try {
    const bin = atob(b64.replace(/-/g, "+").replace(/_/g, "/"));
    return JSON.parse(new TextDecoder().decode(Uint8Array.from(bin, (c) => c.charCodeAt(0))));
  } catch { return null; }
}

// null when the claims are good, else the reason. Mint and verify both ask it.
export function claimsError(c) {
  if (!c || typeof c !== "object" || Array.isArray(c)) return "claims must be an object";
  if (!TOKEN_KINDS.includes(c.k)) return `kind must be one of ${TOKEN_KINDS.join(", ")}`;
  if (!exactName(c.n)) return "name must match [A-Za-z0-9._-]{1,64}";
  if (!Array.isArray(c.p) || c.p.length > MAX_PROJECTS) return `projects must be a list of at most ${MAX_PROJECTS} names`;
  const any = c.p.length === 1 && c.p[0] === "*" && ANY_PROJECT.includes(c.k);
  if (!any && !c.p.every(exactName)) return 'each project must be an exact name; ["*"] is for hub and operator only';
  if (c.j !== undefined && !(typeof c.j === "string" && JOB_RE.test(c.j))) return "job must match [a-z0-9-]{1,64}";
  if (!Number.isSafeInteger(c.iat) || !Number.isSafeInteger(c.exp) || c.exp <= c.iat) return "iat and exp must be epoch seconds, exp after iat";
  return null;
}

// The signed token. It throws on bad claims, on claims that are already
// expired at `t`, and with no signing key.
export async function mintCaller(env, claims, t) {
  const err = claimsError(claims);
  if (err) throw new Error(`caller token: ${err}`);
  if (claims.exp <= seconds(t)) throw new Error("caller token: exp is in the past");
  const key = sigKeyOf(env);
  if (!key) throw new Error("caller token: no signing key");
  const { k, n, p, j, iat, exp } = claims;
  const b64 = encode({ k, n, p, j, iat, exp });
  return `hc1.${b64}.${await hmacSha256Hex(key, sigMessage(b64))}`;
}

// The claims, or null. The signature is checked before the claims are parsed.
export async function verifyCaller(env, token, t) {
  const m = TOKEN_RE.exec(String(token ?? ""));
  const key = sigKeyOf(env);
  if (!m || !key) return null;
  if (!hexEqual(m[2], await hmacSha256Hex(key, sigMessage(m[1])))) return null;
  const claims = decode(m[1]);
  if (claimsError(claims) || !(claims.exp > seconds(t))) return null;
  if (await tokenRevoked(env, claims)) return null;
  return claims;
}

const old = (kind, name = null, projects = []) => ({ kind, name, projects, job: null, old: true });

// The caller an old bearer has always been, plus what the request can not
// prove: no name and no project.
export const legacyCaller = () => old("legacy");

// {kind, name, projects, job}, or null (401). `old: true` marks a caller that
// came in on HARNESS_SECRET. A bearer that starts with hc1. is a caller token
// and nothing else: a bad one is null, whatever other header came with it.
export async function callerOf(req, env, t) {
  const bearer = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
  if (bearer.startsWith("hc1.")) {
    const c = await verifyCaller(env, bearer, t);
    return c && { kind: c.k, name: c.n, projects: c.p, job: c.j ?? null };
  }
  if (!bearerOk(req, env)) return participantCaller(req, env, t);
  const proof = await ownerProof(req, env);
  if (proof.ok) return old("operator", proof.identity ?? "operator", ["*"]);
  if (leadTokenOk(req, env)) return old("lead", "lead", ["*"]);
  // The console's token was right and only the person is not an owner. The
  // console sends an identity only when Cloudflare Access verified it.
  if (proof.why === "identity_missing" || proof.why === "not_owner") {
    return old("console", normActor(req.headers.get("x-box-ops-identity")) || "console", ["*"]);
  }
  return legacyCaller();
}

// `rule` is a parseCallerRule answer. null, or the 403. An operator may do what
// the console may. A purpose (hub:chat) needs that job; a plain hub takes any.
export function allowCaller(caller, rule) {
  const ok = Boolean(caller) && rule.allow.some((a) =>
    (a.kind === caller.kind || (a.kind === "console" && caller.kind === "operator"))
    && (a.purpose === undefined || a.purpose === caller.job));
  return ok ? null : json(403, { error: "caller_not_allowed" });
}

// null, or the 403. Whole names only: `project-3` is not `project-3`.
export function ownProject(caller, project) {
  if (caller?.kind === "legacy") return null;
  if (caller?.projects?.includes("*")) return null;
  if (exactName(project) && caller?.projects?.includes(project)) return null;
  return json(403, { error: "project_not_yours" });
}

// The box this request acts for, or the 403. A box is itself and may leave the
// name out. The callers that act for any box get the body's value back.
export function ownBox(caller, bodyName) {
  if (caller?.kind === "box" && (!bodyName || bodyName === caller.name)) return caller.name;
  if (["hub", "operator", "console", "legacy"].includes(caller?.kind)) return bodyName;
  return json(403, { error: "not_your_name" });
}

// Who did it: the proven name. Only a legacy caller is still what it typed.
export function actorOf(caller, bodyActor) {
  return caller?.kind === "legacy" ? bodyActor : caller?.name ?? null;
}
