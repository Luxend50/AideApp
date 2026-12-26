import test from 'node:test';
import assert from 'node:assert/strict';
import { EVENT_SOURCES } from '../js/events.js';
import { STORAGE_KEYS } from '../js/store.js';

class Element {
  constructor(id = '') {
    this.id = id;
    this.value = '';
    this.textContent = '';
    this.dataset = {};
    this.style = {};
    this.children = [];
    this.listeners = {};
    this.classList = { add() {}, remove() {}, toggle() {} };
    this.firstChild = { textContent: '' };
  }
  addEventListener(type, listener) { this.listeners[type] = listener; }
  setAttribute() {}
  removeAttribute() {}
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children = children; }
  querySelectorAll() { return []; }
}

async function openApp(keywords, suffix, experience = '') {
  const elements = new Map();
  const element = id => {
    if (!elements.has(id)) elements.set(id, new Element(id));
    return elements.get(id);
  };
  const eventNav = new Element();
  eventNav.dataset.page = 'events';
  const overviewNav = new Element();
  overviewNav.dataset.page = 'overview';
  const data = new Map([[STORAGE_KEYS.jobKeywords, keywords], [STORAGE_KEYS.experience, experience]]);
  const requests = [];
  const timers = [];
  globalThis.localStorage = {
    getItem: key => data.get(key) ?? null,
    setItem: (key, value) => data.set(key, String(value)),
    removeItem: key => data.delete(key)
  };
  globalThis.document = {
    documentElement: { dataset: {} },
    getElementById: element,
    createElement: () => new Element(),
    querySelectorAll: selector => selector === '.nav-item[data-page]' ? [overviewNav, eventNav] : [],
    querySelector: selector => selector.includes('data-page="events"') ? eventNav : overviewNav,
    addEventListener() {}
  };
  globalThis.window = {
    matchMedia: () => ({ matches: false, addEventListener() {} }),
    location: { search: '' },
    setInterval(callback, delay) { timers.push({ callback, delay }); },
    scrollTo() {},
    addEventListener() {},
    confirm: () => true
  };
  globalThis.location = { hash: '', pathname: '/', search: '' };
  globalThis.history = { replaceState() {} };
  globalThis.fetch = (url, options) => {
    if (url.startsWith('/api/briefing?')) {
      requests.push({ url, options });
      return Promise.resolve({ ok: true, json: async () => ({ articles: [] }) });
    }
    return new Promise((resolve, reject) => requests.push({ url, options, resolve, reject }));
  };
  await import(`../app.js?startup=${suffix}`);
  return { requests, eventNav, element, timers };
}

const reply = (request, data) => request.resolve({ ok: true, json: async () => data });
const tick = () => new Promise(resolve => setImmediate(resolve));
const body = request => JSON.parse(request.options.body);

test('startup begins background scans without navigation', async () => {
  const { requests, eventNav, element } = await openApp(' product manager ', 'saved');
  assert.equal(requests.filter(request => request.url === '/api/perigon/scan').length, 1);
  assert.equal(requests.filter(request => request.url.startsWith('/api/events?')).length, EVENT_SOURCES.length);
  assert.ok(requests.some(request => request.url.startsWith('/api/weather?')));
  const scan = requests.find(request => request.url === '/api/career-scan');
  assert.deepEqual(body(scan), { cv: '', preferences: 'product manager', region: 'all' });
  assert.equal(requests.filter(request => request.url.startsWith('/api/jobs?')).length, 0);
  eventNav.listeners.click();
  assert.equal(requests.filter(request => request.url === '/api/perigon/scan').length, 1);
  assert.equal(element('job-keywords').value, ' product manager ');
  reply(scan, { scanId: '' });
  reply(requests.find(request => request.url === '/api/perigon/scan'), { configured: false, leads: [], warnings: [] });
  await tick();
  assert.match(element('perigon-events').children[0].textContent, /Perigon API key/);
  assert.match(element('job-results').children[0].textContent, /Add and save your CV/);
});

test('saved CV starts a private scan and renders only screened results', async () => {
  const { requests, element, timers } = await openApp('', 'cv-only', 'synthetic healthcare analytics');
  const scan = requests.find(request => request.url === '/api/career-scan');
  assert.deepEqual(body(scan), { cv: 'synthetic healthcare analytics', preferences: '', region: 'all' });
  reply(scan, { scanId: 'generation-one' });
  await tick();
  const status = requests.find(request => request.url === '/api/career-scan/status');
  assert.deepEqual(body(status), { scanId: 'generation-one' });
  reply(status, { status: 'scanning', message: 'Searching in the background.', warnings: ['agoda'], jobs: [
    { title: 'Healthcare analyst', url: 'https://example.test/match', location: 'Amman', source: 'Example', regions: ['jordan'], hasDescription: true }
  ] });
  await tick();
  const results = element('job-results');
  assert.equal(results.children.filter(child => child.className === 'news-item').length, 1);
  assert.equal(results.children.find(child => child.className === 'news-item').children[0].children[0].textContent, 'Healthcare analyst');
  assert.ok(results.children.some(child => child.textContent.includes('agoda')));
  assert.ok(!results.children.some(child => child.textContent.includes('not yet compared')));
  timers.find(timer => timer.delay === 10000).callback();
  assert.equal(requests.filter(request => request.url === '/api/career-scan/status').length, 2);
});

test('saving a CV replaces the prior profile without requiring preferences', async () => {
  const { requests, element } = await openApp('', 'save-cv');
  reply(requests.find(request => request.url === '/api/career-scan'), { scanId: '' });
  await tick();
  element('experience').value = 'healthcare analytics';
  element('career-form').listeners.submit({ preventDefault() {} });
  await tick();
  const scans = requests.filter(request => request.url === '/api/career-scan');
  assert.equal(scans.length, 2);
  assert.deepEqual(body(scans[1]), { cv: 'healthcare analytics', preferences: '', region: 'all' });
});

test('new profile requests cannot be overtaken by an older startup request', async () => {
  const { requests, element } = await openApp('', 'ordered', 'old profile');
  element('experience').value = 'new profile';
  element('career-form').listeners.submit({ preventDefault() {} });
  await tick();
  assert.equal(requests.filter(request => request.url === '/api/career-scan').length, 1);
  reply(requests.find(request => request.url === '/api/career-scan'), { scanId: 'old-id' });
  await tick();
  const scans = requests.filter(request => request.url === '/api/career-scan');
  assert.equal(scans.length, 2);
  assert.equal(body(scans[1]).cv, 'new profile');
  reply(scans[1], { scanId: 'new-id' });
});

test('local model errors are surfaced without unscreened jobs', async () => {
  const { requests, element } = await openApp('', 'ai-failed', 'healthcare');
  reply(requests.find(request => request.url === '/api/career-scan'), { scanId: 'generation-one' });
  await tick();
  reply(requests.find(request => request.url === '/api/career-scan/status'), {
    status: 'failed', message: '', error: 'Local AI is unavailable.', warnings: [], jobs: []
  });
  await tick();
  assert.ok(element('job-results').children.some(child => child.textContent.includes('Local AI is unavailable')));
  assert.equal(element('job-results').children.filter(child => child.className === 'news-item').length, 0);
});

test('clearing browser data also cancels the background profile', async () => {
  const { requests, element } = await openApp('preference', 'clear', 'synthetic CV');
  reply(requests.find(request => request.url === '/api/career-scan'), { scanId: 'generation-one' });
  await tick();
  const clearing = element('clear-local-data').listeners.click();
  await tick();
  const scans = requests.filter(request => request.url === '/api/career-scan');
  assert.deepEqual(body(scans[1]), { cv: '', preferences: '', region: 'all' });
  reply(scans[1], { scanId: '' });
  await clearing;
});
