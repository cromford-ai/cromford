// The otp inbox decision rule (BH-7732): which token in a vendor email is the
// one-time code. Every MUST and MUST NOT row is a case in
// test/code.bh-7732.test.js.
//
// extractCode(subject, text[, meter]) -> { code, status }  status 'code' | 'no_code'
//   1. Remove URLs, email addresses, ISO and slash dates and HH:MM times. An
//      address is a whole token: "x@ex.com." is blanked with its dot.
//   2. Find keyword hits (KEYWORDS). A "code" hit that is part of a zip,
//      postal, promo, discount, coupon, referral or area code is skipped, and
//      the token right after it can never be the code.
//   3. Candidates: a 4-8 digit run ("123 456" and "123-456" join to one), a
//      `G-123456` (its digits), a 4-8 char token of capital letters AND
//      digits. Rejected: a token after # $ € £ + or /, a part of a longer
//      number (9+ digits, a phone, an amount), a year next to a month name.
//   4. The candidate nearest to a keyword (60 chars before, 80 after) wins;
//      on a tie, digits win. The subject is searched first, then the body.
//   5. With no keyword candidate: a body line whose only content is a 4-8
//      digit token (not a year). Else no_code.

const KEYWORDS = [
  "authentication code", "confirmation code", "verification", "security code", "sign-in code", "login code",
  "access code", "one-time", "passcode", "verify", "code", "otp", "pin",
];
const KEYWORD_RE = new RegExp(`\\b(?:${KEYWORDS.join("|")})\\b`, "gi");
const NEGATED_RE = /\b(?:zip|postal|promo|discount|coupon|referral|area)\s*$/i;
const MONTH_RE = /\b(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\b/i;
const BEFORE = 60;
const AFTER = 80;

// Every step below is linear in the input (BH-10531 item 9). `meter`, when a
// caller passes one, counts the loop steps in meter.steps: the test seam that
// bounds the work without a clock. The regexes left have no nested
// unbounded repeat.

// The first index i in sorted a with a[i] >= x (a.length if none).
function lowerBound(a, x, meter) {
  let lo = 0, hi = a.length;
  while (lo < hi) {
    meter.steps++;
    const mid = (lo + hi) >> 1;
    if (a[mid] < x) lo = mid + 1; else hi = mid;
  }
  return lo;
}

// A token of address characters is an address when it has an @ after at
// least one character, then at least one character, then "." and 2 letters.
// One pass over the token; it replaces a regex that backtracked over every
// @ and every "." of a long token (cubic on "a@a@a@...").
function isAddress(tok) {
  const at = tok.indexOf("@", 1);
  return at !== -1 && /\.[a-z]{2}/i.test(tok.slice(at + 2));
}

// Text with no URL, address, date or time left in it. Each removal keeps the
// string length the same, so a distance means the same as in the input.
export function clean(s, meter = { steps: 0 }) {
  const blank = (m) => " ".repeat(m.length);
  return String(s || "")
    .replace(/\b(?:https?:\/\/|www\.)\S+/gi, blank)
    .replace(/[^\s<>()"',;:]+/g, (tok) => { meter.steps++; return isAddress(tok) ? blank(tok) : tok; })
    .replace(/\b\d{4}-\d\d-\d\d(?:[T ]\d\d:\d\d(?::\d\d)?Z?)?\b/g, blank)
    .replace(/\b\d{1,2}\/\d{1,2}\/\d{2,4}\b/g, blank)
    .replace(/\b\d{1,2}:\d\d(?::\d\d)?\b/g, blank);
}

const isWord = (c) => !!c && /\w/.test(c);
const isDigit = (c) => !!c && /\d/.test(c);
const yearByMonth = (s, start, end, v) =>
  v.length === 4 && +v >= 1900 && +v <= 2099 && MONTH_RE.test(s.slice(Math.max(0, start - 12), end + 12));

// Every candidate token in s as { start, end, value, digits }.
function candidates(s, meter) {
  const out = [];
  const takenStart = [];
  const takenEnd = [];
  for (const m of s.matchAll(/\b[A-Z]-(\d{4,8})\b/g)) {
    meter.steps++;
    out.push({ start: m.index, end: m.index + m[0].length, value: m[1], digits: true });
    takenStart.push(m.index);
    takenEnd.push(m.index + m[0].length);
  }
  // Taken spans do not overlap, so their ends are sorted too: the first span
  // that ends after a is the only one that can overlap [a, b).
  const overlaps = (a, b) => { const i = lowerBound(takenEnd, a + 1, meter); return i < takenEnd.length && takenStart[i] < b; };
  for (const m of s.matchAll(/\d+(?:[ -]\d+)*/g)) {
    meter.steps++;
    const run = m[0], start = m.index, end = start + run.length;
    if (overlaps(start, end)) continue;
    const p = s[start - 1], p2 = s[start - 2], n = s[end], n2 = s[end + 1];
    if (p && "#$€£+/".includes(p)) continue;
    if (isWord(p) || (p === "-" && isWord(p2)) || ((p === "." || p === ",") && isDigit(p2))) continue;
    if (isWord(n) || n === "%" || (n && ".,/".includes(n) && isDigit(n2))) continue;
    const groups = run.split(/[ -]/);
    const add = (v, a, b) => { if (v.length >= 4 && v.length <= 8 && !yearByMonth(s, a, b, v)) out.push({ start: a, end: b, value: v, digits: true }); };
    if (groups.length === 1) { add(run, start, end); continue; }
    const joined = groups.join("");
    if (groups.every((g) => g.length >= 3 && g.length <= 4) && joined.length >= 6 && joined.length <= 8) { add(joined, start, end); continue; }
    // "482913 10 minutes": two space-separated groups are two tokens. Three
    // or more groups, or a dash, is a phone, a date or an id: never a code.
    if (groups.length === 2 && !run.includes("-")) {
      add(groups[0], start, start + groups[0].length);
      add(groups[1], end - groups[1].length, end);
    }
  }
  // The lookaheads stop at 7 chars: a token is at most 8 (the {4,8} below),
  // so a letter or digit past the 7th char is never inside it.
  for (const m of s.matchAll(/(?<![\w#$€£+/-])(?=[A-Z0-9]{0,7}[A-Z])(?=[A-Z0-9]{0,7}\d)[A-Z0-9]{4,8}(?![\w])/g)) {
    meter.steps++;
    out.push({ start: m.index, end: m.index + m[0].length, value: m[0], digits: false });
  }
  return out;
}

// The keyword candidate nearest to a hit in one text, or null.
// Hits do not overlap, so their starts and ends are both sorted. For one
// candidate, the nearest hit after it is the first start >= c.end, and the
// nearest hit before it is the last end <= c.start: two lowerBound lookups.
function nearest(raw, meter) {
  const s = clean(raw, meter);
  const cands = candidates(s, meter);
  const banned = [];
  const hitStart = [];
  const hitEnd = [];
  for (const m of s.matchAll(KEYWORD_RE)) {
    meter.steps++;
    const start = m.index, end = start + m[0].length;
    if (/code$/i.test(m[0]) && NEGATED_RE.test(s.slice(Math.max(0, start - 20), start))) { banned.push(end); continue; }
    hitStart.push(start);
    hitEnd.push(end);
  }
  let best = null;
  for (const c of cands) {
    meter.steps++;
    // A banned span is [a, a + 4]; all have one width, so only the last a <= c.start can hold c.start.
    const bi = lowerBound(banned, c.start + 1, meter) - 1;
    if (bi >= 0 && c.start <= banned[bi] + 4) continue;
    let d = null;
    const ai = lowerBound(hitStart, c.end, meter);
    if (ai < hitStart.length && hitStart[ai] - c.end <= BEFORE) d = hitStart[ai] - c.end;
    const pi = lowerBound(hitEnd, c.start + 1, meter) - 1;
    if (pi >= 0 && c.start - hitEnd[pi] <= AFTER && (d === null || c.start - hitEnd[pi] < d)) d = c.start - hitEnd[pi];
    if (d === null) continue;
    if (!best || d < best.d || (d === best.d && c.digits && !best.c.digits)) best = { d, c };
  }
  return best ? best.c.value : null;
}

// A body line that is only a 4-8 digit token (not a year).
function loneLine(raw, meter) {
  for (const line of clean(raw, meter).split(/\r?\n/)) {
    meter.steps++;
    const v = line.trim();
    if (/^\d{4,8}$/.test(v) && !(v.length === 4 && +v >= 1900 && +v <= 2099)) return v;
  }
  return null;
}

export function extractCode(subject, text, meter = { steps: 0 }) {
  const code = nearest(subject, meter) ?? nearest(text, meter) ?? loneLine(text, meter);
  return code ? { code, status: "code" } : { code: null, status: "no_code" };
}
