// machine-token routes (BH-11971, BH-11951.1). lib/machine-token-policy.js puts
// the token's claims on the ctx as `machineToken`. The fleet bearer reaches
// these handlers too, with no claims, and gets a 400.
//
//   GET  /api/machine-token/self              the token's own claims
//   POST /api/machine-token/console/api/beat  one beat, forwarded to the console
//
// The relay exists because the console knows only the fleet bearer. A builder
// sets CONSOLE_URL=$JOBS_URL/api/machine-token/console and its clients do not
// change. The policy has already checked that the beat names the token's project.
import { json } from "../lib/http.js";

const NOT_A_TOKEN = { error: "not a machine token" };

// The console's origin: the worker var CONSOLE_URL (wrangler.jsonc), https
// only, and never a value of the request.
function consoleBase(env) {
  const base = String(env.CONSOLE_URL ?? "").trim().replace(/\/+$/, "");
  return base.startsWith("https://") && URL.canParse(base) ? base : null;
}

export const routes = [
  [
    "GET", "/api/machine-token/self",
    ({ machineToken }) => (machineToken ? json(200, machineToken) : json(400, NOT_A_TOKEN)),
  ],
  [
    "POST", "/api/machine-token/console/api/beat",
    async ({ env, body, machineToken }) => {
      if (!machineToken) return json(400, NOT_A_TOKEN);
      const base = consoleBase(env);
      if (!base) return json(503, { error: "console_url_not_set" });
      let status = null;
      try {
        const res = await fetch(`${base}/api/beat`, {
          method: "POST",
          headers: { "content-type": "application/json", authorization: `Bearer ${String(env.HARNESS_SECRET).trim()}` },
          body: JSON.stringify(body),
          redirect: "manual", // a redirect must not carry the bearer to another host
        });
        status = res.status;
        if (res.ok) {
          return new Response((await res.text()) || null, {
            status, headers: { "content-type": res.headers.get("content-type") || "application/json" },
          });
        }
      } catch { /* no answer: status stays null, or is the 2xx whose body broke off */ }
      // One try, never a success, and no upstream text: it may hold anything.
      return json(502, { error: "console_beat_failed", upstream_status: status });
    },
  ],
];
