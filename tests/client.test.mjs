import test from 'node:test';
import assert from 'node:assert/strict';
import { requestJson, ApiError } from '../js/api.js';
import { friendlyError, formatAge, formatDate } from '../js/format.js';
import { createRequestTracker } from '../js/guard.js';
import { createMailCache } from '../js/mail-cache.js';
import { createUnreadCounts } from '../js/unread-counts.js';
import { createLocalMailRead } from '../js/local-mail-read.js';
import { createStore, normalizeTasks, STARTER_TASKS, DEFAULT_LOCATION, STORAGE_KEYS } from '../js/store.js';
import { arrangeNewsForDisplay, mergeBriefing, articlesForTopic, NEWS_FEEDS, createBriefingSnapshotLoader, selectBriefing } from '../js/news.js';
import { jordanToday, monthDays, upcomingEventsForMonth, calendarEventsForMonth } from '../js/events.js';
import { perigonCategory, groupPerigonLeads, perigonTitle, createPerigonDiscards, createPerigonCalendar } from '../js/perigon.js';

const memoryStorage = () => {
  const map = new Map();
  return {
    getItem: key => (map.has(key) ? map.get(key) : null),
    setItem: (key, value) => map.set(key, String(value)),
    removeItem: key => map.delete(key)
  };
};
const reply = (status, body) => async () => ({ ok: status < 400, status, json: async () => body });

test('Perigon entries use post context for titles and categories', () => {
  assert.equal(perigonCategory({ context: 'Join our pottery workshop in Amman' }), 'Workshops and classes');
  assert.equal(perigonCategory({ context: 'مهرجان عمان' }), 'Festivals');
  assert.equal(perigonCategory({ kind: 'Possible concert' }), 'Music and concerts');
  assert.equal(perigonTitle({ context: 'Join our pottery workshop in Amman' }), 'Join our pottery workshop in Amman');
  assert.equal(perigonTitle({ kind: 'Possible concert' }), 'concert');
  assert.equal(perigonTitle({ context: 'x'.repeat(120) }), `${'x'.repeat(97)}...`);
});

test('Perigon categories keep their order when the first entry is discarded', () => {
  const entries = [
    { url: 'concert-1', lead: { context: 'Concert' } },
    { url: 'workshop', lead: { context: 'Workshop' } },
    { url: 'concert-2', lead: { context: 'Concert' } },
    { url: 'other', lead: { context: 'Event' } }
  ];
  const before = [...groupPerigonLeads(entries).keys()];
  const after = [...groupPerigonLeads(entries.filter(entry => entry.url !== 'concert-1')).keys()];
  assert.deepEqual(before, ['Music and concerts', 'Workshops and classes', 'Other events']);
  assert.deepEqual(after, before);
});

test('discarded Perigon entries persist independently by URL', () => {
  const storage = memoryStorage();
  const first = createPerigonDiscards(storage);
  first.add('https://www.instagram.com/reel/one/');
  first.add('https://www.instagram.com/reel/one/');
  assert.deepEqual(createPerigonDiscards(storage).list(), ['https://www.instagram.com/reel/one/']);
  const failing = createPerigonDiscards({ getItem: () => null, setItem: () => { throw new Error('storage full'); } });
  assert.throws(() => failing.add('https://www.instagram.com/reel/two/'), /storage full/);
});

test('Perigon calendar entries persist, support multiple dates and can be removed', () => {
  const storage = memoryStorage();
  const calendar = createPerigonCalendar(storage);
  const url = 'https://www.instagram.com/reel/one/';
  calendar.add(url, 'Workshop', '2027-01-10');
  calendar.add(url, 'Workshop', '2027-01-10');
  calendar.add(url, 'Workshop', '2027-01-11');
  assert.equal(createPerigonCalendar(storage).list().length, 2);
  assert.throws(() => calendar.add(url, 'Workshop', '2027-02-29'), /valid date/);
  calendar.remove(url, '2027-01-10');
  assert.deepEqual(calendar.list(), [{ url, title: 'Workshop', date: '2027-01-11' }]);
  const failing = createPerigonCalendar({ getItem: () => null, setItem: () => { throw new Error('storage full'); } });
  assert.throws(() => failing.add(url, 'Workshop', '2027-01-11'), /storage full/);
});

test('calendar includes saved Perigon entries for the chosen month even when sources are empty', () => {
  const saved = [
    { url: 'https://www.instagram.com/reel/one/', title: 'Past workshop', date: '2027-01-01' },
    { url: 'https://www.instagram.com/reel/two/', title: 'Later', date: '2027-02-01' }
  ];
  const events = calendarEventsForMonth([], saved, 2027, 0, '2027-01-10');
  assert.equal(events.length, 1);
  assert.equal(events[0].startDate, '2027-01-01');
  assert.equal(events[0].perigonCalendar, true);
  assert.match(events[0].source, /Date chosen by you/);
});

test('Jordan event calendar uses local dates and handles leap years', () => {
  assert.equal(jordanToday(new Date('2026-12-31T22:30:00Z')), '2027-01-01');
  const february = monthDays(2028, 1);
  assert.equal(february.leading, 2);
  assert.equal(february.days.length, 29);
  assert.equal(february.days.at(-1), '2028-02-29');
});

test('month results include ongoing ranges but exclude expired and other months', () => {
  const events = [
    { title: 'Future', startDate: '2027-01-04', endDate: '2027-01-04' },
    { title: 'Ongoing', startDate: '2026-12-28', endDate: '2027-01-06' },
    { title: 'Past', startDate: '2027-01-01', endDate: '2027-01-02' },
    { title: 'Later', startDate: '2027-02-01', endDate: '2027-02-01' }
  ];
  assert.deepEqual(upcomingEventsForMonth(events, 2027, 0, '2027-01-03').map(event => event.title), ['Future', 'Ongoing']);
});

test('only successfully loaded images can occupy featured news positions', () => {
  const entries = [false, true, false, true, true, true].map(imageLoaded => ({ imageLoaded }));
  assert.deepEqual(arrangeNewsForDisplay(entries), {
    featured: [entries[1], entries[3], entries[4]],
    remaining: [entries[0], entries[2], entries[5]]
  });
  entries[3].imageLoaded = false;
  assert.deepEqual(arrangeNewsForDisplay(entries).featured, [entries[1], entries[4], entries[5]]);
  entries[4].imageLoaded = false;
  entries[5].imageLoaded = false;
  assert.deepEqual(arrangeNewsForDisplay(entries), {
    featured: [entries[1]],
    remaining: [entries[0], entries[2], entries[3], entries[4], entries[5]]
  });
  entries[1].imageLoaded = false;
  assert.deepEqual(arrangeNewsForDisplay(entries), { featured: [], remaining: entries });
});

test('personal brief balances topics, deduplicates and fills gaps', () => {
  const a = { url: 'https://example.test/a' };
  const b = { url: 'https://example.test/b' };
  const c = { url: 'https://example.test/c' };
  const d = { url: 'https://example.test/d' };
  assert.deepEqual(mergeBriefing([[a, c], [a, d], [], [b]], 3), [a, d, b]);
  assert.deepEqual(mergeBriefing([[], [a, b]], 9), [a, b]);
});

test('brief favors less represented sources without losing topic balance', () => {
  const article = (url, source) => ({ url, source });
  const groups = [
    [article('a', 'France 24'), article('b', 'Al Jazeera')],
    [article('c', 'France 24'), article('d', 'NPR')],
    [article('e', 'France 24'), article('f', 'RT')]
  ];
  assert.deepEqual(mergeBriefing(groups, 3).map(item => item.source), ['France 24', 'NPR', 'RT']);
  assert.deepEqual(mergeBriefing([groups[0]], 2).map(item => item.source), ['France 24', 'Al Jazeera']);
});

test('topic filters include relevant headlines and reject unrelated ones', () => {
  const feed = NEWS_FEEDS.find(item => item.id === 'aljazeera');
  const articles = [{ title: 'Iran talks', summary: '' }, { title: 'A sporting event', summary: '' }];
  assert.deepEqual(articlesForTopic(feed, articles, 'iran'), [articles[0]]);
  assert.deepEqual(articlesForTopic(feed, articles, 'world'), articles);
  assert.deepEqual(articlesForTopic(feed, articles, 'explore'), []);
});

test('topic tabs exclude For you headlines before filling the result limit', () => {
  const selected = { title: 'Iran headline', url: 'https://example.test/story?utm_source=feed' };
  const other = Array.from({ length: 16 }, (_, i) => ({ title: `Other ${i}`, url: `https://example.test/${i}` }));
  const sameUrl = { title: 'Different title', url: 'https://example.test/story#section' };
  const sameTitle = { title: '  IRAN   headline ', url: 'https://another.test/story' };
  const feed = { id: 'test', label: 'Test', topics: { iran: null } };
  const snapshot = { feeds: [feed], results: [{ status: 'fulfilled', value: { articles: [selected, sameUrl, sameTitle, ...other] } }], forYou: [selected] };
  const result = selectBriefing(snapshot, 'iran');
  assert.deepEqual(result.articles, other.slice(0, 15));
  assert.deepEqual(selectBriefing(snapshot, 'for-you').articles, [selected]);
});

test('both views share a snapshot and failed refresh preserves the selection', async () => {
  const feeds = [{ id: 'one', label: 'One', topics: { world: null } }];
  let calls = 0;
  let fail = false;
  const loader = createBriefingSnapshotLoader(async () => {
    calls++;
    if (fail) throw new Error('offline');
    return { articles: [{ title: `Story ${calls}`, url: `https://example.test/${calls}` }] };
  }, feeds);
  const first = loader.get();
  assert.equal(loader.get(), first);
  const snapshot = await first;
  assert.deepEqual(selectBriefing(snapshot, 'world').articles, []);
  assert.equal(calls, 1);
  fail = true;
  await assert.rejects(loader.refresh(), /offline/);
  assert.equal(await loader.get(), snapshot);
  fail = false;
  const updated = await loader.refresh();
  assert.notEqual(updated, snapshot);
  assert.equal(selectBriefing(updated, 'for-you').articles[0].title, 'Story 3');
});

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

test('requestJson passes cancellation to fetch', async () => {
  const controller = new AbortController();
  let signal;
  await requestJson('/x', { signal: controller.signal, fetchImpl: async (path, options) => {
    signal = options.signal;
    return { ok: true, status: 200, json: async () => ({}) };
  } });
  assert.equal(signal, controller.signal);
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
  assert.deepEqual(await cache.get('google2'), ['google2', 10]);
  await cache.get('google');
  assert.equal(calls, 2);
  assert.equal(cache.fetchedAt('google'), 42);
  await cache.get('google', { limit: 30 });
  assert.equal(calls, 3);
  await cache.get('google', { force: true });
  assert.equal(calls, 4);
  fail = true;
  await assert.rejects(cache.get('microsoft'));
  await Promise.resolve();
  assert.equal(cache.has('microsoft'), false);
  cache.clear('google');
  assert.equal(cache.has('google'), false);
  assert.equal(cache.has('google2'), true);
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
  marks.markAll('google2', ['other']);
  marks.markAll('google', ['2', '3']);
  assert.deepEqual([...createLocalMailRead(storage).ids('google')], ['1', '2', '3']);
  assert.equal(marks.ids('google').has('new'), false);
  marks.clear('google');
  assert.equal(marks.ids('google').size, 0);
  assert.deepEqual([...marks.ids('microsoft')], ['1']);
  assert.deepEqual([...marks.ids('google2')], ['other']);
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
