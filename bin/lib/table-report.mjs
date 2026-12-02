// bin/lib/table-report.mjs — BH-11259 (BH-9925 slice C2): the read and the
// decision rules of the weekly table report.
//
// THE SEAM. This file is the only code that reaches a project database. It
// loads `pg` from the project checkout (no driver of its own), opens ONE
// connection, and runs every read inside `BEGIN READ ONLY` with
// `SET LOCAL statement_timeout`, then ROLLBACK: the database refuses a write
// even if a registry SQL tried one. Tests pass a fake client to readReport and
// put a fixture `pg` module in a fixture checkout; no test reaches a database.
//
// The reads, in order on the one connection (pg runs one query at a time per
// client, so they are sequential by construction; 3 + ceil(tables/batch)
// statements plus 0..2 registry SQLs):
//   1. catalog: pg_class + pg_namespace + pg_attribute, the listed schemas,
//      ordinary and partitioned tables only, no partition child, live columns
//      only -> table name and column count.
//   2. emptiness: SELECT <i> AS i, EXISTS (SELECT 1 FROM "s"."t" LIMIT 1) ...
//      UNION ALL, `batch` tables per statement. O(1) per table. Identifiers
//      come from the catalog only, quoted with " doubled.
//   3. the registry's cron_runs_sql with $1 = the window start, when present.
//   4. the registry's retention_sql, when present.
// A failed statement aborts the transaction, so every read after it is an
// error too. A failed read is a section state, never 0 rows.
//
// CLI (bin/table-report.sh runs it in the project checkout under timeout):
//   TABLE_REPORT_DSN=<dsn> TABLE_REPORT_CONFIG=<json> node bin/lib/table-report.mjs
// prints {"sections":[{section,state,detail,found,rows}]} on stdout, rc 0.
// rc 1 = a config it cannot use (stderr names it). The DSN never reaches argv,
// and an error text has every postgres(ql):// URL replaced with <dsn>.
import { execFileSync } from "node:child_process";
import { createRequire } from "node:module";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

export const SECTIONS = ["empty-table", "wide-table", "idle-cron", "dry-run-retention"];
const DAY = 86400000;
const TEXT_MAX = 200;

// scrub <text> — the first 200 characters, with every DSN replaced.
export function scrub(text) {
  return String(text ?? "").replace(/postgres(?:ql)?:\/\/\S+/gi, "<dsn>").slice(0, TEXT_MAX);
}

// singleSelect <sql> — one SELECT or WITH statement, at most one trailing `;`.
export function singleSelect(sql) {
  const s = String(sql ?? "").trim().replace(/;\s*$/, "");
  return s.length > 0 && !s.includes(";") && /^(select|with)\b/i.test(s);
}

const qid = (s) => `"${String(s).replace(/"/g, '""')}"`;
const label = (t) => (t.schema === "public" ? t.name : `${t.schema}.${t.name}`);
const byName = (a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;
// A whole number from a number or a numeric string; null for anything else.
const whole = (v) => {
  if (typeof v === "number") return Number.isInteger(v) && v >= 0 ? v : null;
  if (typeof v === "bigint") return v >= 0n ? Number(v) : null;
  if (typeof v === "string" && /^\s*\d+\s*$/.test(v)) return Number(v);
  return null;
};
const time = (v) => {
  if (v instanceof Date) return Number.isFinite(v.getTime()) ? v.getTime() : null;
  if (v === null || v === undefined || v === "") return null;
  const ms = Date.parse(String(v));
  return Number.isFinite(ms) ? ms : null;
};
const truthy = (v) => v === true || v === 1 || (typeof v === "string" && ["t", "true", "1", "yes", "on"].includes(v.trim().toLowerCase()));
const has = (rows, col) => rows.length === 0 || Object.prototype.hasOwnProperty.call(rows[0], col);

// judgeEmpty — tables with 0 rows whose creating migration is older than
// emptyAgeDays ("older than": exactly emptyAgeDays is not listed). An empty
// table of unknown age is counted in detail, never listed.
export function judgeEmpty(tables, ages, { emptyAgeDays, now }) {
  const rows = [];
  let unknown = 0;
  for (const t of tables) {
    if (!t.empty) continue;
    const added = ages.get(String(t.name).toLowerCase());
    const ms = time(added);
    if (ms === null) { unknown += 1; continue; }
    if (now - ms > emptyAgeDays * DAY) rows.push({ name: label(t), value: null, age_days: Math.floor((now - ms) / DAY) });
  }
  rows.sort(byName);
  return { rows, found: rows.length, detail: unknown ? plural(unknown, "empty table of unknown age", "empty tables of unknown age") : null };
}

// judgeWide — tables with MORE than wideColumns live columns.
export function judgeWide(tables, { wideColumns }) {
  const rows = tables.filter((t) => t.columns > wideColumns).map((t) => ({ name: label(t), value: t.columns, age_days: null }));
  rows.sort(byName);
  return { rows, found: rows.length, detail: null };
}

// judgeIdle — crons that ran at least once, wrote 0 rows on every run in the
// window, and first ran before the window start (a job newer than the window
// is not judged). rows_written or first_run_at that is not readable: counted
// as unreported, never judged 0.
export function judgeIdle(runs, { idleDays, now }) {
  for (const c of ["job", "runs", "rows_written", "first_run_at"]) {
    if (!has(runs, c)) return { error: `cron_runs_sql returned no column ${c}` };
  }
  const start = now - idleDays * DAY;
  const rows = [];
  let unreported = 0;
  for (const r of runs) {
    const n = whole(r.runs);
    if (!n) continue;
    const written = whole(r.rows_written);
    const first = time(r.first_run_at);
    if (written === null || first === null) { unreported += 1; continue; }
    if (written === 0 && first <= start) rows.push({ name: String(r.job), value: n, age_days: null });
  }
  rows.sort(byName);
  return { rows, found: rows.length, detail: unreported ? plural(unreported, "cron unreported", "crons unreported") : null };
}

// judgeDryRun — retention jobs still in dry run MORE than dryRunDays after
// release. released_at unknown: counted, never listed.
export function judgeDryRun(jobs, { dryRunDays, now }) {
  for (const c of ["job", "dry_run", "released_at"]) {
    if (!has(jobs, c)) return { error: `retention_sql returned no column ${c}` };
  }
  const rows = [];
  let unknown = 0;
  for (const j of jobs) {
    if (!truthy(j.dry_run)) continue;
    const rel = time(j.released_at);
    if (rel === null) { unknown += 1; continue; }
    if (now - rel > dryRunDays * DAY) rows.push({ name: String(j.job), value: Math.floor((now - rel) / DAY), age_days: null });
  }
  rows.sort(byName);
  return { rows, found: rows.length, detail: unknown ? plural(unknown, "release unknown", "releases unknown") : null };
}

const CREATE_RE = /create\s+(?:(?:global\s+|local\s+)?(?:temp|temporary)\s+|unlogged\s+)?table\s+(?:if\s+not\s+exists\s+)?((?:"(?:[^"]|"")+"|[\w$]+)(?:\s*\.\s*(?:"(?:[^"]|"")+"|[\w$]+))?)/i;

// tableAges <git grep out> <git log out> <ref> — Map lower-case table name ->
// ISO add date of the earliest added file that creates it.
//   grep: `<ref>:<path>:<line>:<text>` lines of `git grep -n -i -E 'create.*table' <ref> -- <globs>`
//   log:  `git log --diff-filter=A --format=@%cI --name-only <ref> -- <globs>`
export function tableAges(grepOut, logOut, ref) {
  const added = new Map();
  let when = null;
  for (const line of String(logOut || "").split("\n")) {
    if (line.startsWith("@")) { when = time(line.slice(1)); continue; }
    const p = line.trim();
    if (p && when !== null && (!added.has(p) || when < added.get(p))) added.set(p, when);
  }
  const ages = new Map();
  const pre = `${ref}:`;
  for (const line of String(grepOut || "").split("\n")) {
    if (!line.startsWith(pre)) continue;
    const rest = line.slice(pre.length);
    const m = /^(.*?):(\d+):(.*)$/.exec(rest);
    if (!m) continue;
    const c = CREATE_RE.exec(m[3]);
    if (!c) continue;
    const ms = added.get(m[1]);
    if (ms === undefined) continue;
    const parts = c[1].split(/\s*\.\s*(?=(?:[^"]*"[^"]*")*[^"]*$)/);
    const name = parts[parts.length - 1].replace(/^"|"$/g, "").replace(/""/g, '"').toLowerCase();
    if (!ages.has(name) || ms < Date.parse(ages.get(name))) ages.set(name, new Date(ms).toISOString());
  }
  return ages;
}

// gitAges — the two git reads tableAges needs, on <ref> of <checkout>.
export function gitAges({ checkout, ref, globs }) {
  if (!globs || !globs.length) return new Map();
  const run = (args) => {
    try { return execFileSync("git", ["-C", checkout, ...args], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024, stdio: ["ignore", "pipe", "ignore"] }); }
    catch (e) { return e && typeof e.stdout === "string" ? e.stdout : ""; }
  };
  const grep = run(["grep", "-n", "-i", "-E", "create[[:space:]].*table", ref, "--", ...globs]);
  const log = run(["log", "--diff-filter=A", "--format=@%cI", "--name-only", ref, "--", ...globs]);
  return tableAges(grep, log, ref);
}

const CATALOG_SQL = [
  "SELECT n.nspname AS schema, c.relname AS name, count(a.attnum)::int AS columns",
  "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace",
  "LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped",
  "WHERE c.relkind IN ('r', 'p') AND NOT c.relispartition AND n.nspname = ANY($1::text[])",
  "GROUP BY n.nspname, c.relname ORDER BY n.nspname, c.relname",
].join(" ");

// readReport — the reads on one client, in one read-only transaction.
// Returns { catalog: {tables}|{error}, cron: {rows}|{error}|null,
// retention: {rows}|{error}|null }; null = no registry SQL, nothing sent.
export async function readReport({ client, schemas, cronSql, retentionSql, statementTimeoutMs, batch, now, idleDays }) {
  const out = { catalog: null, cron: null, retention: null };
  let failed = null;
  const step = async (fn) => {
    if (failed) return { error: failed };
    try { return await fn(); } catch (e) { failed = scrub(e && e.message ? e.message : e); return { error: failed }; }
  };
  const ms = Number(statementTimeoutMs);
  if (!Number.isInteger(ms) || ms < 1) throw new Error("statementTimeoutMs must be a positive integer");
  const per = Number(batch);
  if (!Number.isInteger(per) || per < 1) throw new Error("batch must be a positive integer");
  await step(() => client.query("BEGIN READ ONLY"));
  await step(() => client.query(`SET LOCAL statement_timeout = ${ms}`));
  try {
    out.catalog = await step(async () => {
      const r = await client.query(CATALOG_SQL, [schemas]);
      const tables = (r.rows || []).map((x) => ({ schema: String(x.schema), name: String(x.name), columns: Number(x.columns), empty: false }));
      for (let i = 0; i < tables.length; i += per) {
        const chunk = tables.slice(i, i + per);
        const sql = chunk.map((t, j) => `SELECT ${i + j} AS i, EXISTS (SELECT 1 FROM ${qid(t.schema)}.${qid(t.name)} LIMIT 1) AS has`).join(" UNION ALL ");
        const e = await client.query(sql);
        for (const x of e.rows || []) {
          const t = tables[Number(x.i)];
          if (t) t.empty = !(x.has === true || x.has === "t");
        }
      }
      return { tables };
    });
    if (cronSql) {
      out.cron = await step(async () => {
        if (!singleSelect(cronSql)) throw new Error("cron_runs_sql is not one SELECT statement");
        const r = await client.query(cronSql, [new Date(now - idleDays * DAY).toISOString()]);
        return { rows: r.rows || [] };
      });
    }
    if (retentionSql) {
      out.retention = await step(async () => {
        if (!singleSelect(retentionSql)) throw new Error("retention_sql is not one SELECT statement");
        const r = await client.query(retentionSql);
        return { rows: r.rows || [] };
      });
    }
  } finally {
    try { await client.query("ROLLBACK"); } catch { /* the connection is gone: nothing was written */ }
  }
  return out;
}

// buildReport — the four sections from a readReport result. Each section is
// capped at rowsMax rows (first by name); found keeps the true count.
export function buildReport(read, { ages, emptyAgeDays, wideColumns, idleDays, dryRunDays, now, rowsMax }) {
  const cap = (s) => (s.rows.length > rowsMax ? { ...s, rows: s.rows.slice(0, rowsMax) } : s);
  const section = (name, part, judge) => {
    if (part === null || part === undefined) return { section: name, state: "not-configured", detail: null };
    if (part.error) return { section: name, state: "error", detail: scrub(part.error) };
    const j = judge(part);
    if (j.error) return { section: name, state: "error", detail: scrub(j.error) };
    return { section: name, state: "ok", ...cap(j) };
  };
  return {
    sections: [
      section("empty-table", read.catalog, (p) => judgeEmpty(p.tables, ages, { emptyAgeDays, now })),
      section("wide-table", read.catalog, (p) => judgeWide(p.tables, { wideColumns })),
      section("idle-cron", read.cron, (p) => judgeIdle(p.rows, { idleDays, now })),
      section("dry-run-retention", read.retention, (p) => judgeDryRun(p.rows, { dryRunDays, now })),
    ],
  };
}

// every <state> <detail> — the four sections in one state, except a registry
// SQL section that is not configured.
function every(cfg, state, detail) {
  return {
    sections: SECTIONS.map((s) => {
      const sql = s === "idle-cron" ? cfg.cron_runs_sql : s === "dry-run-retention" ? cfg.retention_sql : "catalog";
      return sql ? { section: s, state, detail } : { section: s, state: "not-configured", detail: null };
    }),
  };
}

export async function main(env = process.env) {
  let cfg;
  try { cfg = JSON.parse(env.TABLE_REPORT_CONFIG || ""); } catch { throw new Error("TABLE_REPORT_CONFIG is not JSON"); }
  const num = (k) => {
    const v = cfg[k];
    if (!Number.isInteger(v) || v < 1) throw new Error(`config ${k} must be a positive integer`);
    return v;
  };
  const opts = {
    emptyAgeDays: num("empty_age_days"), wideColumns: num("wide_columns"), idleDays: num("idle_days"),
    dryRunDays: num("dryrun_days"), statementTimeoutMs: num("statement_timeout_ms"), rowsMax: num("rows_max"), batch: num("batch"),
  };
  const now = cfg.now ? Date.parse(cfg.now) : Date.now();
  if (!Number.isFinite(now)) throw new Error("config now is not a time");
  const dsn = env.TABLE_REPORT_DSN || "";
  if (!dsn) return every(cfg, "no-dsn", `${cfg.dsn_env || "the DSN env"} is not set`);
  let pg;
  try { pg = createRequire(join(cfg.checkout, "package.json"))("pg"); } catch {
    return every(cfg, "no-driver", `no pg module in ${cfg.checkout}`);
  }
  const Client = pg.Client || (pg.default && pg.default.Client);
  if (typeof Client !== "function") return every(cfg, "no-driver", `the pg module in ${cfg.checkout} has no Client`);
  const client = new Client({ connectionString: dsn, connectionTimeoutMillis: opts.statementTimeoutMs, application_name: "harness-table-report" });
  try { await client.connect(); } catch (e) { return every(cfg, "error", scrub(`connect: ${e && e.message ? e.message : e}`)); }
  let read;
  try {
    read = await readReport({
      client, schemas: cfg.schemas, cronSql: cfg.cron_runs_sql || null, retentionSql: cfg.retention_sql || null,
      statementTimeoutMs: opts.statementTimeoutMs, batch: opts.batch, now, idleDays: opts.idleDays,
    });
  } finally {
    try { await client.end(); } catch { /* closed already */ }
  }
  const ages = gitAges({ checkout: cfg.checkout, ref: cfg.ref || "origin/main", globs: cfg.migrations || [] });
  return buildReport(read, { ...opts, ages, now });
}

if (import.meta.url === pathToFileURL(process.argv[1] || "").href) {
  main().then((r) => { process.stdout.write(`${JSON.stringify(r)}\n`); }, (e) => {
    process.stderr.write(`table-report.mjs: ${scrub(e && e.message ? e.message : e)}\n`);
    process.exit(1);
  });
}
