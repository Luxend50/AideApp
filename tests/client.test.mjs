import test from 'node:test';
import assert from 'node:assert/strict';
import { requestJson, ApiError } from '../js/api.js';
import { friendlyError, formatAge, formatDate } from '../js/format.js';
import { createRequestTracker } from '../js/guard.js';
import { createMailCache } from '../js/mail-cache.js';
import { createUnreadCounts } from '../js/unread-counts.js';
import { createLocalMailRead } from '../js/local-mail-read.js';
import { createStore, normalizeTasks, STARTER_TASKS, DEFAULT_LOCATION, STORAGE_KEYS } from '../js/store.js';

const memoryStorage = () => {
  const map = new Map();
  return {
    getItem: key => (map.has(key) ? map.get(key) : null),
    setItem: (key, value) => map.set(key, String(value)),
    removeItem: key => map.delete(key)
  };
};
const reply = (status, body) => async () => ({ ok: status < 400, status, json: async () => body });

test('requestJson returns data and maps failures to ApiError with status', async () => {
  assert.deepEqual(await requestJson('/x', { fetchImpl: reply(200, { a: 1 }) }), { a: 1 });
  await assert.rejects(requestJson('/x', { fetchImpl: reply(429, { error: 'slow' }) }), e => e instanceof ApiError && e.status === 429 && e.message === 'slow');
  await assert.rejects(requestJson('/x', { fetchImpl: async () => { throw new TypeError('offline'); } }), e => e.status === 0);
  await assert.rejects(requestJson('/x', { fetchImpl: async () => ({ ok: true, status: 200, json: async () => { throw new Error('bad'); } }) }), e => /unreadable/.test(e.message));
});

test('requestJson sends JSON bodies', async () => {
  let seen;
  await requestJson('/x', { method: 'POST', body: { a: 1 }, fetchImpl: async (path, options) => { seen = options; return { ok: true, status: 200, json: async () => ({}) }; } });
  assert.equal(seen.method, 'POST');
  assert.equal(seen.body, '{"a":1}');
  assert.equal(seen.headers['Content-Type'], 'application/json');
});

test('friendlyError gives a next step per status', () => {
  assert.match(friendlyError({ status: 0, message: 'x' }, 'Weather').message, /not reachable/);
  assert.equal(friendlyError({ status: 401, message: 'Connect this mailbox in Settings first.' }).settings, true);
  assert.match(friendlyError({ status: 429, message: 'x' }).message, /Wait a minute/);
  assert.match(friendlyError({ status: 502, message: 'boom' }).message, /boom/);
});

test('formatAge and formatDate', () => {
  assert.equal(formatAge(1000, 1000 + 10000), 'just now');
  assert.equal(formatAge(0, 5 * 60000), '5 min ago');
  assert.equal(formatAge(0, 2 * 3600000), '2 hr ago');
  assert.equal(formatDate('not a date'), 'not a date');
  assert.equal(formatDate(''), '');
  assert.notEqual(formatDate('20240102T030405Z', 'en-US'), '20240102T030405Z');
});

test('request tracker only treats the latest request as current', () => {
  const start = createRequestTracker();
  const key = {};
  const first = start(key);
  const second = start(key);
  assert.equal(first(), false);
  assert.equal(second(), true);
});

test('mail cache fetches once, honours force and limit, and drops failures', async () => {
  let calls = 0;
  let fail = false;
  const cache = createMailCache(async (provider, limit) => {
    calls += 1;
    if (fail) throw new Error('down');
    return [provider, limit];
  }, () => 42);
  assert.deepEqual(await cache.get('google'), ['google', 10]);
  await cache.get('google');
  assert.equal(calls, 1);
  assert.equal(cache.fetchedAt('google'), 42);
  await cache.get('google', { limit: 30 });
  assert.equal(calls, 2);
  await cache.get('google', { force: true });
  assert.equal(calls, 3);
  fail = true;
  await assert.rejects(cache.get('microsoft'));
  await Promise.resolve();
  assert.equal(cache.has('microsoft'), false);
  cache.clear('google');
  assert.equal(cache.has('google'), false);
});

test('unread badge sums connected inboxes and ignores obsolete requests', () => {
  const counts = createUnreadCounts();
  const providers = ['google', 'microsoft'];
  assert.deepEqual(counts.summary([]), { status: 'empty' });
  const old = counts.start('google');
  const current = counts.start('google');
  old(100);
  assert.deepEqual(counts.summary(providers), { status: 'pending' });
  current(3);
  const outlook = counts.start('microsoft');
  outlook(5);
  assert.deepEqual(counts.summary(providers), { status: 'ready', count: 8 });
  counts.start('google')(null);
  assert.deepEqual(counts.summary(providers), { status: 'error' });
  const pending = counts.start('microsoft');
  counts.clear('microsoft');
  pending(10);
  assert.deepEqual(counts.summary(['microsoft']), { status: 'pending' });
});

test('local read marks persist per mailbox and do not mark new messages', () => {
  const storage = memoryStorage();
  const marks = createLocalMailRead(storage);
  marks.markAll('google', ['1', '2']);
  marks.markAll('microsoft', ['1']);
  marks.markAll('google', ['2', '3']);
  assert.deepEqual([...createLocalMailRead(storage).ids('google')], ['1', '2', '3']);
  assert.equal(marks.ids('google').has('new'), false);
  marks.clear('google');
  assert.equal(marks.ids('google').size, 0);
  assert.deepEqual([...marks.ids('microsoft')], ['1']);
  assert.throws(() => createLocalMailRead({getItem: () => null, setItem: () => { throw Error('full'); }}).markAll('google', ['x']), /full/);
});

test('legacy task arrays migrate and tasks can be added, edited, toggled and removed', () => {
  assert.deepEqual(normalizeTasks(['review']).map(t => t.done), [true, false, false]);
  const storage = memoryStorage();
  let n = 0;
  const store = createStore(storage, () => `id${++n}`);
  assert.equal(store.getTasks().length, STARTER_TASKS.length);
  store.addTask('  Read chapter 4  ');
  store.addTask('   ');
  assert.equal(store.getTasks().length, 4);
  store.updateTask('id1', 'Read chapter 5');
  store.toggleTask('id1', true);
  assert.deepEqual(store.getTasks().find(t => t.id === 'id1'), { id: 'id1', label: 'Read chapter 5', done: true });
  store.removeTask('review');
  assert.equal(store.getTasks().some(t => t.id === 'review'), false);
});

test('location falls back to Amman when stored data is invalid', () => {
  const storage = memoryStorage();
  const store = createStore(storage);
  assert.deepEqual(store.getLocation(), DEFAULT_LOCATION);
  store.setLocation({ name: 'London', region: 'England', latitude: 51.5, longitude: -0.12 });
  assert.equal(store.getLocation().name, 'London');
  store.setLocation({ name: 'Bad', latitude: 999, longitude: 0 });
  assert.deepEqual(store.getLocation(), DEFAULT_LOCATION);
});

test('export then import round-trips, and bad files are rejected without writing', () => {
  const source = memoryStorage();
  const a = createStore(source, () => 'x1');
  a.addTask('Plan week');
  source.setItem(STORAGE_KEYS.notes, 'my notes');
  const exported = JSON.parse(JSON.stringify(a.exportData(new Date('2024-01-01T00:00:00Z'))));
  const target = memoryStorage();
  const b = createStore(target);
  b.importData(exported);
  assert.equal(b.getText(STORAGE_KEYS.notes), 'my notes');
  assert.equal(b.getTasks().some(t => t.label === 'Plan week'), true);
  const untouched = memoryStorage();
  assert.throws(() => createStore(untouched).importData({ app: 'other' }), /not a Daybook export/);
  assert.equal(untouched.getItem(STORAGE_KEYS.tasks), null);
  b.clearAll();
  assert.equal(b.getText(STORAGE_KEYS.notes), '');
});
