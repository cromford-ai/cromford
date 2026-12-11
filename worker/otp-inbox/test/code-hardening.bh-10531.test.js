// BH-10531 item 9: code extraction runs in linear time.
//   H1 12 real-shaped mails give the codes the old code gave. The outputs were
//      captured from the old src/code.js (main 09d9880f) before the change.
//   H2 an address followed by punctuation is blanked whole (the one intended
//      change): `mail me at x@ex.com.` keeps no "." and no glued digits.
//   H3 a 200 KB adversarial body (`a@` repeated, long [A-Z0-9] runs, 5,000
//      keyword hits) stays inside the op bound of the op-count seam.
//   H4 10x more input costs at most OPS_GROWTH_MAX x more ops (a quadratic
//      scan costs ~100x). No wall clock: the seam counts loop steps.
//   H5 the lookaheads bounded to {0,7} still see the 8th char of a token.
import test from 'node:test';
import assert from 'node:assert/strict';

const { extractCode, clean } = await import('../src/code.js').catch(() => ({}));
const { parseMime } = await import('../src/mime.js').catch(() => ({}));

// Fixture mails: vendor and person names are fake on purpose.
const MAILS = [
  ['[Example Git] Please verify your device', 'Hey octo-fixture!\n\nA sign in attempt requires further verification because we did not recognize your device. To complete the sign in, enter the verification code on the unrecognized device.\n\nDevice: Chrome on Linux\nVerification code: 739201\n\nIf you did not attempt to sign in to your account, your password may be compromised. Visit https://git.example.test/settings/security to create a new, strong password.\n\nThanks,\nThe Example Git Team', '739201'],
  ['G-551204 is your Example verification code', 'Example\nVerify your email address\n\nG-551204\n\nSent to fixture.user@mail.example.test on 2026-11-28 at 10:36. Do not share this code.', '551204'],
  ['Your Example Cloud verification code', 'Hello,\n\nThanks for starting the new account creation process. We want to make sure it\'s really you.\nPlease enter the following verification code when prompted.\n\nVerification code\n\n408113\n\n(This code is valid for 10 minutes)\n\nExample Cloud will never email you and ask you to disclose your password or credit card.\n', '408113'],
  ['Slackfixture confirmation code: K7Q-2ZP', 'Confirm your email address\n\nYour confirmation code is below - enter it in your open browser window and we\'ll help you get signed in.\n\nK7Q-2ZP\n\nIf you did not request this email, reply to help@slackfixture.example.test.\n', null],
  ['Your Example Pay login code', 'Hi there,\n\nUse this code to sign in to Example Pay: 22 81 77\n\nThis code expires at 14:05 UTC. Questions? Mail support@pay.example.test.\n\nExample Pay, 510 Townsend St, San Francisco CA 94103', null],
  ['Security code for your account', 'Fixture Bank\n\nYour one-time passcode is 5531 0912.\n\nReference #77812345. Call +1 415 555 0100 if this was not you.\nAmount pending: $1,250.00\n', '55310912'],
  ['Action required: sign-in to Example Mail', 'Use this code to finish signing in: QX4T9M\nRequested from IP 192.0.2.44 on Nov 28, 2026.\nYour promo code SAVE2026 is still active.\n', 'QX4T9M'],
  ['Welcome to Example Shop', 'Thanks for your order #10045123 placed on 11/28/2026.\nYour discount code WELCOME10 applies to the next order.\nShip to ZIP code 94107. Questions: orders@shop.example.test.', null],
  ['Your verification PIN', 'PIN: 4417\nEnter it within 5 minutes. Sent to ops-fixture@corp.example.test, not to anyone else.', '4417'],
  ['Sign in to Example Docs', 'Welcome back! Enter this to continue:\n\n730415\n\nThis request came from www.docs.example.test/login?next=%2Fhome at 09:12.\n', '730415'],
  ['Example Air: your trip in Dec 2026', 'Flight EA 1234 departs 2026-12-02T08:15Z. Seat 14C.\nManage it at https://air.example.test/trips/AB12CD.\nQuestions? reply to trips@air.example.test.', null],
  ['Re: account access', 'From: helpdesk@it.example.test\n\nYour temporary access code is 61 0 9 2 3? No - the code is 610923.\nContact me at x@ex.com. Thanks.\n', '610923'],
];

const want = (code) => (code ? { code, status: 'code' } : { code: null, status: 'no_code' });

test('H1 12 real-shaped mails give the same codes as the old code', () => {
  assert.equal(typeof extractCode, 'function', 'src/code.js exports extractCode');
  assert.equal(MAILS.length, 12);
  for (const [subject, text, code] of MAILS) {
    assert.deepEqual(extractCode(subject, text), want(code), `subject=${JSON.stringify(subject)}`);
  }
});

test('H2 an address followed by punctuation is blanked whole, the length kept', () => {
  assert.equal(typeof clean, 'function', 'src/code.js exports clean');
  const s = 'mail me at x@ex.com.';
  assert.equal(clean(s), 'mail me at ' + ' '.repeat('x@ex.com.'.length));
  assert.equal(clean('to a@b@c.example.test! now'), 'to ' + ' '.repeat('a@b@c.example.test!'.length) + ' now');
  // Not an address: no part before the @, no dot after it, a one-letter tld.
  for (const keep of ['@ex.com', 'x@excom', 'x@ex.c', 'x@.com']) assert.equal(clean(`a ${keep} b`), `a ${keep} b`, keep);
  // Separators still end the token, so a bracketed or comma-ended address
  // leaves the separator in place.
  assert.equal(clean('(x@ex.com), y'), '(' + ' '.repeat(8) + '), y');
  // Digits glued to an address are part of it, never a code.
  assert.deepEqual(extractCode('', 'Your code: x@ex.com.482913'), want(null));
  assert.deepEqual(extractCode('', 'Your code: x@ex.com. 482913'), want('482913'));
});

test('H2 through parseMime: a CRLF mail whose address ends a sentence', () => {
  assert.equal(typeof parseMime, 'function', 'src/mime.js exports parseMime');
  const raw = 'From: Fixture Vendor <no-reply@vendor.example.test>\r\nTo: otp@inbox.example.test\r\nSubject: Your sign-in\r\nMessage-ID: <fixture-bh10531-h2@vendor.example.test>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nYour login code was sent to otp@inbox.example.test.123456\r\n\r\n204817\r\n';
  const m = parseMime(new Uint8Array(Buffer.from(raw, 'utf8')));
  assert.deepEqual(extractCode(m.headers.get('subject'), m.bodyText), want('204817'));
});

// One adversarial body of k units. k=10 is about 200 KB.
function adversarial(k) {
  const parts = [];
  for (let i = 0; i < k; i++) {
    parts.push('a@'.repeat(5000)); // one 10 KB token with 5,000 @ and no dot
    parts.push(' ' + 'ABCDEFGH12345678'.repeat(100)); // a 1.6 KB [A-Z0-9] run
    parts.push(' ' + '7'.repeat(1600) + ' ');
    parts.push('code 482913 '.repeat(460)); // 460 keyword hits, 460 candidates
    parts.push('zip code 1234 '.repeat(50)); // banned spans
    parts.push('G-123456 '.repeat(50)); // taken spans
    parts.push('verify AB12CD 2026-11-28 x@ex.com. '.repeat(40));
  }
  return parts.join('\n');
}

const OPS_PER_CHAR_MAX = 4;
const OPS_GROWTH_MAX = 20;

function ops(text) {
  const meter = { steps: 0 };
  const r = extractCode('Your sign-in', text, meter);
  return { r, steps: meter.steps };
}

test('H3 a 200 KB adversarial body stays inside the op bound', () => {
  assert.equal(typeof extractCode, 'function', 'src/code.js exports extractCode');
  // The seam must count work, or the bound below proves nothing. This runs
  // first so code without the seam fails here, before the large body.
  assert.ok(ops('Your code is 482913').steps > 0, 'op-count seam: extractCode(subject, text, meter) counts meter.steps');
  const body = adversarial(10);
  assert.ok(body.length >= 200_000, `body is ${body.length} chars`);
  const keywordHits = (body.match(/(?<!zip )\bcode\b|\bverify\b/g) || []).length;
  assert.ok(keywordHits >= 5000, `${keywordHits} keyword hits`);
  const { r, steps } = ops(body);
  assert.deepEqual(r, want('482913'));
  assert.ok(steps <= OPS_PER_CHAR_MAX * body.length, `${steps} ops for ${body.length} chars (max ${OPS_PER_CHAR_MAX * body.length})`);
});

test('H4 10x more input costs at most OPS_GROWTH_MAX x more ops', () => {
  assert.equal(typeof extractCode, 'function', 'src/code.js exports extractCode');
  assert.ok(ops('Your code is 482913').steps > 0, 'op-count seam: extractCode(subject, text, meter) counts meter.steps');
  const small = ops(adversarial(1)).steps;
  const large = ops(adversarial(10)).steps;
  assert.ok(large <= OPS_GROWTH_MAX * small, `ops ${small} -> ${large}: ratio ${(large / small).toFixed(1)} (max ${OPS_GROWTH_MAX})`);
});

test('H5 the bounded lookaheads still see a letter or digit in the 8th char', () => {
  assert.equal(typeof extractCode, 'function', 'src/code.js exports extractCode');
  assert.deepEqual(extractCode('', 'Your code is 1234567A'), want('1234567A'));
  assert.deepEqual(extractCode('', 'Your code is ABCDEFG1'), want('ABCDEFG1'));
  assert.deepEqual(extractCode('', 'Your code is ABCDEFGH1'), want(null), '9 chars is never a code');
});
