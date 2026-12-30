// harness-jobs — which route families make up ROUTES, read from the fragments.
//
// A gated route family is src/routes/<family>.js plus one fragment
// test/route-table.d/<NNN>-<family>.txt. The three-digit number is the
// family's place in the first-match-wins table, so ROUTES is the families'
// `routes` lists concatenated in fragment-name order. Two readers use this:
// scripts/routes-build.mjs renders src/routes.gen.js for the wrangler bundle,
// and test/lib/routes.node.js imports the same families when node loads the
// worker. Pure on purpose: no node: import, so it can sit in src/.
//
// A new family can instead take test/route-table.d/<ticket-key>-<family>.txt
// (BH-5788): the key (`bh-5788`, a child `bh-6005-4` or `bh-5235.2`) is unique
// per ticket, so two builds that each add a family never pick the same "next
// free" number. Key-named fragments have no number. They sort after every
// numbered one (letters sort after digits) and among themselves by file name.
// The family of a key-named fragment starts with a letter, so the key ends
// where the digits end.

// The same regexp test/route-table.test.js reads fragments with. Groups: 1 the
// number and 2 its family, or 3 the ticket key and 4 its family.
export const FRAG_RE = /^(?:(\d{3})-([a-z0-9-]+)|([a-z]+-\d+(?:[.-]\d+)?)-([a-z][a-z0-9-]*))\.txt$/;

// The families index.js imports itself into OPEN_ROUTES. They are matched
// BEFORE the bearer check, so adding one is a reviewed edit to index.js, never
// a fragment: a fragment can never put a route in front of the bearer.
export const OPEN_FAMILIES = new Set(["webhooks", "ci-durations", "ci-test-tiers", "suite-results", "board-webhooks", "hosted-board"]);

// The fragments as [{ num, key, family, file, id }], sorted by file name. num is
// the three digits or null, key the ticket key or null, and id the import alias
// renderRoutesModule uses. It throws on a name the route-table test would not
// read, rather than skip it: a skipped fragment is a family silently left out
// of the table.
export function parseFragments(names) {
  const files = [...names].sort();
  const byNum = new Map();
  const byFamily = new Map();
  const out = [];
  for (const file of files) {
    const m = FRAG_RE.exec(file);
    if (!m) throw new Error(`not a <NNN>-<family>.txt or <ticket-key>-<family>.txt fragment: ${file}`);
    const num = m[1] ?? null;
    const key = m[3] ?? null;
    const family = m[2] ?? m[4];
    if (num !== null && byNum.has(num)) throw new Error(`two fragments share order number ${num}: ${byNum.get(num)} and ${file}`);
    if (byFamily.has(family)) throw new Error(`family ${family} has two fragments: ${byFamily.get(family)} and ${file}`);
    if (num !== null) byNum.set(num, file);
    byFamily.set(family, file);
    const id = num !== null ? `f${num}` : `f_${key}_${family}`.replace(/[.-]/g, "_");
    out.push({ num, key, family, file, id });
  }
  return out;
}

// The gated families in fragment order: every fragment but OPEN_FAMILIES.
export function gatedFamilies(names) {
  return parseFragments(names).filter((f) => !OPEN_FAMILIES.has(f.family)).map((f) => f.family);
}

// ── WHO MAY CALL A ROUTE (BH-11974) ─────────────────────────────────────────
// Each route line of a fragment has one directive line in the same fragment:
//
//   #@ <METHOD> <path, as on the route line> => <callers>
//
// <callers> is a comma list of kinds with no spaces. `:own` binds the row's box
// or project to the caller (the handler checks it, lib/caller.js ownBox and
// ownProject). `hub:chat` names a hub purpose. A leading `!` enforces the row
// for the old bearer too; without it only a caller token is held to the rule.
// An open family's route says `open:<credential>` instead.
//
// DENY BY DEFAULT. A route with no directive fails the build, unless its family
// is listed in test/route-callers-pending.d/: that family runs as it did before
// caller tokens, until its slice adds the directives and drops the name.
export const TOKEN_KINDS = ["hub", "box", "builder", "lane", "operator", "enrol"];
// The other kinds a rule may name. `legacy` is never one: a bare old bearer is
// what a rule is there to refuse.
const RULE_KINDS = [...TOKEN_KINDS, "lead", "console", "participant"];

// → {enforce, allow: [{kind, own?, purpose?}], open?}. Throws on a bad rule.
export function parseCallerRule(text) {
  const bad = () => new Error(`bad caller rule: ${JSON.stringify(text)}`);
  const open = /^open:([A-Za-z0-9._-]{1,64})$/.exec(text);
  if (open) return { enforce: false, allow: [], open: open[1] };
  const enforce = text.startsWith("!");
  const parts = (enforce ? text.slice(1) : text).split(",");
  if (new Set(parts).size !== parts.length) throw bad();
  const allow = parts.map((part) => {
    const m = /^([a-z]+)(?::([a-z0-9-]{1,64}))?$/.exec(part);
    if (!m || !RULE_KINDS.includes(m[1])) throw bad();
    const [, kind, suffix] = m;
    if (suffix === undefined) return { kind };
    if (kind === "hub" && suffix !== "own") return { kind, purpose: suffix };
    if (kind !== "hub" && suffix === "own") return { kind, own: true };
    throw bad();
  });
  return { enforce, allow };
}

// names: the fragment names. readFragment(name): its text. pendingFiles:
// [{file, text}] of route-callers-pending.d. → {CALLERS, PENDING}: CALLERS maps
// each gated route line to {family, rule}, rule null in a pending family.
// Throws one line on the first problem.
export function callerTable(names, readFragment, pendingFiles) {
  const frags = parseFragments(names);
  const families = new Set(frags.map((f) => f.family));
  const pending = new Map();
  for (const { file, text } of pendingFiles) {
    for (const line of text.split("\n")) {
      const family = line.trim();
      if (!family || family.startsWith("#")) continue;
      if (!families.has(family)) throw new Error(`pending file ${file} names ${family}, which has no fragment`);
      if (pending.has(family)) throw new Error(`pending family ${family} is listed twice: ${pending.get(family)} and ${file}`);
      pending.set(family, file);
    }
  }
  const CALLERS = {};
  for (const { file, family } of frags) {
    const open = OPEN_FAMILIES.has(family);
    const lines = readFragment(file).split("\n");
    const routes = lines.filter((l) => l.trim() !== "" && !l.startsWith("#"));
    const rules = new Map();
    for (const line of lines.filter((l) => l.startsWith("#@"))) {
      const m = /^#@ (.+) => (\S.*)$/.exec(line);
      if (!m) throw new Error(`${file}: not a \`#@ <METHOD> <path> => <callers>\` directive: ${line}`);
      const [, route, text] = m;
      if (pending.has(family)) throw new Error(`${file}: the family is pending in ${pending.get(family)} and has a directive: ${line}`);
      if (!routes.includes(route)) throw new Error(`${file}: a directive for no such route: ${route}`);
      if (rules.has(route)) throw new Error(`${file}: two directives for ${route}`);
      let rule;
      try { rule = parseCallerRule(text); } catch (e) { throw new Error(`${file}: ${e.message} for ${route}`); }
      if (open !== (rule.open !== undefined)) {
        throw new Error(`${file}: ${open ? "an open family's route needs open:<credential>" : "open: is for an open family only"}: ${route}`);
      }
      rules.set(route, rule);
    }
    for (const route of routes) {
      if (!pending.has(family) && !rules.has(route)) {
        throw new Error(`${file}: no directive for ${route}: add \`#@ ${route} => <callers>\` (who may call it)`);
      }
      if (!open) CALLERS[route] = { family, rule: rules.get(route) ?? null };
    }
  }
  return { CALLERS, PENDING: [...pending.keys()].sort() };
}

// The exact text of src/routes.gen.js for these fragment names. `table` is a
// callerTable answer; without it the text has no CALLERS and no PENDING.
export function renderRoutesModule(names, table) {
  const frags = parseFragments(names).filter((f) => !OPEN_FAMILIES.has(f.family));
  return [
    "// GENERATED by worker/jobs/scripts/routes-build.mjs from worker/jobs/test/route-table.d/ (BH-4607).",
    "// Git-ignored. wrangler.jsonc build.command renders it before every bundle; Node reads test/lib/routes.node.js instead.",
    ...frags.map((f) => `import { routes as ${f.id} } from "./routes/${f.family}.js";`),
    "",
    `export const FAMILIES = [${frags.map((f) => JSON.stringify(f.family)).join(", ")}];`,
    "",
    ...(table ? [
      `export const CALLERS = ${JSON.stringify(table.CALLERS)};`,
      `export const PENDING = ${JSON.stringify(table.PENDING)};`,
      "",
    ] : []),
    "export const ROUTES = [",
    ...frags.map((f) => `  ...${f.id},`),
    "];",
    "",
  ].join("\n");
}
