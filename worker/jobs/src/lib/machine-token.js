// The one-project machine token (BH-11971, BH-11951.1).
//
//   hmt1.<base64url JSON {p, k, r, repo?, iat, exp}>.<hex HMAC-SHA256>
//
// p is the project, k the ticket or lane, r the role, repo (optional) the
// owner/name of the project's GitHub repo. The HMAC key is the raw
// 32 bytes of HMAC-SHA256(HARNESS_SECRET, "machine-token-v1") and the signed
// text is `hmt1.<payload part>` exactly as received. So the token needs no
// table, a rotation of HARNESS_SECRET voids every one of them, and a holder
// cannot get HARNESS_SECRET from it. The writer is mt_mint
// (bin/lib/machine-token.sh). What a valid token may do is
// lib/machine-token-policy.js.
import { hexEqual, hexOf, hmacSha256Hex } from "./core.js";

const VERSION = "hmt1";
const ROLES = ["build", "lane"];
const NAME_RE = /^[A-Za-z0-9._-]{1,64}$/;
const REPO_RE = /^[A-Za-z0-9._-]{1,64}\/[A-Za-z0-9._-]{1,100}$/;
// A security rule, not a tuning knob: a settings row could be raised with the
// same bearer that this limit protects.
const MAX_LIFE_S = 86400;

const utf8 = (s) => new TextEncoder().encode(s);

function payloadOf(part) {
  try {
    const bin = atob(part.replace(/-/g, "+").replace(/_/g, "/"));
    const c = JSON.parse(new TextDecoder().decode(Uint8Array.from(bin, (ch) => ch.charCodeAt(0))));
    return c && typeof c === "object" ? c : null;
  } catch { return null; }
}

// verifyMachineToken <token> <HARNESS_SECRET> <now, epoch seconds> — the claims
// {p,k,r,iat,exp} and repo when it has one, or null. The signature is checked before the payload is read.
export async function verifyMachineToken(token, secret, nowS) {
  const root = String(secret ?? "").trim();
  const parts = String(token ?? "").split(".");
  if (!root || parts.length !== 3 || parts[0] !== VERSION) return null;
  const raw = Uint8Array.from((await hmacSha256Hex(root, "machine-token-v1")).match(/../g), (h) => parseInt(h, 16));
  const key = await crypto.subtle.importKey("raw", raw, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const want = hexOf(await crypto.subtle.sign("HMAC", key, utf8(`${VERSION}.${parts[1]}`)));
  if (!hexEqual(want, parts[2])) return null;
  const c = payloadOf(parts[1]);
  if (!c) return null;
  const { p, k, r, repo, iat, exp } = c;
  if (typeof p !== "string" || !NAME_RE.test(p) || typeof k !== "string" || !NAME_RE.test(k)) return null;
  if (repo !== undefined && (typeof repo !== "string" || !REPO_RE.test(repo))) return null;
  if (!ROLES.includes(r) || !Number.isSafeInteger(iat) || !Number.isSafeInteger(exp)) return null;
  // exp - now as well: an iat in the future must not lengthen a life.
  if (exp <= nowS || exp <= iat || exp - iat > MAX_LIFE_S || exp - nowS > MAX_LIFE_S) return null;
  return { p, k, r, ...(repo === undefined ? {} : { repo }), iat, exp };
}
