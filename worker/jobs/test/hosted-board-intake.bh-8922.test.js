// BH-8922 T3: the gated intake routes POST /api/hosted-board-intake/<p>/<step>
// through the REAL worker.fetch (test/lib/hosted-board-mirror.bh-8922.js).
// Each test seeds its own project.
//
//   N1 begin adds the columns to a database without them, creates the board row
//      and takes the lease; each 409 names its cause and writes nothing
//   N2 the same apply twice: 0 for all four counts the second time; a change
//      updates only what changed
//   N3 an internal comment is stored internal: no member gets it or its count
//   N4 key and number: GitHub #12 is <PREFIX>-12, a second Jira prefix gets a
//      negative number, the first create on such a board is number 1
//   N5 diff: new, changed, same-second, grown, half-applied and stale tickets,
//      and not an unchanged one
//   N6 no bearer and a board token are 401; a bad body is a 400
//   N7 a lost lease is 409 and 0 changes on every step; projects stay apart
//   N8 write: one claim, each state change once, and only from the right state
//   N9 end: the watermark, the failure count and the open writes
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  fresh, call, setting, rows, count, ticketRow, dump, issue, seat, step, begin, tk, cm, apply, tick, at, P, BOARD, SECRET,
} from './lib/hosted-board-mirror.bh-8922.js';

const board = (E, p) => rows(E, 'SELECT * FROM hosted_board_boards WHERE project=?', p)[0];
const on = (E, p) => setting(E, `tracker_mirror.${p}`, '1');

test('N1 begin creates the board row and takes the lease, on a database without the added columns', async (t) => {
  const E = await fresh(t); if (!E) return;
  const cols = () => rows(E, 'PRAGMA table_info(hosted_board_boards)').map((r) => r.name);
  assert.ok(!cols().includes('mirror_source'), 'the composed schema has no added column');
  on(E, 'n1');
  const b = await begin(E, 'n1');
  assert.equal(b.watermark, null);
  assert.deepEqual(b.writes, []);
  assert.equal(b.overlapS, 60);
  assert.ok(cols().includes('mirror_source'));
  const row = board(E, 'n1');
  assert.equal(row.id, 'product-board');
  assert.equal(row.key_prefix, 'CROM');
  assert.equal(row.mirror_source, 'jira');
  assert.equal(row.mirror_lease_id, b.lease);
  assert.match(b.lease, /^box-a\./);
  const left = (Date.parse(row.mirror_lease_until) - Date.parse(at(0))) / 1000;
  assert.ok(left >= 299 && left <= 420, `the lease is hosted_board.intake_lease_s long: ${left}`);
});

test('N1 each begin refusal is a 409 with its name, and writes nothing', async (t) => {
  const E = await fresh(t); if (!E) return;
  // The columns exist from here on, so "nothing written" compares rows only.
  await tick(E, 'warm', []);
  const refused = async (p, body, error) => {
    const before = dump(E);
    const r = await step(E, p, 'begin', { source: 'jira', keyPrefix: 'CROM', box: 'box-b', ...body });
    assert.equal(r.status, 409, `${error}: ${r.text}`);
    assert.equal(r.body.error, error);
    assert.ok(r.body.reason.length > 0, 'a reason');
    assert.equal(dump(E), before, `${error} writes nothing`);
    return r.body;
  };
  await refused('n1-none', {}, 'mirror_off');
  setting(E, 'tracker_mirror.n1-zero', '0');
  await refused('n1-zero', {}, 'mirror_off');
  setting(E, 'tracker_mirror.n1-adopted', 'adopted');
  await refused('n1-adopted', {}, 'adopted');
  on(E, 'n1-prefix');
  await refused('n1-prefix', { keyPrefix: null }, 'no_key_prefix');
  await refused('n1-prefix', { keyPrefix: 'bad prefix' }, 'no_key_prefix');
  on(E, 'n1-held');
  await begin(E, 'n1-held');
  const held = await refused('n1-held', {}, 'lease_held');
  assert.match(held.reason, /box-a/, 'the reason names the holder');
  await tick(E, 'n1-src', []);
  assert.match((await refused('n1-src', { source: 'linear' }, 'source_changed')).reason, /jira/);
  const token = await issue(E, 'n1-hosted', 'HB');
  assert.equal((await call(E, 'POST', BOARD('n1-hosted'), { token, body: { title: 'mine' } })).status, 201);
  on(E, 'n1-hosted');
  await refused('n1-hosted', {}, 'has_hosted_tickets');
  await tick(E, 'n1-arch', []);
  E.db.prepare("UPDATE hosted_board_boards SET archived_at=? WHERE project='n1-arch'").run(at(-1));
  await refused('n1-arch', {}, 'board_archived');
  // A board of its own, with no ticket yet, keeps its prefix.
  await issue(E, 'n1-own', 'OWN');
  on(E, 'n1-own');
  await begin(E, 'n1-own', { source: 'github-issues', keyPrefix: null });
  assert.equal(board(E, 'n1-own').key_prefix, 'OWN');
});

test('N1 an expired lease is taken over, and two begins at once give one lease', async (t) => {
  const E = await fresh(t); if (!E) return;
  on(E, 'n1x');
  const a = await begin(E, 'n1x');
  E.db.prepare('UPDATE hosted_board_boards SET mirror_lease_until=? WHERE project=?').run(at(-1), 'n1x');
  const both = await Promise.all(['box-b', 'box-c'].map((box) => step(E, 'n1x', 'begin', { source: 'jira', keyPrefix: 'CROM', box })));
  assert.deepEqual(both.map((r) => r.status).sort(), [200, 409]);
  assert.notEqual(board(E, 'n1x').mirror_lease_id, a.lease);
});

test('N1 a begin that crosses the end of the mirror takes no lease', async (t) => {
  let off = null;
  const E = await fresh(t, { beforeRun: (sql) => { if (off && /^UPDATE hosted_board_boards/.test(sql)) off(); } }); if (!E) return;
  await tick(E, 'n1c', []);
  off = () => { off = null; setting(E, 'tracker_mirror.n1c', 'adopted'); };
  const r = await step(E, 'n1c', 'begin', { source: 'jira', keyPrefix: 'CROM' });
  assert.equal(off, null, 'the race ran');
  assert.deepEqual([r.status, r.body.error], [409, 'mirror_off'], r.text);
  assert.equal(board(E, 'n1c').mirror_lease_id, null);
});

test('N2 the same apply twice inserts and updates nothing the second time', async (t) => {
  const E = await fresh(t); if (!E) return;
  on(E, 'n2');
  const { lease } = await begin(E, 'n2');
  const ticket = tk('CROM-7', { body: 'a "quoted" body', triageVerdict: 'ready', waitingOn: 'Client' });
  const comments = [cm('901'), cm('902', { createdAt: '2026-01-02T10:00:00.123+0200' }), cm('903', { author: null })];
  assert.deepEqual(await apply(E, 'n2', lease, ticket, comments),
    { ticketsInserted: 1, ticketsUpdated: 0, commentsInserted: 3, commentsUpdated: 0 });
  const row = ticketRow(E, 'n2', 'CROM-7');
  assert.equal(row.key, 'CROM-7');
  assert.equal(row.number, 7);
  assert.equal(row.source, 'jira');
  assert.equal(row.title, 'Title CROM-7');
  assert.equal(row.description, 'a "quoted" body');
  assert.equal(row.status, 'todo');
  assert.equal(row.external_status, 'To Do');
  assert.equal(row.waiting_on, 'client');
  assert.equal(row.triage_verdict, 'ready');
  assert.equal(row.labels, '["ai-build"]');
  assert.equal(row.external_url, 'https://tracker.example/CROM-7');
  assert.equal(row.updated_at, ticket.updatedAt);
  assert.equal(row.created_at, '2026-01-02T08:00:00Z', 'the earliest time in the read');
  assert.equal(row.comment_count, 3);
  assert.ok(row.external_read_at, 'the read time is stored');
  const second = rows(E, "SELECT * FROM hosted_board_comments WHERE project='n2' AND external_id='902'")[0];
  assert.equal(second.created_at, '2026-01-02T08:00:00Z', 'an offset is stored as UTC');
  assert.equal(second.ticket_id, row.id);

  const counts = () => [count(E, 'hosted_board_tickets', 'n2'), count(E, 'hosted_board_comments', 'n2')];
  const before = counts();
  assert.deepEqual(await apply(E, 'n2', lease, ticket, comments),
    { ticketsInserted: 0, ticketsUpdated: 0, commentsInserted: 0, commentsUpdated: 0 });
  assert.deepEqual(counts(), before);

  const next = { ...ticket, status: 'review', externalStatus: 'In Review', waitingOn: null, updatedAt: at(-60) };
  assert.deepEqual(await apply(E, 'n2', lease, next, [cm('901', { body: 'edited' }), ...comments.slice(1), cm('904')]),
    { ticketsInserted: 0, ticketsUpdated: 1, commentsInserted: 1, commentsUpdated: 1 });
  const after = ticketRow(E, 'n2', 'CROM-7');
  assert.deepEqual([after.id, after.status, after.external_status, after.waiting_on, after.updated_at, after.comment_count],
    [row.id, 'review', 'In Review', 'team', at(-60), 4]);
  assert.ok(after.turn_changed_at, 'a turn that changed has its time');
  assert.equal(rows(E, "SELECT body FROM hosted_board_comments WHERE project='n2' AND external_id='901'")[0].body, 'edited');
  // A re-read by age has no updatedAt: the stored one stays.
  assert.equal((await apply(E, 'n2', lease, { ...next, updatedAt: null }, [])).ticketsUpdated, 0);
  assert.equal(ticketRow(E, 'n2', 'CROM-7').updated_at, at(-60));
  assert.equal((await apply(E, 'n2', lease, { ...next, title: 'found by age', updatedAt: null }, [])).ticketsUpdated, 1);
  assert.deepEqual([ticketRow(E, 'n2', 'CROM-7').title, ticketRow(E, 'n2', 'CROM-7').updated_at], ['found by age', at(-60)]);
  assert.equal(count(E, 'hosted_board_events', 'n2'), 0, 'intake writes no board event');
});

test('N2 each tracker field alone is one update', async (t) => {
  const E = await fresh(t); if (!E) return;
  on(E, 'n2f');
  const { lease } = await begin(E, 'n2f');
  const base = tk('CROM-1');
  await apply(E, 'n2f', lease, base, [cm('1')]);
  let cur = base;
  for (const [k, v] of [['title', 'new'], ['body', 'new'], ['status', 'done'], ['externalStatus', 'Done'], ['waitingOn', 'client'],
    ['triageVerdict', 'ready'], ['labels', ['x']], ['url', 'https://tracker.example/new'], ['updatedAt', at(-5)]]) {
    cur = { ...cur, [k]: v };
    assert.equal((await apply(E, 'n2f', lease, cur)).ticketsUpdated, 1, k);
    assert.equal((await apply(E, 'n2f', lease, cur)).ticketsUpdated, 0, `${k} again`);
  }
  for (const over of [{ author: 'Sam' }, { author: 'Sam', body: 'x' }, { author: 'Sam', body: 'x', internal: true }]) {
    assert.equal((await apply(E, 'n2f', lease, cur, [cm('1', over)])).commentsUpdated, 1, JSON.stringify(over));
  }
});

test('N3 an internal tracker comment reaches the operator and no member, count included', async (t) => {
  const E = await fresh(t); if (!E) return;
  await tick(E, 'n3', [[tk('CROM-1'), [cm('1', { body: 'fixture-internal-note', internal: true }), cm('2')]]]);
  assert.deepEqual(rows(E, "SELECT external_id, is_internal FROM hosted_board_comments WHERE project='n3' ORDER BY external_id"),
    [{ external_id: '1', is_internal: 1 }, { external_id: '2', is_internal: 0 }]);
  for (const role of ['owner', 'member', 'viewer']) {
    const who = seat(E, 'n3', role);
    const r = await call(E, 'GET', `${P('n3')}/tickets/CROM-1`, who);
    assert.equal(r.status, 200, r.text);
    assert.deepEqual(r.body.comments.map((c) => c.body), ['comment 2'], role);
    assert.equal(r.body.commentCount, 1, role);
    const list = await call(E, 'GET', BOARD('n3'), who);
    assert.equal(list.body.tickets[0].commentCount, 1, role);
    assert.ok(!(r.text + list.text).includes('fixture-internal-note'), role);
  }
  const op = await issue(E, 'n3', null, 'operator');
  const r = await call(E, 'GET', `${P('n3')}/tickets/CROM-1`, { token: op });
  assert.deepEqual(r.body.comments.map((c) => [c.body, c.isInternal]).sort(), [['comment 2', false], ['fixture-internal-note', true]]);
  assert.equal(r.body.commentCount, 2);
});

test('N4 key and number fit the unique indexes', async (t) => {
  const E = await fresh(t); if (!E) return;
  await tick(E, 'n4g', [[tk('12'), []]], { source: 'github-issues', keyPrefix: 'OMY' });
  assert.deepEqual(rows(E, "SELECT key, number FROM hosted_board_tickets WHERE project='n4g'"), [{ key: 'OMY-12', number: 12 }]);
  await tick(E, 'n4j', [[tk('CROM-3'), []], [tk('OPS-3'), []], [tk('OPS-9'), []]]);
  assert.deepEqual(rows(E, "SELECT key, number FROM hosted_board_tickets WHERE project='n4j' ORDER BY number DESC"),
    [{ key: 'CROM-3', number: 3 }, { key: 'OPS-3', number: -1 }, { key: 'OPS-9', number: -2 }]);
  await tick(E, 'n4o', [[tk('OPS-3'), []]]);

  // Adopted: a create counts on from the highest number with the board prefix.
  const op = await issue(E, 'n4', null, 'operator');
  for (const [p, key] of [['n4g', 'OMY-13'], ['n4j', 'CROM-4'], ['n4o', 'CROM-1']]) {
    setting(E, `tracker_mirror.${p}`, 'adopted');
    const r = await call(E, 'POST', BOARD(p), { token: op, body: { title: 'after' } });
    assert.equal(r.status, 201, r.text);
    assert.equal(r.body.key, key);
  }
});

test('N4 a key that a hosted ticket has already is a 409, not a crash', async (t) => {
  const E = await fresh(t); if (!E) return;
  await tick(E, 'n4k', [[tk('CROM-3'), []]]);
  E.db.prepare("UPDATE hosted_board_tickets SET source='hosted', external_id=NULL WHERE project='n4k'").run();
  const { lease } = await begin(E, 'n4k');
  const before = rows(E, "SELECT * FROM hosted_board_tickets WHERE project='n4k'");
  const r = await step(E, 'n4k', 'apply', { lease, ticket: tk('CROM-3'), comments: [cm('1')] });
  assert.equal(r.status, 409, r.text);
  assert.equal(r.body.error, 'key_taken');
  assert.match(r.body.reason, /CROM-3/);
  assert.deepEqual(rows(E, "SELECT * FROM hosted_board_tickets WHERE project='n4k'"), before);
});

test('N5 diff names what to read and nothing else', async (t) => {
  const E = await fresh(t); if (!E) return;
  on(E, 'n5');
  const { lease } = await begin(E, 'n5');
  const old = at(-3600);
  for (const [id, n] of [['CROM-1', 1], ['CROM-2', 0], ['CROM-3', 2], ['CROM-4', 0]]) {
    await apply(E, 'n5', lease, tk(id, { updatedAt: old }), Array.from({ length: n }, (_, i) => cm(`${id}.${i}`)));
  }
  await apply(E, 'n5', lease, tk('CROM-5', { updatedAt: at(-5) }));                 // changed just before its read
  const row = (externalId, updatedAt, commentCount) => ({ externalId, updatedAt, commentCount });
  const diff = async (list) => {
    const r = await step(E, 'n5', 'diff', { lease, rows: list });
    assert.equal(r.status, 200, r.text);
    return r.body.read;
  };
  assert.deepEqual(await diff([row('CROM-1', old, 1), row('CROM-2', old, null), row('CROM-3', old, 1)]), [],
    'unchanged; no count; a comment deleted in the tracker');
  assert.deepEqual(await diff([
    row('CROM-1', at(-10), 1),   // changed
    row('CROM-3', old, 3),       // one more comment
    row('CROM-4', old, 0),       // unchanged
    row('CROM-5', at(-5), 0),    // the second of the last read
    row('CROM-99', old, 0),      // new
    row('CROM-99', old, 0),
  ]), ['CROM-1', 'CROM-3', 'CROM-5', 'CROM-99']);
  assert.deepEqual(await diff([row('CROM-1', '2026-01-02T10:00:00.000+0000', 1)]), ['CROM-1']);
  // An offset spelling of the stored time is no change.
  const plus2 = new Date(Date.parse(old) + 7200e3).toISOString().replace('Z', '+0200');
  assert.deepEqual(await diff([row('CROM-1', plus2, 1)]), []);

  // Half applied: read again, also when its time and count did not change.
  await apply(E, 'n5', lease, tk('CROM-6', { updatedAt: old }), [cm('6.0')], true); // more pages to come
  assert.deepEqual(await diff([row('CROM-6', old, null)]), ['CROM-6']);
  // The tracker's list no longer names it (closed, or its label is gone): it is
  // still read to its end, and never left half copied.
  assert.deepEqual(await diff([]), ['CROM-6']);
  // The last page completes CROM-6.
  await apply(E, 'n5', lease, tk('CROM-6', { updatedAt: old }), [cm('6.1')]);
  assert.deepEqual(await diff([row('CROM-6', old, null)]), []);

  // Stale: open tickets not read for intake_stale_hours, oldest first, bounded.
  setting(E, 'hosted_board.intake_stale_reads_max', '2');
  const read = E.db.prepare("UPDATE hosted_board_tickets SET external_read_at=? WHERE project='n5' AND external_id=?");
  for (const [id, h] of [['CROM-1', 25], ['CROM-2', 30], ['CROM-3', 40], ['CROM-4', 23]]) read.run(at(-h * 3600), id);
  assert.deepEqual(await diff([]), ['CROM-3', 'CROM-2']);
  await apply(E, 'n5', lease, tk('CROM-3', { status: 'done', updatedAt: old }));
  read.run(at(-40 * 3600), 'CROM-3');
  assert.deepEqual(await diff([]), ['CROM-2', 'CROM-1'], 'a finished ticket is not re-read by age');
  setting(E, 'hosted_board.intake_stale_hours', '27');
  assert.deepEqual(await diff([]), ['CROM-2']);
  setting(E, 'hosted_board.intake_stale_hours', 'soon');
  assert.deepEqual(await diff([]), ['CROM-2', 'CROM-1'], 'a bad knob value is the fallback');
});

test('N6 the intake routes take HARNESS_SECRET only, and check the body', async (t) => {
  const E = await fresh(t); if (!E) return;
  const token = await issue(E, 'n6', 'CROM');
  const op = await issue(E, 'n6', null, 'operator');
  on(E, 'n6');
  const before = dump(E);
  for (const name of ['begin', 'diff', 'apply', 'write', 'end']) {
    for (const cred of [{}, { token }, { token: op }, seat(E, `n6-${name}`, 'owner')]) {
      const r = await call(E, 'POST', `/api/hosted-board-intake/n6/${name}`, { ...cred, body: { source: 'jira', keyPrefix: 'CROM' } });
      assert.equal(r.status, 401, `${name}: ${r.text}`);
    }
  }
  assert.equal((await step(E, 'n6', 'nope', {})).status, 404);
  assert.equal((await call(E, 'GET', '/api/hosted-board-intake/n6/begin', { token: SECRET })).status, 404);
  E.db.exec("DELETE FROM hosted_board_members; DELETE FROM hosted_board_sessions");
  assert.equal(dump(E), before);

  for (const body of [{ source: 'board', keyPrefix: 'CROM' }, { source: 'Jira', keyPrefix: 'CROM' }, {}]) {
    const r = await step(E, 'n6', 'begin', body);
    assert.deepEqual([r.status, r.body.error], [400, 'source']);
  }
  assert.equal((await step(E, 'n6', 'begin', { source: 'jira', keyPrefix: 'CROM', box: 'a b' })).body.error, 'box');
  const { lease } = await begin(E, 'n6');
  const seeded = dump(E);
  const bad = async (name, body, error) => {
    const r = await step(E, 'n6', name, { lease, ...body });
    assert.deepEqual([r.status, r.body.error], [400, error], `${name} ${JSON.stringify(body)}: ${r.text}`);
  };
  for (const name of ['diff', 'apply', 'write', 'end']) await bad(name, { lease: undefined }, 'lease');
  await bad('diff', {}, 'rows');
  await bad('diff', { rows: [{ externalId: '12' }] }, 'rows');
  await bad('apply', {}, 'ticket');
  await bad('apply', { ticket: tk('12'), comments: [] }, 'externalId');
  await bad('apply', { ticket: tk('CROM-1', { status: 'Doing' }), comments: [] }, 'status');
  await bad('apply', { ticket: tk('CROM-1', { labels: 'x' }), comments: [] }, 'labels');
  await bad('apply', { ticket: tk('CROM-1', { title: 7 }), comments: [] }, 'title');
  await bad('apply', { ticket: tk('CROM-1') }, 'comments');
  await bad('apply', { ticket: tk('CROM-1'), comments: [cm('')] }, 'comments');
  await bad('apply', { ticket: tk('CROM-1'), comments: [cm('1', { body: null })] }, 'comments');
  await bad('apply', { ticket: tk('CROM-1'), comments: [cm('1', { internal: 'yes' })] }, 'comments');
  await bad('apply', { ticket: tk('CROM-1'), comments: [], more: 'yes' }, 'more');
  await bad('write', { id: 'w', to: 'pending' }, 'to');
  await bad('write', { to: 'sent' }, 'id');
  await bad('write', { id: 'w', to: 'failed' }, 'error');
  await bad('end', {}, 'ok');
  await bad('end', { ok: false }, 'error');
  await bad('end', { ok: true, watermark: 'yesterday' }, 'watermark');
  assert.equal(dump(E), seeded, 'a 400 writes nothing');

  // A link that is not https is not stored; a ticket with no title shows its key.
  await apply(E, 'n6', lease, tk('CROM-2', { url: 'javascript:alert(1)', title: ' ' }));
  const row = ticketRow(E, 'n6', 'CROM-2');
  assert.deepEqual([row.external_url, row.title], [null, 'CROM-2']);
});

test('N7 a lost lease answers 409 on every step and changes nothing', async (t) => {
  const E = await fresh(t); if (!E) return;
  on(E, 'n7');
  const first = await begin(E, 'n7');
  await apply(E, 'n7', first.lease, tk('CROM-1'), [cm('1')]);
  pend(E, 'n7', 'w1');
  E.db.prepare("UPDATE hosted_board_boards SET mirror_lease_until=? WHERE project='n7'").run(at(-1));
  const lost = async () => {
    const before = dump(E);
    for (const [name, body] of [
      ['diff', { rows: [] }], ['apply', { ticket: tk('CROM-1', { title: 'late' }), comments: [cm('1', { body: 'late' }), cm('2')] }],
      ['apply', { ticket: tk('CROM-2'), comments: [cm('3')] }], ['write', { id: 'w1', to: 'sending' }],
    ]) {
      const r = await step(E, 'n7', name, { lease: first.lease, ...body });
      assert.deepEqual([r.status, r.body.error], [409, 'lease_lost'], `${name}: ${r.text}`);
    }
    assert.equal(dump(E), before);
  };
  await lost();                      // expired
  const second = await begin(E, 'n7');
  await lost();                      // taken over by another tick
  assert.equal((await step(E, 'n7', 'end', { lease: first.lease, ok: true })).body.error, 'lease_lost');
  assert.equal(board(E, 'n7').mirror_lease_id, second.lease, 'the old tick does not free the new lease');
});

test('N7 a lease lost between the check and the batch writes nothing', async (t) => {
  let steal = null;
  const E = await fresh(t, { beforeRun: (sql) => { if (steal && /^UPDATE hosted_board_boards/.test(sql)) steal(); } }); if (!E) return;
  on(E, 'n7r');
  const { lease } = await begin(E, 'n7r');
  await apply(E, 'n7r', lease, tk('CROM-1'), [cm('1')]);
  pend(E, 'n7r', 'w1');
  const stored = () => JSON.stringify(['tickets', 'comments', 'tracker_writes'].map((x) => rows(E, `SELECT * FROM hosted_board_${x} WHERE project='n7r'`)));
  const before = stored();
  for (const [name, body] of [
    ['apply', { ticket: tk('CROM-1', { title: 'late' }), comments: [cm('1', { body: 'late' }), cm('2')], more: true }],
    ['apply', { ticket: tk('CROM-2'), comments: [cm('3')] }],
    ['write', { id: 'w1', to: 'sending' }],
  ]) {
    E.db.prepare("UPDATE hosted_board_boards SET mirror_lease_id=? WHERE project='n7r'").run(lease);
    steal = () => { steal = null; E.db.prepare("UPDATE hosted_board_boards SET mirror_lease_id='other' WHERE project='n7r'").run(); };
    const r = await step(E, 'n7r', name, { lease, ...body });
    assert.deepEqual([r.status, r.body.error], [409, 'lease_lost'], r.text);
    assert.equal(steal, null, 'the race ran');
    assert.equal(stored(), before, `${name} ${JSON.stringify(body)}`);
  }
});

test('N7 two projects with one external id stay apart', async (t) => {
  const E = await fresh(t); if (!E) return;
  await tick(E, 'n7a', [[tk('CROM-1', { title: 'of a' }), [cm('1')]]]);
  await tick(E, 'n7b', [[tk('CROM-1', { title: 'of b' }), [cm('1', { body: 'b' }), cm('2')]]]);
  assert.equal(ticketRow(E, 'n7a', 'CROM-1').title, 'of a');
  assert.equal(ticketRow(E, 'n7a', 'CROM-1').comment_count, 1);
  assert.equal(ticketRow(E, 'n7b', 'CROM-1').comment_count, 2);
  const { lease } = await begin(E, 'n7a');
  assert.equal((await step(E, 'n7b', 'apply', { lease, ticket: tk('CROM-1'), comments: [] })).status, 409, 'a lease opens its own project');
});

// A write row as the board route records it.
function pend(E, project, id, status = 'pending', created = at(0)) {
  const tkt = rows(E, 'SELECT id, source, external_id FROM hosted_board_tickets WHERE project=? LIMIT 1', project)[0];
  E.db.prepare(`INSERT INTO hosted_board_tracker_writes (id, project, ticket_id, source, external_id, verb, payload, actor_id, actor_name, status, created_at)
    VALUES (?,?,?,?,?,'comment','{"body":"hello"}','operator','Operator',?,?)`).run(id, project, tkt.id, tkt.source, tkt.external_id, status, created);
}

test('N8 a write is claimed once and each state change is a compare and set', async (t) => {
  const E = await fresh(t); if (!E) return;
  await tick(E, 'n8', [[tk('CROM-1'), []]]);
  pend(E, 'n8', 'late', 'pending', at(-10)); pend(E, 'n8', 'early', 'sent', at(-20)); pend(E, 'n8', 'over', 'done', at(-30));
  const { lease, writes } = await begin(E, 'n8');
  assert.deepEqual(writes.map((w) => [w.id, w.status]), [['early', 'sent'], ['late', 'pending']], 'open, oldest first');
  assert.deepEqual(writes[1], { id: 'late', ticketId: ticketRow(E, 'n8', 'CROM-1').id, externalId: 'CROM-1', verb: 'comment',
    payload: { body: 'hello' }, actorName: 'Operator', status: 'pending' });
  const go = async (id, to, error) => {
    const r = await step(E, 'n8', 'write', { lease, id, to, error });
    return r.status === 200 ? 200 : [r.status, r.body.error, r.body.status];
  };
  const state = (id) => rows(E, 'SELECT status, error, claimed_at, finished_at FROM hosted_board_tracker_writes WHERE id=?', id)[0];
  assert.deepEqual(await go('late', 'sent'), [409, 'state', 'pending'], 'no result without a claim');
  assert.deepEqual(await go('late', 'done'), [409, 'state', 'pending']);
  assert.deepEqual(await go('late', 'failed', 'x'), [409, 'state', 'pending']);
  assert.equal(await go('late', 'sending'), 200);
  assert.ok(state('late').claimed_at);
  assert.deepEqual(await go('late', 'sending'), [409, 'state', 'sending'], 'a second claim is refused');
  assert.equal(await go('late', 'sent'), 200);
  assert.deepEqual(await go('late', 'sending'), [409, 'state', 'sent'], 'no way back');
  assert.equal(state('late').finished_at, null);
  assert.equal(await go('late', 'done'), 200);
  assert.ok(state('late').finished_at);
  for (const [to, error] of [['sending'], ['sent'], ['done'], ['failed', 'x']]) {
    assert.deepEqual(await go('late', to, error), [409, 'state', 'done']);
  }
  pend(E, 'n8', 'bad', 'sending');
  assert.equal(await go('bad', 'failed', 'no such transition'), 200);
  assert.equal(state('bad').error, 'no such transition');
  assert.ok(state('bad').finished_at);
  setting(E, 'hosted_board.tracker_error_max_chars', '5');
  pend(E, 'n8', 'long', 'sending');
  assert.equal(await go('long', 'failed', '123456789'), 200);
  assert.equal(state('long').error, '12345');
  assert.deepEqual(await go('absent', 'sending'), [409, 'state', null]);
  await tick(E, 'n8b', [[tk('CROM-1'), []]]);
  pend(E, 'n8b', 'other');
  assert.deepEqual(await go('other', 'sending'), [409, 'state', null], "another project's write");
  assert.equal(state('other').status, 'pending');
});

test('N8 apply and write extend the lease', async (t) => {
  const E = await fresh(t); if (!E) return;
  await tick(E, 'n8l', [[tk('CROM-1'), []]]);
  pend(E, 'n8l', 'w');
  const { lease } = await begin(E, 'n8l');
  for (const [name, body] of [['apply', { ticket: tk('CROM-1'), comments: [] }], ['write', { id: 'w', to: 'sending' }]]) {
    E.db.prepare("UPDATE hosted_board_boards SET mirror_lease_until=? WHERE project='n8l'").run(at(120));
    assert.equal((await step(E, 'n8l', name, { lease, ...body })).status, 200);
    assert.ok(board(E, 'n8l').mirror_lease_until >= at(299), name);
  }
});

test('N9 end frees the lease and stores the result of the tick', async (t) => {
  const E = await fresh(t); if (!E) return;
  on(E, 'n9');
  const run = async (body) => {
    const { lease, watermark } = await begin(E, 'n9');
    const r = await step(E, 'n9', 'end', { lease, ...body });
    assert.equal(r.status, 200, r.text);
    assert.equal(board(E, 'n9').mirror_lease_id, null);
    assert.equal(board(E, 'n9').mirror_lease_until, null);
    return { ...r.body, watermark };
  };
  assert.deepEqual(await run({ ok: false, error: 'jira answered 503' }), { open: 0, failCount: 1, watermark: null });
  assert.equal(board(E, 'n9').mirror_error, 'jira answered 503');
  assert.equal(board(E, 'n9').mirror_ok_at, null);
  assert.equal((await run({ ok: false, error: 'again', watermark: null })).failCount, 2);
  assert.equal((await run({ ok: true, watermark: '2026-01-02T03:04:05Z' })).failCount, 0);
  assert.equal(board(E, 'n9').mirror_error, null);
  const okAt = board(E, 'n9').mirror_ok_at;
  assert.ok(okAt);
  assert.equal((await run({ ok: false, error: 'late' })).watermark, '2026-01-02T03:04:05Z');
  assert.equal(board(E, 'n9').mirror_watermark, '2026-01-02T03:04:05Z', 'a tick with no watermark keeps the old one');
  assert.equal(board(E, 'n9').mirror_ok_at, okAt, 'a failed tick keeps the time of the last good one');
  const b = await begin(E, 'n9');
  assert.equal(b.failCount, 1, 'begin names the failed ticks in a row, so the lane can close its alert');
  await apply(E, 'n9', b.lease, tk('CROM-1'));
  pend(E, 'n9', 'a'); pend(E, 'n9', 'b', 'sent'); pend(E, 'n9', 'c', 'failed');
  assert.equal((await step(E, 'n9', 'end', { lease: b.lease, ok: true })).body.open, 2);
});
