// bin/lib/web-task/guards.mjs — the pure guards of the web-task agent
// (BH-7594, slice S1). No browser, no I/O: bin/web-task-agent.mjs calls them
// in its tool layer, and tests/web-task-lane.bh-7594-test.sh drives them on
// plain inputs.
//
//   normDomains(list)        the allow-list, lowercased, trimmed, without a
//                            trailing dot, empties and malformed entries dropped
//   hostAllowed(url, list)   true only for an http/https URL whose host is a
//                            listed entry or a subdomain of one. An IPv4 entry
//                            matches itself only. An empty list allows nothing.
//   isPrivateHost(host)      true for a host of this machine or its network
//                            (BH-11952): loopback, RFC 1918, link-local, carrier
//                            NAT, unspecified, the IPv6 local ranges, an IPv6
//                            form that holds such an IPv4 address, and the names
//                            localhost, *.localhost, *.local and *.internal. The
//                            URL parser reads the decimal, octal and hex forms.
//                            It reads the name only: a public name that resolves
//                            to a private address is not seen.
//   navDecision({ url, isNav, frameKnown, top, allow }) -> { ok, kind, main }
//                            the one URL gate of the agent. isNav: a frame loads
//                            a document. frameKnown false (the request of a new
//                            window has no frame yet) counts as the main frame.
//                            A private host passes only when that exact host is
//                            in allow, for every request. A navigation, subframes
//                            included, passes only to an allowed host.
//                            kind: "private", "host" (main frame), "frame" or "".
//   resolverRules(allow)     the --host-resolver-rules value that gives the
//                            private hosts no address, except the hosts in allow.
//                            It covers what no request hook sees: the redirects
//                            of an image or a script, and a web worker.
//   isSubmitLike(desc)       true for a control a read-only run must not click.
//                            It is isWriteAction of bin/lib/web-write-step.mjs
//                            (one classifier for the read-only refusal and the
//                            write gate): a submit input, a button that submits
//                            its form, or a control whose name or role reads as
//                            submit, pay, delete, send, save, confirm, update or
//                            apply (and their kin)
//   sanitizeTyped(text)      typed text without CR or LF, so a `type` action can
//                            never press Enter into a form

import { isWriteAction } from "../web-write-step.mjs";

const IPV4 = /^\d{1,3}(\.\d{1,3}){3}$/;
const ENTRY = /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$/;

export function normDomains(list) {
  const src = Array.isArray(list) ? list : String(list ?? "").split(/[\s,]+/);
  const out = [];
  for (const raw of src) {
    const d = String(raw ?? "").trim().toLowerCase().replace(/\.+$/, "");
    if (d && ENTRY.test(d) && !out.includes(d)) out.push(d);
  }
  return out;
}

export function hostAllowed(url, list) {
  let u;
  try { u = new URL(String(url)); } catch { return false; }
  if (u.protocol !== "http:" && u.protocol !== "https:") return false;
  if (u.username || u.password) return false;
  const host = u.hostname.toLowerCase().replace(/\.+$/, "");
  if (!host) return false;
  for (const d of normDomains(list)) {
    if (host === d) return true;
    if (!IPV4.test(d) && !IPV4.test(host) && host.endsWith("." + d)) return true;
  }
  return false;
}

const PRIVATE_NAMES = ["localhost", "local", "internal", "flycast"];

const privateV4 = ([a, b]) => a === 0 || a === 10 || a === 127 || (a === 169 && b === 254)
  || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127);

// v6(host) — the 8 groups of an IPv6 address in the form the URL parser prints.
function v6(host) {
  const [head, tail] = host.split("::");
  const part = (s) => (s ? s.split(":").map((x) => parseInt(x, 16)) : []);
  const h = part(head);
  const t = part(tail);
  return tail === undefined ? h : [...h, ...Array(8 - h.length - t.length).fill(0), ...t];
}

export function isPrivateHost(host) {
  const raw = String(host ?? "").trim();
  let h;
  try { h = new URL(`http://${raw.includes(":") && !raw.startsWith("[") ? `[${raw}]` : raw}/`).hostname; } catch { return false; }
  h = h.toLowerCase().replace(/\.+$/, "");
  if (IPV4.test(h)) return privateV4(h.split(".").map(Number));
  if (h.startsWith("[")) {
    const g = v6(h.slice(1, -1));
    const v4 = (i) => privateV4([g[i] >> 8, g[i] & 255]);
    const zero = (n) => g.slice(0, n).every((x) => x === 0);
    if ((g[0] & 0xfe00) === 0xfc00 || (g[0] & 0xff80) === 0xfe80) return true; // fc00::/7, fe80::/10, fec0::/10
    if (zero(6) || (zero(5) && g[5] === 0xffff)) return v4(6); // ::, ::1, ::a.b.c.d, ::ffff:a.b.c.d
    if (g[0] === 0x64 && g[1] === 0xff9b) return v4(6); // NAT64
    return g[0] === 0x2002 && v4(1); // 6to4
  }
  return PRIVATE_NAMES.some((n) => h === n || h.endsWith(`.${n}`));
}

export function navDecision({ url, isNav = true, frameKnown = true, top = true, allow } = {}) {
  const main = isNav && (!frameKnown || top);
  let host = "";
  try { host = new URL(String(url)).hostname.toLowerCase().replace(/\.+$/, ""); } catch { host = ""; }
  if (host && isPrivateHost(host) && !normDomains(allow).includes(host)) return { ok: false, kind: "private", main };
  if (isNav && !hostAllowed(url, allow)) return { ok: false, kind: main ? "host" : "frame", main };
  return { ok: true, kind: "", main };
}

export function resolverRules(allow) {
  const seq = (from, to, f) => Array.from({ length: to - from + 1 }, (_, i) => f(from + i));
  const hosts = ["0.*", "10.*", "127.*", "169.254.*", "192.168.*", ...seq(16, 31, (n) => `172.${n}.*`), ...seq(64, 127, (n) => `100.${n}.*`),
    "[*", ...PRIVATE_NAMES.flatMap((n) => [n, `*.${n}`])];
  // A listed name such as 10.example.com, and its subdomains, keep their address.
  const keep = normDomains(allow).flatMap((d) => (isPrivateHost(d) ? [d] : [d, `*.${d}`]));
  return [...hosts.map((h) => `MAP ${h} ~NOTFOUND`), ...keep.map((d) => `EXCLUDE ${d}`)].join(", ");
}

export function isSubmitLike(desc) {
  return isWriteAction(desc);
}

export function sanitizeTyped(text) {
  return String(text ?? "").replace(/[\r\n]/g, "");
}
