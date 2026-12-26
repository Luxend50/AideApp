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
import { jordanToday, monthDays, upcomingEventsForMonth, calendarEventsForMonth, loadEventSources } from '../js/events.js';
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

test('event sources load concurrently and show results before slower sources finish', async () => {
  const pending = new Map();
  const updates = [];
  const loading = loadEventSources(source => new Promise((resolve, reject) => {
    pending.set(source, { resolve, reject });
  }), update => updates.push(update), ['Preferred', 'Fast', 'Unavailable']);
  assert.equal(pending.size, 3);
  const fast = { title: 'Piano recital', startDate: '2027-01-10', endDate: '2027-01-10', url: 'https://fast.test/piano', source: 'Fast' };
  pending.get('Fast').resolve({ events: [fast], unavailable: [] });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(updates.at(-1).completed, 1);
  assert.deepEqual(updates.at(-1).events, [fast]);
  pending.get('Unavailable').reject(new Error('offline'));
  const preferred = { ...fast, url: 'https://preferred.test/piano', source: 'Preferred' };
  pending.get('Preferred').resolve({ events: [preferred], unavailable: ['some details'] });
  const result = await loading;
  assert.deepEqual(result.events, [preferred]);
  assert.deepEqual(result.unavailable, ['some details', 'Unavailable']);
  assert.equal(result.successful, 2);
  assert.equal(result.completed, 3);
});

test('invalid or failed event sources are reported without losing other results', async () => {
  const result = await loadEventSources(async source => {
    if (source === 'Invalid') return { events: [null], unavailable: [] };
    if (source === 'Failed') throw new Error('offline');
    return { events: [], unavailable: [] };
  }, () => {}, ['Invalid', 'Failed', 'Empty']);
  assert.deepEqual(result.unavailable, ['Invalid', 'Failed']);
  assert.equal(result.successful, 1);
  assert.deepEqual(result.events, []);
});

test('refresh keeps prior source events until their replacement arrives or fails', async () => {
  const pending = new Map();
  const oldEvent = { title: 'Saved event', url: 'https://example.test/1', startDate: '2027-01-10', endDate: '2027-01-10' };
  const previous = new Map([['Slow', { events: [oldEvent], unavailable: [] }]]);
  const updates = [];
  const loading = loadEventSources(source => new Promise((resolve, reject) => {
    pending.set(source, { resolve, reject });
  }), update => updates.push(update), ['Fast', 'Slow'], previous);
  pending.get('Fast').resolve({ events: [], unavailable: [] });
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(updates.at(-1).events, [oldEvent]);
  pending.get('Slow').reject(new Error('offline'));
  const result = await loading;
  assert.deepEqual(result.events, [oldEvent]);
  assert.deepEqual(result.unavailable, ['Slow']);
  assert.equal(result.sourceResults.get('Slow'), previous.get('Slow'));
});

test('only successfully loaded images can occupy featured news positions', () => {
  const entries = [false, true, false, true, true, true].map(imageLoaded => ({ imageLoaded }));
  assert.deepEqual(arrangeNewsForDisplay(entries), {
    featured: [entries[1], entries[3], entries[4]],
    remaining: [entries[5], entries[0], entries[2]]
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

test('more stories place loaded images first while preserving order within each group', () => {
  const entries = [true, false, true, true, false, true, true, false].map(imageLoaded => ({ imageLoaded }));
  assert.deepEqual(arrangeNewsForDisplay(entries), {
    featured: [entries[0], entries[2], entries[3]],
    remaining: [entries[5], entries[6], entries[1], entries[4], entries[7]]
  });
  entries[5].imageLoaded = false;
  assert.deepEqual(arrangeNewsForDisplay(entries).remaining, [entries[6], entries[1], entries[4], entries[5], entries[7]]);
});

const FRESH = new Date(Date.now() - 3600e3).toISOString();

test('personal brief balances topics, deduplicates and fills gaps', () => {
  const a = { url: 'https://example.test/a', published: FRESH };
  const b = { url: 'https://example.test/b', published: FRESH };
  const c = { url: 'https://example.test/c', published: FRESH };
  const d = { url: 'https://example.test/d', published: FRESH };
  assert.deepEqual(mergeBriefing([[a, c], [a, d], [], [b]], 3), [a, d, b]);
  assert.deepEqual(mergeBriefing([[], [a, b]], 9), [a, b]);
});

test('brief favors less represented sources without losing topic balance', () => {
  const article = (url, source) => ({ url, source, published: FRESH });
  const groups = [
    [article('a', 'France 24'), article('b', 'Al Jazeera')],
    [article('c', 'France 24'), article('d', 'NPR')],
    [article('e', 'France 24'), article('f', 'RT')]
  ];
  assert.deepEqual(mergeBriefing(groups, 3).map(item => item.source), ['France 24', 'NPR', 'RT']);
  assert.deepEqual(mergeBriefing([groups[0]], 2).map(item => item.source), ['France 24', 'Al Jazeera']);
});

test('brief only includes stories from the last 24 hours', () => {
  const now = Date.parse('2026-12-24T12:00:00Z');
  const article = (id, published, source = 'A') => ({ title: `Story ${id}`, url: `https://example.test/${id}`, published, source });
  const older = article('older', '2026-12-23T11:59:59Z');
  const unknown = article('unknown', '');
  const future = article('future', '2026-12-24T13:00:01Z');
  const recent = article('recent', '2026-12-24T10:00:00Z');
  const boundary = article('boundary', '2026-12-23T12:00:00Z', 'B');
  assert.deepEqual(mergeBriefing([[older, unknown, future], [recent, boundary]], 2, [], now), [recent, boundary]);
  assert.deepEqual(mergeBriefing([[older, unknown, future], [recent, boundary]], 5, [], now), [recent, boundary]);
});

test('a recent duplicate takes precedence over an older copy', () => {
  const now = Date.parse('2026-12-24T12:00:00Z');
  const older = { title: 'Jordan signs renewable energy agreement with France', url: 'https://a.test/1', published: '2026-12-20T12:00:00Z' };
  const recent = { title: 'France and Jordan sign renewable energy agreement', url: 'https://b.test/1', published: '2026-12-24T10:00:00Z' };
  assert.deepEqual(mergeBriefing([[older], [recent]], 9, [], now), [recent]);
});

test('brief removes close headlines across sources but keeps distinct related stories', () => {
  const first = { title: 'Jordan signs renewable energy agreement with France', url: 'https://a.test/1', published: FRESH, source: 'A' };
  const duplicate = { title: 'France and Jordan sign renewable energy agreement', url: 'https://b.test/1', published: FRESH, source: 'B' };
  const distinct = { title: 'Jordan signs trade agreement with France', url: 'https://b.test/2', published: FRESH, source: 'B' };
  const exact = { title: '  JORDAN signs renewable energy agreement with France ', url: 'https://c.test/1', published: FRESH, source: 'C' };
  assert.deepEqual(mergeBriefing([[first, duplicate, distinct, exact]], 3), [first, distinct]);
});

test('brief filters differently worded reports of the same meeting', () => {
  const bbc = {
    title: 'No immediate plan for further military action in Iran, says Trump after Eisenkot meeting',
    url: 'https://bbc.test/1', published: FRESH, source: 'BBC News'
  };
  const france = {
    title: "Trump has 'no immediate plan' for new strikes on Iran after meeting Eisenkot",
    url: 'https://france.test/1', published: FRESH, source: 'France 24'
  };
  assert.deepEqual(mergeBriefing([[bbc], [france]]), [bbc]);
  assert.deepEqual(mergeBriefing([[france], [bbc]]), [france]);
  assert.deepEqual(mergeBriefing([[france]], 15, [bbc]), []);
});

test('similar headlines about different named places remain separate', () => {
  const iran = { title: "Trump has 'no immediate plan' for new strikes on Iran after meeting Eisenkot", url: 'https://a.test/1', published: FRESH };
  const gaza = { title: "Trump has 'no immediate plan' for new strikes on Gaza after meeting Eisenkot", url: 'https://b.test/1', published: FRESH };
  assert.deepEqual(mergeBriefing([[iran, gaza]]), [iran, gaza]);
});

test('similarity keeps headlines with different numbers or opposing claims', () => {
  const article = (title, id) => ({ title, url: `https://example.test/${id}`, published: FRESH });
  const headlines = [
    article('Jordan signs 2026 renewable energy agreement with France', 1),
    article('Jordan signs 2027 renewable energy agreement with France', 2),
    article('Jordan approves new water agreement with Syria', 3),
    article('Jordan rejects new water agreement with Syria', 4)
  ];
  assert.deepEqual(mergeBriefing([headlines]), headlines);
});

test('similarity handles Arabic headlines without hiding short unrelated headlines', () => {
  const first = { title: 'الأردن يوقع اتفاقية تعاون في الطاقة مع فرنسا', url: 'https://a.test/1', published: FRESH };
  const duplicate = { title: 'فرنسا: الأردن يوقع اتفاقية تعاون الطاقة', url: 'https://b.test/1', published: FRESH };
  const short = { title: 'الأردن وفرنسا', url: 'https://c.test/1', published: FRESH };
  assert.deepEqual(mergeBriefing([[first, duplicate, short]]), [first, short]);
});

test('topic filters include relevant headlines and reject unrelated ones', () => {
  const feed = NEWS_FEEDS.find(item => item.id === 'aljazeera');
  const articles = [{ title: 'Iran talks', summary: '' }, { title: 'A sporting event', summary: '' }];
  assert.deepEqual(articlesForTopic(feed, articles, 'iran'), [articles[0]]);
  assert.deepEqual(articlesForTopic(feed, articles, 'world'), articles);
  assert.deepEqual(articlesForTopic(feed, articles, 'explore'), []);
});

test('Roya Jordan headlines are available in the Jordan topic', () => {
  const feed = NEWS_FEEDS.find(item => item.id === 'roya-jordan');
  const articles = [{ title: 'Jordan update', url: 'https://en.royanews.tv/news/123', published: FRESH }];
  assert.deepEqual(articlesForTopic(feed, articles, 'jordan'), articles);
  assert.deepEqual(articlesForTopic(feed, articles, 'world'), []);
});

test('new news sources are available in the intended topics', () => {
  for (const id of ['jordan-times', 'al-ghad', '7iber', 'petra', 'al-mamlaka', 'al-rai', 'ad-dustour', 'khaberni', 'jordan-zad', 'ammon-news', 'al-wakaai', 'nabaa-jordan', 'saraya-news']) {
    const feed = NEWS_FEEDS.find(item => item.id === id);
    assert.equal(articlesForTopic(feed, [{ title: 'Local story' }], 'jordan').length, 1, id);
    assert.equal(articlesForTopic(feed, [{ title: 'Local story' }], 'world').length, 0, id);
  }
  for (const id of ['bbc-world', 'reuters', 'ft-world']) {
    const feed = NEWS_FEEDS.find(item => item.id === id);
    assert.equal(articlesForTopic(feed, [{ title: 'Jordan update' }], 'jordan').length, 1, id);
    assert.equal(articlesForTopic(feed, [{ title: 'Unrelated story' }], 'jordan').length, 0, id);
  }
  for (const id of ['tehran-times', 'irna', 'mehr']) {
    const feed = NEWS_FEEDS.find(item => item.id === id);
    assert.equal(articlesForTopic(feed, [{ title: 'Domestic story' }], 'iran').length, 1, id);
    assert.equal(articlesForTopic(feed, [{ title: 'Domestic story' }], 'world').length, 0, id);
  }
  for (const id of ['bbc-business', 'ft-business']) {
    assert.equal(articlesForTopic(NEWS_FEEDS.find(item => item.id === id), [{ title: 'Markets' }], 'explore').length, 1, id);
  }
});

test('topic tabs exclude For you headlines before filling the result limit', () => {
  const selected = { title: 'Iran headline', url: 'https://example.test/story?utm_source=feed', published: FRESH };
  const other = Array.from({ length: 16 }, (_, i) => ({ title: `Other ${i}`, url: `https://example.test/${i}`, published: FRESH }));
  const sameUrl = { title: 'Different title', url: 'https://example.test/story#section', published: FRESH };
  const sameTitle = { title: '  IRAN   headline ', url: 'https://another.test/story', published: FRESH };
  const feed = { id: 'test', label: 'Test', topics: { iran: null } };
  const snapshot = { feeds: [feed], results: [{ status: 'fulfilled', value: { articles: [selected, sameUrl, sameTitle, ...other] } }], forYou: [selected] };
  const result = selectBriefing(snapshot, 'iran');
  assert.deepEqual(result.articles, other.slice(0, 15));
  assert.deepEqual(selectBriefing(snapshot, 'for-you').articles, [selected]);
});

test('topic tabs filter similar For you stories before filling the limit', () => {
  const selected = { title: 'Jordan signs renewable energy agreement with France', url: 'https://a.test/1', published: FRESH };
  const duplicate = { title: 'France and Jordan sign renewable energy agreement', url: 'https://b.test/1', published: FRESH };
  const others = Array.from({ length: 16 }, (_, i) => ({ title: `Other ${i}`, url: `https://example.test/${i}`, published: FRESH }));
  const feed = { id: 'test', label: 'Test', topics: { jordan: null } };
  const snapshot = { feeds: [feed], results: [{ status: 'fulfilled', value: { articles: [duplicate, ...others] } }], forYou: [selected] };
  assert.deepEqual(selectBriefing(snapshot, 'jordan').articles, others.slice(0, 15));
});

test('topic tabs share a deterministic deduplicated selection across all categories', () => {
  const shared = { title: 'Iran signs renewable energy agreement with France', url: 'https://a.test/shared?utm_source=feed', published: FRESH };
  const sameUrl = { title: 'A different headline', url: 'https://a.test/shared#section', published: FRESH };
  const similar = { title: 'France and Iran sign renewable energy agreement', url: 'https://b.test/similar', published: FRESH };
  const unique = { title: 'Another regional update', url: 'https://b.test/unique', published: FRESH };
  const feed = { id: 'test', label: 'Test', topics: { iran: null, 'middle-east': null, world: null } };
  const snapshot = { feeds: [feed], results: [{ status: 'fulfilled', value: { articles: [shared, sameUrl, similar, unique] } }], forYou: [] };
  assert.deepEqual(selectBriefing(snapshot, 'world').articles, []);
  assert.deepEqual(selectBriefing(snapshot, 'iran').articles, [shared, unique]);
  assert.deepEqual(selectBriefing(snapshot, 'middle-east').articles, []);
  assert.deepEqual(selectBriefing(snapshot, 'world').articles, []);
});

test('articles outside an earlier topic limit remain eligible for later topics', () => {
  const articles = Array.from({ length: 17 }, (_, i) => ({ title: `Headline ${i}`, url: `https://example.test/${i}`, published: FRESH }));
  const feed = { id: 'test', label: 'Test', topics: { iran: null, world: null } };
  const snapshot = { feeds: [feed], results: [{ status: 'fulfilled', value: { articles } }], forYou: [] };
  assert.deepEqual(selectBriefing(snapshot, 'iran').articles, articles.slice(0, 15));
  assert.deepEqual(selectBriefing(snapshot, 'world').articles, articles.slice(15));
});

test('topic selection uses the snapshot time to keep recent selection stable', () => {
  const selectedAt = Date.parse('2026-12-24T12:00:00Z');
  const older = { title: 'Older story', url: 'https://example.test/older', published: '2026-12-23T11:00:00Z' };
  const recent = { title: 'Recent story', url: 'https://example.test/recent', published: '2026-12-24T11:00:00Z' };
  const feed = { id: 'test', label: 'Test', topics: { world: null } };
  const snapshot = { feeds: [feed], results: [{ status: 'fulfilled', value: { articles: [older, recent] } }], forYou: [], selectedAt };
  assert.deepEqual(selectBriefing(snapshot, 'world').articles, [recent]);
});

test('both views share a snapshot and failed refresh preserves the selection', async () => {
  const feeds = [{ id: 'one', label: 'One', topics: { world: null } }];
  let calls = 0;
  let fail = false;
  const forceFlags = [];
  const loader = createBriefingSnapshotLoader(async (_id, force) => {
    calls++;
    forceFlags.push(force);
    if (fail) throw new Error('offline');
    return { articles: [{ title: `Story ${calls}`, url: `https://example.test/${calls}`, published: FRESH }] };
  }, feeds);
  const first = loader.get();
  assert.equal(loader.get(), first);
  const snapshot = await first;
  assert.deepEqual(selectBriefing(snapshot, 'world').articles, []);
  assert.equal(calls, 1);
  assert.equal(forceFlags[0], false);
  fail = true;
  await assert.rejects(loader.refresh(true), /offline/);
  assert.equal(await loader.get(), snapshot);
  fail = false;
  const updated = await loader.refresh();
  assert.equal(forceFlags[1], true);
  assert.equal(forceFlags[2], false);
  assert.notEqual(updated, snapshot);
  assert.equal(selectBriefing(updated, 'for-you').articles[0].title, 'Story 3');
});

test('topic refresh fetches only relevant feeds and retains other results', async () => {
  const feeds = [
    { id: 'iran', label: 'Iran', topics: { iran: null } },
    { id: 'shared', label: 'Shared', topics: { iran: null, world: null } },
    { id: 'world', label: 'World', topics: { world: null } }
  ];
  const calls = [];
  const loader = createBriefingSnapshotLoader(async (id, force) => {
    calls.push({ id, force });
    return { articles: [{ title: `${id} ${calls.length}`, url: `https://example.test/${id}/${calls.length}`, published: FRESH }] };
  }, feeds);
  const initial = await loader.get();
  calls.length = 0;
  const updated = await loader.refreshTopic('iran');
  assert.deepEqual(calls, [{ id: 'iran', force: true }, { id: 'shared', force: true }]);
  assert.notEqual(updated.results[0], initial.results[0]);
  assert.notEqual(updated.results[1], initial.results[1]);
  assert.equal(updated.results[2], initial.results[2]);
  assert.equal(await loader.get(), updated);

  calls.length = 0;
  await loader.refreshTopic('for-you');
  assert.deepEqual(calls, feeds.map(({ id }) => ({ id, force: true })));
});

test('failed topic refresh keeps the last snapshot and reports the failure', async () => {
  const feeds = [
    { id: 'iran', label: 'Iran', topics: { iran: null } },
    { id: 'world', label: 'World', topics: { world: null } }
  ];
  let fail = false;
  const loader = createBriefingSnapshotLoader(async id => {
    if (fail && id === 'iran') throw new Error('Iran feed unavailable');
    return { articles: [] };
  }, feeds);
  const initial = await loader.get();
  fail = true;
  await assert.rejects(loader.refreshTopic('iran'), /Iran feed unavailable/);
  assert.equal(await loader.get(), initial);
});

test('overlapping topic refreshes retain both sets of updates', async () => {
  const feeds = [
    { id: 'iran', label: 'Iran', topics: { iran: null } },
    { id: 'world', label: 'World', topics: { world: null } }
  ];
  const pending = new Map();
  const loader = createBriefingSnapshotLoader((id, force) => {
    if (!force) return Promise.resolve({ articles: [] });
    return new Promise(resolve => pending.set(id, resolve));
  }, feeds);
  await loader.get();
  const first = loader.refreshTopic('iran');
  const second = loader.refreshTopic('world');
  await new Promise(resolve => setImmediate(resolve));
  pending.get('world')({ articles: [{ title: 'World', url: 'https://example.test/world', published: FRESH }] });
  pending.get('iran')({ articles: [{ title: 'Iran', url: 'https://example.test/iran', published: FRESH }] });
  await first;
  const updated = await second;
  assert.equal(updated.results[0].value.articles[0].title, 'Iran');
  assert.equal(updated.results[1].value.articles[0].title, 'World');
  assert.equal(await loader.get(), updated);
});

test('news feed requests leave browser connections available to other views', async () => {
  const feeds = Array.from({ length: 6 }, (_, index) => ({ id: String(index), label: String(index), topics: { world: null } }));
  const pending = new Map();
  const loader = createBriefingSnapshotLoader(id => new Promise(resolve => pending.set(id, resolve)), feeds);
  const result = loader.get();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(pending.size, 4);
  pending.get('0')({ articles: [] });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(pending.size, 5);
  for (const resolve of pending.values()) resolve({ articles: [] });
  await new Promise(resolve => setImmediate(resolve));
  pending.get('5')({ articles: [] });
  assert.equal((await result).results.length, feeds.length);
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
  source.setItem(STORAGE_KEYS.jobKeywords, 'product '.repeat(60));
  const exported = JSON.parse(JSON.stringify(a.exportData(new Date('2024-01-01T00:00:00Z'))));
  const target = memoryStorage();
  const b = createStore(target);
  b.importData(exported);
  assert.equal(b.getText(STORAGE_KEYS.notes), 'my notes');
  assert.equal(b.getText(STORAGE_KEYS.jobKeywords), 'product '.repeat(60));
  assert.equal(b.getTasks().some(t => t.label === 'Plan week'), true);
  const untouched = memoryStorage();
  assert.throws(() => createStore(untouched).importData({ app: 'other' }), /not a Daybook export/);
  assert.equal(untouched.getItem(STORAGE_KEYS.tasks), null);
  b.clearAll();
  assert.equal(b.getText(STORAGE_KEYS.notes), '');
});
