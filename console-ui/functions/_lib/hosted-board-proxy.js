// Request helpers of the same-origin proxy /api/hosted-board/* (BH-8920 T6).
// The proxy itself, and the rules for which credential goes upstream, are in
// functions/api/hosted-board/[[path]].js, the only caller of this file.

// The value of cookie `name` in a Cookie header, or null.
export function cookieValue(header, name) {
  for (const part of String(header || '').split(';')) {
    const i = part.indexOf('=');
    if (i < 0) continue;
    if (part.slice(0, i).trim() === name) {
      const v = part.slice(i + 1).trim();
      return v === '' ? null : v;
    }
  }
  return null;
}

// True when a write comes from this origin (the _middleware.js rule).
export function sameOrigin(request) {
  const origin = request.headers.get('origin');
  if (origin !== null) return origin === new URL(request.url).origin;
  const site = request.headers.get('sec-fetch-site');
  return site === null || site === 'same-origin';
}
