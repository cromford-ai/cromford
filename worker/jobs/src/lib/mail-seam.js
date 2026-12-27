// harness-jobs — the mail seam (BH-8920). The ONLY worker file that calls the
// mail vendor. The vendor is Resend (https://api.resend.com/emails), the
// fleet's mail vendor (bin/lib/vendor/resend.sh, BH-8894). The hosted board's
// invite route (../routes/hosted-board-members.js) sends through it.
//
// mailSeam(env) -> { send({to, subject, text, from, idempotencyKey, timeoutMs}) }
//   Test mode, env.MAIL_SEAM_MODE === "fake": a local fake. send() appends the
//   mail to an outbox kept per env object (a WeakMap, so parallel tests share
//   nothing; or env.MAIL_SEAM_OUTBOX when it is an array, which survives the
//   worker's per-request env copy), makes 0 network calls, and answers {status:"sent", id:"fake-mail-<n>"}.
//   fakeOutbox(env) reads that outbox. Any other method name on the fake
//   throws "mail-seam fake: <name> is not implemented" (scalable tests,
//   BH-7563). `then` is not a method: it answers undefined so `await` on the
//   seam stays safe.
//   Real mode, no env.RESEND_API_KEY or an empty `from`: {status:"not-configured"},
//   0 network calls.
//   Real mode: one POST with Idempotency-Key (Resend sends one mail per key),
//   redirect "manual" and an abort timeout. Answers {status:"sent", id} only
//   when the vendor answered an id, else {status:"failed", reason} where reason
//   is one fixed word: auth | rejected | rate-limited | vendor | timeout | network.
//   A result never holds vendor text or the key.
//
// Contract suite (the real vendor, main and nightly only):
// tests/contract/hosted-board-mail.bh-8920.contract-test.sh.

export const RESEND_URL = "https://api.resend.com/emails";
// Fallback of the settings row hosted_board.mail_timeout_ms (BH-7945). The
// caller passes the row's value as timeoutMs; this is used only when it is not
// an integer >= 1.
export const MAIL_TIMEOUT_MS_DEFAULT = 10000;
const VENDOR_ID_RE = /^[A-Za-z0-9._:-]{1,200}$/;

const outboxes = new WeakMap();

// The outbox of an env: env.MAIL_SEAM_OUTBOX when the caller set it to an
// array, else one array per env object. The worker copies env on every request
// (index.js: `{ ...env, DB: retryingDb(...) }`), so a test that drives
// worker.fetch sets MAIL_SEAM_OUTBOX: [] on its env: the copy keeps the same
// array, and fakeOutbox(env) reads it.
function boxFor(env) {
  if (env && Array.isArray(env.MAIL_SEAM_OUTBOX)) return env.MAIL_SEAM_OUTBOX;
  if (!outboxes.has(env)) outboxes.set(env, []);
  return outboxes.get(env);
}

// The mails the fake sent for this env, oldest first (a copy).
export function fakeOutbox(env) {
  if (env && Array.isArray(env.MAIL_SEAM_OUTBOX)) return [...env.MAIL_SEAM_OUTBOX];
  return [...(outboxes.get(env) || [])];
}

function fakeSeam(env) {
  const box = boxFor(env);
  const impl = {
    async send({ to, subject, text, from, idempotencyKey } = {}) {
      box.push({ to, subject, text, from: from ?? null, idempotencyKey: idempotencyKey ?? null });
      return { status: "sent", id: `fake-mail-${box.length}` };
    },
  };
  return new Proxy(impl, {
    get(target, name) {
      if (typeof name === "symbol" || name === "then") return undefined;
      if (Object.prototype.hasOwnProperty.call(target, name)) return target[name];
      throw new Error(`mail-seam fake: ${String(name)} is not implemented`);
    },
  });
}

function reasonFor(status) {
  if (status === 401 || status === 403) return "auth";
  if (status === 400 || status === 422) return "rejected";
  if (status === 429) return "rate-limited";
  return "vendor";
}

async function realSend(env, { to, subject, text, from, idempotencyKey, timeoutMs } = {}) {
  const key = typeof env.RESEND_API_KEY === "string" ? env.RESEND_API_KEY : "";
  const sender = typeof from === "string" ? from.trim() : "";
  if (key === "" || sender === "") return { status: "not-configured" };
  if (typeof to !== "string" || to === "" || typeof subject !== "string" || subject === "") {
    return { status: "failed", reason: "rejected" };
  }
  const ms = Number.isInteger(timeoutMs) && timeoutMs >= 1 ? timeoutMs : MAIL_TIMEOUT_MS_DEFAULT;
  const headers = { authorization: `Bearer ${key}`, "content-type": "application/json" };
  if (idempotencyKey) headers["idempotency-key"] = String(idempotencyKey);
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), ms);
  let body = null;
  // The timer runs until the body is read: a vendor that sends headers and
  // then stalls is a timeout too.
  try {
    const res = await globalThis.fetch(RESEND_URL, {
      method: "POST",
      headers,
      body: JSON.stringify({ from: sender, to: [to], subject, text: text ?? "" }),
      redirect: "manual",
      signal: ac.signal,
    });
    if (res.status < 200 || res.status > 299) return { status: "failed", reason: reasonFor(res.status) };
    try {
      body = await res.json();
    } catch (err) {
      if (ac.signal.aborted) throw err;
      body = null;
    }
  } catch (err) {
    return { status: "failed", reason: ac.signal.aborted || (err && err.name === "AbortError") ? "timeout" : "network" };
  } finally {
    clearTimeout(timer);
  }
  const id = body && typeof body.id === "string" ? body.id : "";
  if (!VENDOR_ID_RE.test(id)) return { status: "failed", reason: "vendor" };
  return { status: "sent", id };
}

export function mailSeam(env) {
  if (env && env.MAIL_SEAM_MODE === "fake") return fakeSeam(env);
  return { send: (mail) => realSend(env || {}, mail) };
}
