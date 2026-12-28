// flakes-expired routes — BH-11760 (BH-11757.1): the quarantines past their
// deadline. Its own family (fragment test/route-table.d/bh-11760-flakes-expired.txt)
// so a new route adds a file and edits no shared route list. The BH-11761
// expire sweep reads this answer: {rows, legacy, truncated, legacy_truncated,
// max_days, as_of}.
//
// GET /api/metrics/flakes/quarantine/expired?repo=&limit=
//   rows    active=1 AND deadline < now (strict), oldest deadline first.
//   legacy  active=1 rows with no deadline (written before BH-11760), whose
//           updated_at + max_days is before now; each carries
//           deadline_effective = updated_at + max_days.
//   limit   integer 1..ci.quarantine.expired_limit, default that knob;
//           anything else is a 400, never clamped. It bounds each list.
// Reads: one knobs read, then one batch of the two fixed statements below.
// Both use idx_flaky_quarantine_deadline (active, deadline), proven by case
// E-EXPLAIN of test/flaky-quarantine-terms.bh-11760.test.js on 10,000 rows.
import { json, d1Guarded } from "../lib/http.js";
import { ensureColumns } from "../lib/core.js";
import { QUARANTINE_CAP } from "./flakes.js";

// Fallbacks of the settings rows (seeded by
// schema.d/202612270523-bh-11760-quarantine-terms.sql). A missing row or a
// value out of range uses the fallback.
const MAX_DAYS_FALLBACK = 7;          // row ci.quarantine.max_days, 1-365
const EXPIRED_LIMIT_FALLBACK = 200;   // row ci.quarantine.expired_limit, 1-QUARANTINE_CAP

const KNOBS_SQL =
  "SELECT key, value FROM settings WHERE key IN ('ci.quarantine.max_days','ci.quarantine.expired_limit')";

// ?1 = now, ?2 = limit + 1 (so truncated is measured), ?3 = repo or NULL.
const EXPIRED_SQL =
  "SELECT repo, test, active, actor, reason, updated_at, owner, deadline FROM flaky_quarantine " +
  "WHERE active=1 AND deadline IS NOT NULL AND deadline < ?1 AND (?3 IS NULL OR repo=?3) " +
  "ORDER BY deadline, repo, test LIMIT ?2";
// ?1 = now - max_days, ?2 = limit + 1, ?3 = repo or NULL.
const LEGACY_SQL =
  "SELECT repo, test, active, actor, reason, updated_at, owner, deadline FROM flaky_quarantine " +
  "WHERE active=1 AND deadline IS NULL AND updated_at < ?1 AND (?3 IS NULL OR repo=?3) " +
  "ORDER BY updated_at, repo, test LIMIT ?2";

export const routes = [
  [
    "GET", "/api/metrics/flakes/quarantine/expired",
    async ({ env, url, t }) => {
      const repoRaw = url.searchParams.get("repo");
      const repo = repoRaw === null || repoRaw === "" ? null : repoRaw.trim();
      if (repoRaw && !(repo && repo.length <= 256)) return json(400, { error: "repo must be 1-256 chars" });
      const limRaw = url.searchParams.get("limit");
      return d1Guarded("flaky_quarantine", async () => {
        const { maxDays, expiredLimit } = await knobs(env);
        const lim = limRaw === null ? expiredLimit : (/^[0-9]+$/.test(limRaw) ? Number(limRaw) : NaN);
        if (!(lim >= 1 && lim <= expiredLimit)) {
          return json(400, { error: `limit must be an integer 1-${expiredLimit}` });
        }
        // owner and deadline exist on a legacy table too. Memoized per isolate.
        await ensureColumns(env, "flaky_quarantine");
        const cutoff = addDays(t, -maxDays);
        const [exp, leg] = await env.DB.batch([
          env.DB.prepare(EXPIRED_SQL).bind(t, lim + 1, repo),
          env.DB.prepare(LEGACY_SQL).bind(cutoff, lim + 1, repo),
        ]);
        const rows = (exp && exp.results) || [];
        const legacy = (leg && leg.results) || [];
        return json(200, {
          rows: rows.slice(0, lim),
          legacy: legacy.slice(0, lim).map((r) => ({ ...r, deadline_effective: addDays(r.updated_at, maxDays) })),
          truncated: rows.length > lim,
          legacy_truncated: legacy.length > lim,
          max_days: maxDays,
          as_of: t,
        });
      });
    },
  ],
];

async function knobs(env) {
  const res = await env.DB.prepare(KNOBS_SQL).all();
  const by = new Map((res.results || []).map((r) => [r.key, String(r.value).trim()]));
  const int = (key, max, fallback) => {
    const v = by.get(key) || "";
    const n = /^[0-9]+$/.test(v) ? Number(v) : NaN;
    return n >= 1 && n <= max ? n : fallback;
  };
  return {
    maxDays: int("ci.quarantine.max_days", 365, MAX_DAYS_FALLBACK),
    expiredLimit: int("ci.quarantine.expired_limit", QUARANTINE_CAP, EXPIRED_LIMIT_FALLBACK),
  };
}

function addDays(iso, days) {
  return new Date(Date.parse(iso) + days * 86400e3).toISOString().replace(/\.[0-9]{3}Z$/, "Z");
}
