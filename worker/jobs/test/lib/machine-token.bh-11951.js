// A node-side hmt1 minter for the BH-11951 suites, written from the token's
// spec and not from the verifier: base64url(JSON) and an HMAC-SHA256 over
// "hmt1.<payload>" with the raw HMAC(secret, "machine-token-v1") as the key.
import { createHmac } from 'node:crypto';

export const b64 = (v) => Buffer.from(typeof v === 'string' ? v : JSON.stringify(v)).toString('base64url');
export const sign = (part, secret, ver = 'hmt1') =>
  createHmac('sha256', createHmac('sha256', secret.trim()).update('machine-token-v1').digest())
    .update(`${ver}.${part}`).digest('hex');
export function mint(claims, secret, ver = 'hmt1') {
  const part = b64(claims);
  return `${ver}.${part}.${sign(part, secret, ver)}`;
}
