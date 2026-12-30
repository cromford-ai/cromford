// caller routes — BH-11974: mint a caller token, and read back who the worker
// says you are. The token itself is lib/caller.js.
//
//   POST /api/caller/tokens {kind, name, projects, job?}
//     201 {token, kind, name, iat, exp}, shown once and stored nowhere.
//     Needs x-envelope-hub-token (the hub); kind operator also needs the human
//     token. One config_changes row of kind caller_token is written BEFORE the
//     answer, so a token that left the worker always has its row. The row
//     never holds the token.
//   GET /api/caller/whoami
//     {kind, name, projects, job}: what the credential proved, nothing typed.
import { d1Guarded, json } from "../lib/http.js";
import { ensureTable } from "../lib/core.js";
import { CONFIG_KINDS, configChangeStmts } from "../lib/config-changes.js";
import { actorOf, claimsError, mintCaller } from "../lib/caller.js";
import { hubTokenOk } from "./secret-envelopes.js";
import { humanTokenOk, sigKeyOf } from "./verdicts.js";

// Hours a token lives, per kind: the fallback of the settings row
// caller_auth.ttl_h.<kind> (schema.d/*-bh-11974-caller-ttl.sql seeds the rows).
const TTL_H = { hub: 24, box: 168, builder: 72, lane: 24, operator: 720, enrol: 168 };
const TTL_MAX_H = 8760;

const noStore = (status, body) => {
  const res = json(status, body);
  res.headers.set("cache-control", "no-store");
  return res;
};

// The row when it is a whole number from 1 to TTL_MAX_H, else the fallback. A
// failed read throws: a lifetime nobody could read mints nothing.
async function ttlHours(env, kind) {
  const v = String((await env.DB.prepare("SELECT value FROM settings WHERE key=?1").bind(`caller_auth.ttl_h.${kind}`).first("value")) ?? "").trim();
  const n = /^\d{1,4}$/.test(v) ? Number(v) : 0;
  return n >= 1 && n <= TTL_MAX_H ? n : TTL_H[kind];
}

export const routes = [
  [
    "POST", "/api/caller/tokens",
    ({ req, env, t, body, caller }) => d1Guarded("config_changes", async () => {
      if (!String(env.ENVELOPE_HUB_TOKEN ?? "").trim()) return noStore(503, { error: "caller tokens not configured: ENVELOPE_HUB_TOKEN" });
      if (!hubTokenOk(req, env)) return noStore(403, { error: "forbidden" });
      if (!sigKeyOf(env)) return noStore(503, { error: "caller tokens not configured: HUMAN_VERDICT_SIG_KEY" });
      const { kind, name, projects, job } = body || {};
      const iat = Math.floor(Date.parse(t) / 1000);
      const claims = { k: kind, n: name, p: projects, j: job ?? undefined, iat, exp: iat + 1 };
      const bad = claimsError(claims);
      if (bad) return noStore(400, { error: bad });
      if (kind === "operator" && !humanTokenOk(req, env)) return noStore(403, { error: "human_proof_required" });
      claims.exp = iat + (await ttlHours(env, kind)) * 3600;
      const token = await mintCaller(env, claims, t);

      await ensureTable(env, "config_changes");
      const row = { kind, name, projects, job: job ?? null, iat, exp: claims.exp };
      // The hub token is proven above, so an old bearer here is the hub.
      const [stmt] = configChangeStmts(env, CONFIG_KINDS.CALLER_TOKEN, `${kind}:${name}`, null, row, Object.keys(row),
        actorOf(caller, "hub"), "caller token minted", t);
      await stmt.run();
      return noStore(201, { token, kind, name, iat, exp: claims.exp });
    }),
  ],
  [
    "GET", "/api/caller/whoami",
    ({ caller }) => noStore(200, { kind: caller.kind, name: caller.name, projects: caller.projects, job: caller.job }),
  ],
];
