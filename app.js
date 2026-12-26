import { requestJson } from './js/api.js';
import { formatDate, formatAge, friendlyError } from './js/format.js';
import { createRequestTracker } from './js/guard.js';
import { createMailCache } from './js/mail-cache.js';
import { createStore, STORAGE_KEYS } from './js/store.js';
import { createUnreadCounts } from './js/unread-counts.js';
import { createLocalMailRead } from './js/local-mail-read.js';
import { arrangeNewsForDisplay, createBriefingSnapshotLoader, selectBriefing } from './js/news.js';
import { jordanToday, monthDays, calendarEventsForMonth, loadEventSources, EVENT_SOURCES } from './js/events.js';
import { groupPerigonLeads, perigonTitle, createPerigonDiscards, createPerigonCalendar } from './js/perigon.js';
import { extractPdfText } from './js/career.js';

const themeKey = 'daybook-theme';
const themeQuery = window.matchMedia('(prefers-color-scheme: dark)');
const themeButton = document.getElementById('theme-toggle');
let themeChoice = localStorage.getItem(themeKey);
if (themeChoice !== 'dark' && themeChoice !== 'light') themeChoice = null;
function applyTheme() {
  const dark = themeChoice ? themeChoice === 'dark' : themeQuery.matches;
  document.documentElement.dataset.theme = dark ? 'dark' : 'light';
  themeButton.textContent = dark ? 'Light mode' : 'Dark mode';
}
themeButton.addEventListener('click', () => {
  const next = document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark';
  try {
    localStorage.setItem(themeKey, next);
    themeChoice = next;
    applyTheme();
  } catch {
    window.alert('Could not save your theme preference in this browser.');
  }
});
themeQuery.addEventListener('change', () => { if (!themeChoice) applyTheme(); });
applyTheme();

const storageKeys = STORAGE_KEYS;
const store = createStore();
const unreadCounts = createUnreadCounts();
const localMailRead = createLocalMailRead(localStorage);
const perigonDiscards = createPerigonDiscards(localStorage);
const perigonCalendar = createPerigonCalendar(localStorage);
const unreadSnapshots = new Map();
const unreadRequests = new Map();
const selectedMessages = new Set();
let mailboxLoading = false;
const startRequest = createRequestTracker();
const NEWS_REFRESH_MS = 10 * 60 * 1000;
const MAIL_PAGE_SIZE = 10;
const MAIL_MAX = 30;
const topicLabels = { 'for-you': 'For you', iran: 'Iran', 'middle-east': 'Middle East', 'us-politics': 'US politics', ukraine: 'Russia–Ukraine', jordan: 'Jordan', world: 'World', explore: 'Business & technology' };
let connectionStatus = {
  googleConnected: false,
  google2Connected: false,
  microsoftConnected: false,
  googleConfigured: false,
  googleClientSecretConfigured: false,
  microsoftConfigured: false
};
let selectedProvider = localStorage.getItem('daybook-selected-provider') || 'google';
let selectedOverviewTopic = 'for-you';
let eventsData = null;
let eventSourceResults = new Map();
let eventsLoading = false;
let instagramResult = null;
let instagramLoading = false;
let instagramContextLoading = false;
let eventsMonth = jordanToday().slice(0, 7);
let selectedEventDay = '';

function makeElement(tag, className, text) {
  const element = document.createElement(tag);
  if (className) element.className = className;
  if (text !== undefined) element.textContent = text;
  return element;
}

function setLoading(container, message) {
  container.replaceChildren(makeElement('p', 'loading-note', message));
}

function setError(container, subject, error, retryAction) {
  const { message, settings } = friendlyError(error, subject);
  container.replaceChildren();
  const box = makeElement('div', 'inline-error');
  box.setAttribute('role', 'alert');
  box.append(makeElement('p', '', message));
  if (retryAction) {
    const retry = makeElement('button', 'text-button', 'Try again');
    retry.type = 'button';
    retry.addEventListener('click', retryAction);
    box.append(retry);
  }
  if (settings) {
    const open = makeElement('button', 'text-button', 'Open settings');
    open.type = 'button';
    open.addEventListener('click', () => showPage('settings'));
    box.append(open);
  }
  container.append(box);
}


function renderNews(container, articles, emptyMessage) {
  container.replaceChildren();
  if (!Array.isArray(articles) || articles.length === 0) {
    container.append(makeElement('p', 'empty-note', emptyMessage));
    return;
  }
  const moreHeading = makeElement('h3', 'news-more-heading', 'More stories');
  const entries = articles.map(article => {
    const item = makeElement('article', 'news-item');
    const entry = { item, imageLoaded: false };
    if (article.image) {
      const imageUrl = safeUrl(article.image);
      if (imageUrl) {
        item.classList.add('has-image');
        const figure = makeElement('figure', 'news-figure');
        const image = document.createElement('img');
        image.alt = '';
        image.loading = 'eager';
        image.referrerPolicy = 'no-referrer';
        image.addEventListener('load', () => {
          if (!container.contains(item)) return;
          entry.imageLoaded = true;
          updateLayout();
        });
        image.addEventListener('error', () => {
          figure.remove();
          item.classList.remove('has-image');
          if (!container.contains(item)) return;
          entry.imageLoaded = false;
          updateLayout();
        });
        image.src = imageUrl;
        figure.append(image);
        if (article.imageCredit) figure.append(makeElement('figcaption', '', article.imageCredit));
        item.append(figure);
      }
    }
    const body = makeElement('div', 'news-body');
    const heading = makeElement('h3');
    heading.dir = 'auto';
    const link = makeElement('a', '', article.title || 'Untitled report');
    try {
      const url = new URL(article.url);
      if (!['https:', 'http:'].includes(url.protocol)) throw new Error('Unsupported link protocol');
      link.href = url.href;
      link.target = '_blank';
      link.rel = 'noopener noreferrer';
    } catch {
      link.removeAttribute('href');
      link.className = 'unlinked-title';
    }
    heading.append(link);
    body.append(heading);
    if (article.summary) {
      const summary = makeElement('p', 'news-summary', article.summary);
      summary.dir = 'auto';
      body.append(summary);
    }
    const meta = [article.source, formatDate(article.published)].filter(Boolean).join(' · ');
    if (meta) body.append(makeElement('p', 'news-meta', meta));
    item.append(body);
    container.append(item);
    return entry;
  });
  const kicker = makeElement('p', 'news-kicker', 'In focus');

  function updateLayout() {
    const { featured, remaining } = arrangeNewsForDisplay(entries);
    entries.forEach(entry => {
      const index = featured.indexOf(entry);
      entry.item.classList.toggle('news-item--lead', index === 0);
      entry.item.classList.toggle('news-item--support', index > 0);
      entry.item.classList.toggle('news-item--only-support', index === 1 && featured.length === 2);
      entry.item.classList.toggle('news-item--compact', index < 0);
    });
    if (featured.length) featured[0].item.querySelector('.news-body').prepend(kicker);
    else kicker.remove();

    const ordered = [...featured.map(entry => entry.item)];
    if (remaining.length) ordered.push(moreHeading, ...remaining.map(entry => entry.item));
    else moreHeading.remove();
    let cursor = container.firstChild;
    ordered.forEach(node => {
      if (node !== cursor) container.insertBefore(node, cursor);
      cursor = node.nextSibling;
    });
  }
  updateLayout();
}

function renderEvents() {
  const [year, monthNumber] = eventsMonth.split('-').map(Number);
  const month = monthNumber - 1;
  const { leading, days } = monthDays(year, month);
  const today = jordanToday();
  const personalStatus = document.getElementById('events-personal-status');
  let saved = [];
  try {
    saved = perigonCalendar.list();
    personalStatus.textContent = '';
  } catch (error) {
    personalStatus.textContent = `Could not load saved calendar entries: ${error.message}`;
  }
  const events = calendarEventsForMonth(eventsData || [], saved, year, month, today);
  const monthLabel = new Intl.DateTimeFormat('en', { month: 'long', year: 'numeric', timeZone: 'UTC' }).format(new Date(Date.UTC(year, month, 1)));
  document.getElementById('events-month').textContent = monthLabel;
  document.getElementById('events-list-title').textContent = selectedEventDay
    ? new Intl.DateTimeFormat('en', { dateStyle: 'full', timeZone: 'UTC' }).format(new Date(`${selectedEventDay}T00:00:00Z`))
    : monthLabel;
  document.getElementById('events-all').hidden = !selectedEventDay;
  const calendar = document.getElementById('events-calendar-days');
  calendar.replaceChildren();
  for (let i = 0; i < leading; i++) calendar.append(makeElement('span', 'events-day-empty'));
  days.forEach(day => {
    const count = events.filter(event => event.startDate === day).length;
    const button = makeElement('button', 'events-day', String(Number(day.slice(-2))));
    button.type = 'button';
    button.classList.toggle('has-events', count > 0);
    button.classList.toggle('selected', selectedEventDay === day);
    button.classList.toggle('today', day === today);
    if (day === today) button.setAttribute('aria-current', 'date');
    button.dataset.date = day;
    button.setAttribute('aria-pressed', String(selectedEventDay === day));
    const label = new Intl.DateTimeFormat('en', { dateStyle: 'full', timeZone: 'UTC' }).format(new Date(`${day}T00:00:00Z`));
    button.setAttribute('aria-label', `${label}, ${count} event${count === 1 ? '' : 's'} starting`);
    button.addEventListener('click', () => {
      selectedEventDay = day;
      renderEvents();
      calendar.querySelector(`[data-date="${day}"]`).focus();
    });
    calendar.append(button);
  });
  const list = document.getElementById('events-list');
  list.replaceChildren();
  const visible = selectedEventDay ? events.filter(event => event.startDate === selectedEventDay) : events;
  if (!visible.length) {
    if (eventsLoading) {
      list.append(makeElement('p', 'loading-note', 'Checking remaining event sources…'));
      return;
    }
    if (!eventsData) return;
    list.append(makeElement('p', 'empty-note', selectedEventDay ? 'No listed events start on this date.' : 'No upcoming events were found for this month.'));
    return;
  }
  const dateFormat = new Intl.DateTimeFormat('en', { month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' });
  visible.forEach(event => {
    const item = makeElement('article', 'event-item');
    const heading = makeElement('h3');
    const url = safeUrl(event.url);
    if (url) {
      const link = makeElement('a', '', event.title);
      link.href = url;
      link.target = '_blank';
      link.rel = 'noopener noreferrer';
      heading.append(link);
    } else heading.textContent = event.title;
    item.append(heading);
    let date = dateFormat.format(new Date(`${event.startDate}T00:00:00Z`));
    if (event.endDate !== event.startDate) date += ` – ${dateFormat.format(new Date(`${event.endDate}T00:00:00Z`))} · Check schedule`;
    else if (event.time) date += ` · ${event.time} (Jordan time)`;
    item.append(makeElement('p', 'event-date', date));
    const location = [event.venue, event.city].filter(Boolean).join(' · ');
    if (location) item.append(makeElement('p', 'event-location', location));
    item.append(makeElement('p', 'event-source', event.source));
    if (event.perigonCalendar) {
      const remove = makeElement('button', 'text-button perigon-discard', 'Remove from calendar');
      remove.type = 'button';
      remove.setAttribute('aria-label', `Remove ${event.title} from calendar`);
      remove.addEventListener('click', () => {
        try {
          perigonCalendar.remove(event.url, event.startDate);
          renderEvents();
        } catch (error) {
          personalStatus.textContent = `Could not remove calendar entry: ${error.message}`;
        }
      });
      item.append(remove);
    }
    list.append(item);
  });
}

async function loadEvents(force = false) {
  const status = document.getElementById('events-status');
  const refresh = document.getElementById('refresh-events');
  const isCurrent = startRequest(status);
  eventsLoading = true;
  refresh.disabled = true;
  setLoading(status, 'Loading upcoming events…');
  renderEvents();
  try {
    const result = await loadEventSources(source => {
      const query = new URLSearchParams({ source });
      if (force) query.set('refresh', '1');
      return requestJson(`/api/events?${query}`);
    }, progress => {
      if (!isCurrent()) return;
      eventsLoading = progress.completed < progress.total;
      eventSourceResults = progress.sourceResults;
      if (progress.sourceResults.size) eventsData = progress.events;
      status.replaceChildren();
      if (eventsLoading) status.append(makeElement('p', 'loading-note', `Loading event sources (${progress.completed} of ${progress.total})…`));
      if (progress.unavailable.length) status.append(makeElement('p', 'inline-error-text', `Some event sources could not be updated: ${progress.unavailable.join(', ')}. Previously loaded events may be out of date. Refresh to try again.`));
      renderEvents();
    }, EVENT_SOURCES, eventSourceResults);
    if (!isCurrent()) return;
    if (!result.successful) throw new Error('Event sources are unavailable. Previously loaded events may be out of date. Try again shortly.');
  } catch (error) {
    if (!isCurrent()) return;
    eventsLoading = false;
    renderEvents();
    setError(status, 'Events', error, () => loadEvents(true));
  } finally {
    if (isCurrent()) refresh.disabled = false;
  }
}

async function loadInstagramEvents() {
  if (instagramLoading) return;
  instagramLoading = true;
  const container = document.getElementById('perigon-events');
  const isCurrent = startRequest(container);
  setLoading(container, 'Checking Instagram event leads…');
  try {
    const result = await requestJson('/api/perigon/scan', { method: 'POST', body: {} });
    if (!Array.isArray(result.leads) || !Array.isArray(result.warnings)) throw new Error('Instagram results were invalid.');
    if (!isCurrent()) return;
    container.replaceChildren();
    instagramResult = null;
    document.getElementById('fetch-perigon-context').disabled = true;
    if (!result.configured) {
      container.append(makeElement('p', 'empty-note', 'Add your Perigon API key in Connections & settings.'));
      return;
    }
    instagramResult = result;
    renderInstagramEvents(container, result);
  } catch (error) {
    if (isCurrent()) setError(container, 'Perigon Instagram events', error, () => loadInstagramEvents());
  } finally {
    instagramLoading = false;
  }
}

function renderInstagramEvents(container, result) {
  const discarded = new Set(perigonDiscards.list());
  const expanded = new Set(Array.from(container.querySelectorAll('details.perigon-category[open]'), group => group.dataset.category));
  container.replaceChildren();
  result.warnings.forEach(warning => container.append(makeElement('p', 'inline-error-text', warning)));
  const entries = [];
  result.leads.forEach(lead => {
    const url = safeUrl(lead.url);
    if (!url || discarded.has(url)) return;
    entries.push({ lead, url });
  });
  const groups = groupPerigonLeads(entries);
  if (!groups.size && !result.warnings.length) container.append(makeElement('p', 'empty-note', result.leads.length ? 'No entries remain after discarding.' : 'No matching posts found. Searches and text filtering can miss events.'));
  groups.forEach((leads, category) => {
    const group = makeElement('details', 'perigon-category');
    group.dataset.category = category;
    group.open = expanded.has(category);
    group.append(makeElement('summary', '', `${category} (${leads.length})`));
    const grid = makeElement('div', 'perigon-grid');
    leads.forEach(({ lead, url }) => {
      const item = makeElement('article', 'event-item perigon-entry');
      const content = makeElement('div', 'perigon-entry-content');
      const heading = makeElement('h3');
      const link = makeElement('a', '', perigonTitle(lead));
      link.href = url;
      link.target = '_blank';
      link.rel = 'noopener noreferrer';
      heading.append(link);
      content.append(heading);
      content.append(makeElement('p', 'event-location', lead.context || 'Details are unavailable for this saved entry. New searches include an excerpt when available.'));
      if (lead.possibleDate) content.append(makeElement('p', 'event-date', `Date mentioned: ${lead.possibleDate} · Verify in post`));
      content.append(makeElement('p', 'event-source', `${lead.account ? `@${lead.account} · ` : ''}Instagram via Perigon · Verify details`));
      const actions = makeElement('div', 'perigon-entry-actions');
      const picker = makeElement('div', 'perigon-picker');
      const dateInput = makeElement('input');
      dateInput.type = 'date';
      dateInput.className = 'perigon-date-input';
      dateInput.setAttribute('aria-label', `Choose a calendar date for ${perigonTitle(lead)}`);
      dateInput.tabIndex = -1;
      const add = makeElement('button', 'button button-outline', 'Add to calendar');
      add.type = 'button';
      const calendarStatus = makeElement('span', 'save-status');
      calendarStatus.setAttribute('role', 'status');
      add.addEventListener('click', () => {
        dateInput.value = '';
        if (typeof dateInput.showPicker === 'function') {
          try {
            dateInput.showPicker();
            return;
          } catch (error) {
            calendarStatus.textContent = `Choose a date below: ${error.message}`;
          }
        }
        dateInput.classList.add('perigon-date-fallback');
        dateInput.tabIndex = 0;
        dateInput.focus();
      });
      dateInput.addEventListener('change', () => {
        if (!dateInput.value) return;
        try {
          perigonCalendar.add(url, perigonTitle(lead), dateInput.value);
          eventsMonth = dateInput.value.slice(0, 7);
          selectedEventDay = dateInput.value;
          renderEvents();
          calendarStatus.textContent = 'Added to the Jordan calendar on this device.';
          calendarStatus.classList.remove('save-error');
        } catch (error) {
          calendarStatus.textContent = `Could not add to calendar: ${error.message}`;
          calendarStatus.classList.add('save-error');
        }
      });
      picker.append(add, dateInput);
      const discard = makeElement('button', 'text-button perigon-discard', 'Discard');
      discard.type = 'button';
      discard.setAttribute('aria-label', `Discard ${perigonTitle(lead)}`);
      discard.addEventListener('click', () => {
        try {
          perigonDiscards.add(url);
          renderInstagramEvents(container, result);
        } catch (error) {
          const message = makeElement('p', 'inline-error-text', `Could not discard entry: ${error.message}`);
          message.setAttribute('role', 'alert');
          actions.append(message);
        }
      });
      actions.append(picker, discard, calendarStatus);
      item.append(content, actions);
      grid.append(item);
    });
    group.append(grid);
    container.append(group);
  });
  document.getElementById('fetch-perigon-context').disabled = instagramContextLoading
    || !result.leads.some(lead => safeUrl(lead.url) && !discarded.has(safeUrl(lead.url)) && !lead.context);
}

document.getElementById('fetch-perigon-context').addEventListener('click', async () => {
  const result = instagramResult;
  if (!result || instagramContextLoading) return;
  const status = document.getElementById('perigon-context-status');
  const button = document.getElementById('fetch-perigon-context');
  let discarded;
  try { discarded = new Set(perigonDiscards.list()); } catch (error) {
    status.textContent = `Could not read discarded entries: ${error.message}`;
    return;
  }
  const missing = result.leads.filter(lead => safeUrl(lead.url) && !discarded.has(safeUrl(lead.url)) && !lead.context);
  instagramContextLoading = true;
  button.disabled = true;
  let saved = 0;
  let failed = 0;
  let firstError = '';
  try {
    for (const [index, lead] of missing.entries()) {
      if (instagramResult !== result) {
        firstError = 'Results changed while fetching context; run this again for the current entries.';
        break;
      }
      status.textContent = `Checking Instagram captions: ${index + 1} of ${missing.length}…`;
      try {
        const response = await requestJson('/api/perigon/context', { method: 'POST', body: { url: lead.url } });
        if (typeof response.context !== 'string' || !response.context.trim()) throw new Error('Instagram returned an empty caption.');
        lead.context = response.context;
        saved++;
      } catch (error) {
        failed++;
        if (!firstError) firstError = error.message;
        if (/\b(403|429)\b/.test(error.message) || error.status === 0) break;
      }
      if (instagramResult === result) renderInstagramEvents(document.getElementById('perigon-events'), result);
    }
    status.textContent = `Retrieved context for ${saved} ${saved === 1 ? 'entry' : 'entries'}.${failed ? ` ${failed} unavailable.` : ''}${firstError ? ` ${firstError}` : ''}`;
  } finally {
    instagramContextLoading = false;
    if (instagramResult) renderInstagramEvents(document.getElementById('perigon-events'), instagramResult);
  }
});

async function loadPerigonSettings() {
  const result = await requestJson('/api/perigon/settings');
  document.getElementById('perigon-key').placeholder = result.configured ? 'Saved securely; leave blank to keep' : 'Enter a Perigon API key';
}

document.getElementById('perigon-form').addEventListener('submit', async event => {
  event.preventDefault();
  const status = document.getElementById('perigon-status');
  const key = document.getElementById('perigon-key');
  status.classList.remove('save-error');
  try {
    await requestJson('/api/perigon/settings', { method: 'POST', body: { key: key.value } });
    key.value = '';
    await loadPerigonSettings();
    status.textContent = 'Saved. Open Jordan events to search Instagram posts.';
  } catch (error) {
    status.textContent = `Could not save: ${error.message}`;
    status.classList.add('save-error');
  } finally { key.value = ''; }
});

document.getElementById('perigon-disconnect').addEventListener('click', async () => {
  const status = document.getElementById('perigon-status');
  status.classList.remove('save-error');
  try {
    await requestJson('/api/perigon/settings', { method: 'POST', body: { disconnect: true } });
    document.getElementById('perigon-key').value = '';
    await loadPerigonSettings();
    status.textContent = 'Disconnected. The local key and saved leads were removed.';
  } catch (error) {
    status.textContent = `Could not disconnect: ${error.message}`;
    status.classList.add('save-error');
  }
});

async function requestBriefing(feed, force = false) {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 15000);
  try {
    const refresh = force ? '&refresh=1' : '';
    const result = await requestJson(`/api/briefing?feed=${encodeURIComponent(feed)}${refresh}`, { signal: controller.signal });
    if (!Array.isArray(result.articles)) throw new Error('The news feed returned an invalid response.');
    return result;
  } catch (error) {
    if (controller.signal.aborted) throw new Error('The news feed took too long to respond.');
    throw error;
  } finally {
    clearTimeout(timeout);
  }
}

const briefingSnapshots = createBriefingSnapshotLoader(requestBriefing);

async function loadBriefing(topic, container, buttonSelector, currentButton, silent = false, snapshotPromise) {
  const isCurrent = startRequest(container);
  if (currentButton) {
    document.querySelectorAll(buttonSelector).forEach(button => {
      const selected = button === currentButton;
      button.classList.toggle('selected', selected);
      button.setAttribute('aria-pressed', String(selected));
    });
  }
  if (!silent) setLoading(container, `Loading ${topicLabels[topic]} headlines…`);
  const topicRefresh = container.id === 'overview-news' ? document.getElementById('refresh-topic') : null;
  if (topicRefresh) topicRefresh.firstChild.textContent = `Refresh ${topicLabels[topic]} `;
  try {
    const snapshot = await (snapshotPromise || briefingSnapshots.get());
    if (!isCurrent()) return;
    const { articles, unavailable } = selectBriefing(snapshot, topic);
    const emptyMessage = topic === 'for-you' ? 'No matching recent headlines were found. Try another topic.' : 'No other matching headlines were found. Stories already shown in other categories are excluded.';
    renderNews(container, articles, emptyMessage);
    if (unavailable.length) container.append(makeElement('p', 'inline-error-text', `Some feeds could not be loaded: ${unavailable.join(', ')}. Refresh to try again.`));
  } catch (error) {
    if (!isCurrent()) return;
    if (silent && container.querySelector('.news-item')) return;
    setError(container, 'Headlines', error, () => loadBriefing(topic, container, buttonSelector, currentButton));
  }
}

function refreshNewsViews(silent = false, force = false) {
  briefingSnapshots.refresh(force);
  return loadBriefing(selectedOverviewTopic, document.getElementById('overview-news'), '[data-overview-topic]', document.querySelector(`[data-overview-topic="${selectedOverviewTopic}"]`), silent);
}

function weatherDescription(code) {
  const descriptions = {
    0: 'Clear sky', 1: 'Mostly clear', 2: 'Partly cloudy', 3: 'Overcast',
    45: 'Fog', 48: 'Rime fog', 51: 'Light drizzle', 53: 'Drizzle', 55: 'Heavy drizzle',
    61: 'Light rain', 63: 'Rain', 65: 'Heavy rain', 71: 'Light snow', 73: 'Snow', 75: 'Heavy snow',
    80: 'Rain showers', 81: 'Rain showers', 82: 'Heavy showers', 95: 'Thunderstorm', 96: 'Thunderstorm', 99: 'Thunderstorm'
  };
  return descriptions[code] || 'Current conditions';
}

function updateLocationLabels() {
  const location = store.getLocation();
  const label = [location.name, location.region].filter(Boolean).join(', ').toUpperCase();
  document.getElementById('weather-eyebrow').textContent = label;
  document.getElementById('location-current').textContent = [location.name, location.region].filter(Boolean).join(', ');
}

async function loadWeather(silent = false) {
  const container = document.getElementById('weather-content');
  const isCurrent = startRequest(container);
  if (!silent) setLoading(container, 'Loading local forecast…');
  const location = store.getLocation();
  try {
    const result = await requestJson(`/api/weather?lat=${location.latitude}&lon=${location.longitude}`);
    if (!isCurrent()) return;
    const current = result.weather.current;
    if (!current || current.temperature_2m === undefined) throw new Error('Weather data is incomplete.');
    container.replaceChildren();
    const value = makeElement('div', 'temperature');
    value.append(document.createTextNode(`${Math.round(current.temperature_2m)}`), makeElement('span', '', '°'));
    container.append(value, makeElement('p', 'weather-condition', weatherDescription(current.weather_code)));
    const details = makeElement('div', 'weather-details');
    if (current.apparent_temperature !== undefined) details.append(makeElement('span', '', `Feels ${Math.round(current.apparent_temperature)}°`));
    if (current.relative_humidity_2m !== undefined) details.append(makeElement('span', '', `${current.relative_humidity_2m}% humidity`));
    container.append(details);
    const daily = result.weather.daily;
    if (daily && daily.time && daily.time.length > 1) {
      const nextDay = makeElement('p', 'weather-next', `Tomorrow · ${Math.round(daily.temperature_2m_min[1])}° / ${Math.round(daily.temperature_2m_max[1])}°`);
      container.append(nextDay);
    }
  } catch (error) {
    if (!isCurrent()) return;
    if (silent && container.querySelector('.temperature')) return;
    setError(container, 'Weather', error, () => loadWeather());
  }
}

function safeUrl(value) {
  try {
    const url = new URL(value);
    return ['https:', 'http:'].includes(url.protocol) ? url.href : null;
  } catch {
    return null;
  }
}

function renderMailList(container, messages, emptyMessage) {
  container.replaceChildren();
  const selectable = container.id === 'all-emails';
  if (selectable) {
    const available = new Set((Array.isArray(messages) ? messages : []).filter(message =>
      message.isRead === false && !localMailRead.ids(selectedProvider).has(message.id)
    ).map(message => message.id));
    for (const id of selectedMessages) if (!available.has(id)) selectedMessages.delete(id);
    updateSelectionButton();
  }
  if (!Array.isArray(messages) || messages.length === 0) {
    container.append(makeElement('p', 'empty-note', emptyMessage));
    return;
  }
  messages.forEach(message => {
    const provider = message.mailbox || (message.provider === 'Gmail' ? 'google' : message.provider === 'Outlook' ? 'microsoft' : null);
    const unread = message.isRead === false && !(provider && localMailRead.ids(provider).has(message.id));
    const row = makeElement('article', `mail-row${unread ? ' is-unread' : ''}`);
    row.dataset.mailProvider = provider || '';
    row.dataset.mailId = message.id || '';
    if (selectable) {
      const checkbox = makeElement('input', 'mail-select-checkbox');
      checkbox.type = 'checkbox';
      checkbox.checked = selectedMessages.has(message.id);
      checkbox.disabled = !unread || !provider || !message.id;
      checkbox.setAttribute('aria-label', `Select ${message.subject || '(no subject)'}`);
      checkbox.title = unread ? 'Select message' : 'Already read in Daybook';
      checkbox.addEventListener('change', () => {
        if (checkbox.checked) selectedMessages.add(message.id);
        else selectedMessages.delete(message.id);
        updateSelectionButton();
      });
      row.append(checkbox);
    }
    const sender = makeElement('div', 'mail-sender', message.from || 'Unknown sender');
    const body = makeElement('div', 'mail-summary');
    const subjectText = message.subject || '(no subject)';
    const href = safeUrl(message.url);
    const subject = makeElement('strong');
    if (href) {
      const link = makeElement('a', 'mail-link', subjectText);
      link.href = href;
      link.target = '_blank';
      link.rel = 'noopener noreferrer';
      subject.append(link);
    } else {
      subject.textContent = subjectText;
    }
    if (unread) subject.append(makeElement('span', 'unread-badge', 'Unread'));
    body.append(subject, makeElement('p', '', message.preview || 'No preview available.'));
    const meta = makeElement('div', 'mail-meta');
    meta.append(makeElement('span', '', message.provider || ''), makeElement('time', '', formatDate(message.received)));
    row.append(sender, body, meta);
    if (href) {
      row.classList.add('is-clickable');
      row.addEventListener('click', event => {
        if (event.target.closest('a, input')) return;
        window.open(href, '_blank', 'noopener,noreferrer');
      });
    }
    container.append(row);
  });
}

function updateSelectionButton() {
  const button = document.getElementById('mark-selected-read');
  button.disabled = mailboxLoading || selectedMessages.size === 0;
  button.textContent = selectedMessages.size ? `Mark selected as read (${selectedMessages.size})` : 'Mark selected as read';
}

function clearMailSelection() {
  selectedMessages.clear();
  document.querySelectorAll('#all-emails .mail-select-checkbox').forEach(checkbox => { checkbox.checked = false; });
  updateSelectionButton();
}

function providerConnected(provider) {
  return Boolean(connectionStatus[`${provider}Connected`]);
}

function providerConfigured(provider) {
  return provider === 'google' || provider === 'google2'
    ? connectionStatus.googleConfigured && connectionStatus.googleClientSecretConfigured
    : connectionStatus.microsoftConfigured;
}

function providerName(provider) {
  return provider === 'google' ? 'Gmail' : provider === 'google2' ? 'Gmail 2' : 'Outlook';
}

function providerSetupMessage(provider) {
  if (provider === 'google' || provider === 'google2') {
    return 'Enter the Google client ID and secret once under Connections & settings, then connect Gmail.';
  }
  return 'Add the Microsoft Application (client) ID under Connections & settings, then connect Outlook.';
}

function updateCredentialForms() {
  const googleConfigured = connectionStatus.googleConfigured && connectionStatus.googleClientSecretConfigured;
  const googleForm = document.getElementById('google-credentials-form');
  const googleSummary = document.getElementById('google-credentials-summary');
  const googleReplace = document.getElementById('replace-google-credentials');
  googleForm.hidden = googleConfigured;
  googleSummary.hidden = !googleConfigured;
  googleReplace.hidden = !googleConfigured;
  if (googleConfigured) {
    document.getElementById('google-credentials-mask').textContent =
      `Client ID ····${connectionStatus.googleClientIdSuffix || '****'} · Client secret saved`;
  }

  const microsoftConfigured = connectionStatus.microsoftConfigured;
  const microsoftForm = document.getElementById('client-id-form');
  const microsoftSummary = document.getElementById('microsoft-credentials-summary');
  const microsoftReplace = document.getElementById('replace-microsoft-credentials');
  microsoftForm.hidden = microsoftConfigured;
  microsoftSummary.hidden = !microsoftConfigured;
  microsoftReplace.hidden = !microsoftConfigured;
  if (microsoftConfigured) {
    document.getElementById('microsoft-credentials-mask').textContent =
      `Client ID ····${connectionStatus.microsoftClientIdSuffix || '****'}`;
  }
}

function updateConnectionViews() {
  const count = ['google', 'google2', 'microsoft'].filter(providerConnected).length;
  const status = document.getElementById('connection-status');
  status.innerHTML = '';
  const indicator = makeElement('i');
  status.append(indicator, document.createTextNode(count ? `${count} mailbox${count > 1 ? 'es' : ''} connected` : 'Local app · no mailbox connected'));
  indicator.className = count ? 'connected' : '';
  updateUnreadBadge();

  ['google', 'google2', 'microsoft'].forEach(provider => {
    const label = provider;
    const state = document.getElementById(`${label}-connection`);
    const connect = document.getElementById(`${label}-connect`);
    const disconnect = document.getElementById(`${label}-disconnect`);
    disconnect.hidden = !providerConnected(provider);
    if (providerConnected(provider)) {
      const email = connectionStatus[`${provider}Email`];
      state.textContent = email ? `${email} · read-only` : 'Connected · read-only';
      state.className = 'provider-state is-connected';
      connect.textContent = 'Mailbox connected';
      connect.classList.add('is-disabled');
      connect.setAttribute('aria-disabled', 'true');
      connect.removeAttribute('href');
    } else if (providerConfigured(provider)) {
      state.textContent = 'Not connected';
      state.className = 'provider-state';
      connect.textContent = `Connect ${providerName(provider)}`;
      connect.classList.remove('is-disabled');
      connect.removeAttribute('aria-disabled');
      connect.href = `/api/auth/${provider}`;
    } else {
      state.textContent = 'OAuth client setup required';
      state.className = 'provider-state';
      connect.textContent = 'Configuration required';
      connect.classList.add('is-disabled');
      connect.setAttribute('aria-disabled', 'true');
      connect.removeAttribute('href');
    }
  });
}

async function loadStatus() {
  const status = document.getElementById('connection-status');
  try {
    connectionStatus = await requestJson('/api/status');
    updateCredentialForms();
    updateConnectionViews();
  } catch (error) {
    status.innerHTML = '';
    status.append(makeElement('i'), document.createTextNode('Local service unavailable'));
    document.getElementById('mailbox-state').textContent = `Could not check account connections: ${error.message}`;
  }
}

async function disconnectMailbox(provider) {
  const label = provider;
  const button = document.getElementById(`${label}-disconnect`);
  const status = document.getElementById(`${label}-disconnect-status`);
  button.disabled = true;
  status.textContent = 'Disconnecting on this device…';
  status.classList.remove('save-error');
  try {
    const response = await fetch(`/api/disconnect?provider=${encodeURIComponent(provider)}`, {
      method: 'POST',
      headers: { Accept: 'application/json' },
      cache: 'no-store'
    });
    const result = await response.json();
    if (!response.ok) throw new Error(result.error || `Could not disconnect ${providerName(provider)} (${response.status}).`);
    mailCache.clear(provider);
    unreadCounts.clear(provider);
    unreadSnapshots.delete(provider);
    unreadRequests.delete(provider);
    await loadStatus();
    try {
      localMailRead.clear(provider);
      status.textContent = `${providerName(provider)} disconnected on this device. Revoke Daybook separately in your account settings to remove its authorization.`;
    } catch (error) {
      status.classList.add('save-error');
      status.textContent = `Disconnected, but could not clear local read marks: ${error.message}`;
    }
    renderMailboxState();
    await Promise.all([
      loadOverviewMail(),
      loadMailbox(selectedProvider, document.getElementById('all-emails'))
    ]);
  } catch (error) {
    status.textContent = `Could not disconnect ${providerName(provider)}: ${error.message}`;
    status.classList.add('save-error');
  } finally {
    button.disabled = false;
  }
}

document.getElementById('google-disconnect').addEventListener('click', () => disconnectMailbox('google'));
document.getElementById('google2-disconnect').addEventListener('click', () => disconnectMailbox('google2'));
document.getElementById('microsoft-disconnect').addEventListener('click', () => disconnectMailbox('microsoft'));

document.getElementById('client-id-form').addEventListener('submit', async event => {
  event.preventDefault();
  const status = document.getElementById('client-id-save-status');
  const saveButton = document.getElementById('save-client-ids');
  const form = document.getElementById('client-id-form');
  status.textContent = 'Saving locally…';
  status.classList.remove('save-error');
  saveButton.disabled = true;
  try {
    const response = await fetch('/api/config', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
      body: JSON.stringify({
        microsoftClientId: document.getElementById('microsoft-client-id').value
      }),
      cache: 'no-store'
    });
    const result = await response.json();
    if (!response.ok) throw new Error(result.error || `Could not save settings (${response.status}).`);
    form.reset();
    await loadStatus();
    status.textContent = 'Outlook client ID saved on this computer.';
  } catch (error) {
    status.textContent = `Could not save settings: ${error.message}`;
    status.classList.add('save-error');
  } finally {
    form.reset();
    saveButton.disabled = false;
  }
});

document.getElementById('google-credentials-form').addEventListener('submit', async event => {
  event.preventDefault();
  const status = document.getElementById('google-credentials-save-status');
  const saveButton = document.getElementById('save-google-credentials');
  const form = document.getElementById('google-credentials-form');
  const googleClientId = document.getElementById('google-client-id').value;
  const googleClientSecret = document.getElementById('google-client-secret').value;
  if (!googleClientId || !googleClientSecret) {
    status.textContent = 'Enter both the Google client ID and client secret.';
    status.classList.add('save-error');
    return;
  }

  status.textContent = 'Saving credentials locally…';
  status.classList.remove('save-error');
  saveButton.disabled = true;
  try {
    const response = await fetch('/api/google-credentials', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
      body: JSON.stringify({ googleClientId, googleClientSecret }),
      cache: 'no-store'
    });
    const result = await response.json();
    if (!response.ok) throw new Error(result.error || `Could not save Google credentials (${response.status}).`);
    form.reset();
    await loadStatus();
    status.textContent = 'Google credentials saved; the client secret is encrypted for your Windows user.';
  } catch (error) {
    status.textContent = `Could not save Google credentials: ${error.message}`;
    status.classList.add('save-error');
  } finally {
    form.reset();
    saveButton.disabled = false;
  }
});

document.getElementById('replace-google-credentials').addEventListener('click', () => {
  document.getElementById('google-credentials-summary').hidden = true;
  document.getElementById('google-credentials-form').hidden = false;
  document.getElementById('replace-google-credentials').hidden = true;
  const status = document.getElementById('google-credentials-save-status');
  status.textContent = '';
  status.classList.remove('save-error');
});

document.getElementById('cancel-google-credentials').addEventListener('click', () => {
  document.getElementById('google-credentials-form').reset();
  const status = document.getElementById('google-credentials-save-status');
  status.textContent = '';
  status.classList.remove('save-error');
  updateCredentialForms();
});

document.getElementById('replace-microsoft-credentials').addEventListener('click', () => {
  document.getElementById('microsoft-credentials-summary').hidden = true;
  document.getElementById('client-id-form').hidden = false;
  document.getElementById('replace-microsoft-credentials').hidden = true;
  const status = document.getElementById('client-id-save-status');
  status.textContent = '';
  status.classList.remove('save-error');
});

document.getElementById('cancel-client-id').addEventListener('click', () => {
  document.getElementById('client-id-form').reset();
  const status = document.getElementById('client-id-save-status');
  status.textContent = '';
  status.classList.remove('save-error');
  updateCredentialForms();
});

function renderMailboxState() {
  const container = document.getElementById('mailbox-state');
  container.replaceChildren();
  if (providerConnected(selectedProvider)) {
    container.append(makeElement('span', 'connected-label', `${providerName(selectedProvider)} connected · read-only`));
    return;
  }
  const copy = providerConfigured(selectedProvider)
    ? `${providerName(selectedProvider)} is not connected yet.`
    : providerSetupMessage(selectedProvider);
  container.append(makeElement('p', '', copy));
  const link = document.createElement('a');
  if (providerConfigured(selectedProvider)) {
    link.href = `/api/auth/${selectedProvider}`;
    link.className = 'button button-dark';
    link.textContent = `Connect ${providerName(selectedProvider)}`;
  } else {
    link.href = '#page-settings';
    link.className = 'text-button';
    link.textContent = 'See setup instructions in Connections & settings';
    link.addEventListener('click', event => { event.preventDefault(); showPage('settings'); });
  }
  container.append(link);
}

// Mail is fetched once per page session; Refresh, retry and "Show more" are the only ways to refetch.
const mailCache = createMailCache(async (provider, limit) => {
  const finish = unreadCounts.start(provider);
  const request = {};
  unreadRequests.set(provider, request);
  unreadSnapshots.delete(provider);
  updateUnreadBadge();
  try {
    const result = await requestJson(`/api/messages?provider=${encodeURIComponent(provider)}&limit=${limit}`);
    if (unreadRequests.get(provider) === request && Array.isArray(result.unreadIds) && result.unreadIds.every(id => typeof id === 'string')) {
      const ids = [...new Set(result.unreadIds)];
      const readIds = localMailRead.ids(provider);
      unreadSnapshots.set(provider, ids);
      finish(ids.filter(id => !readIds.has(id)).length);
    } else {
      finish(null);
    }
    updateUnreadBadge();
    return result.messages || [];
  } catch (error) {
    finish(null);
    updateUnreadBadge();
    throw error;
  }
});

function updateUnreadBadge() {
  const badge = document.getElementById('inbox-count');
  const providers = ['google', 'google2', 'microsoft'].filter(providerConnected);
  const summary = unreadCounts.summary(providers);
  badge.hidden = summary.status === 'empty' || summary.status === 'pending' || (summary.status === 'ready' && summary.count === 0);
  const description = summary.status === 'error'
    ? 'Unread count unavailable. Refresh the daily brief to try again.'
    : `${summary.count} unread inbox message${summary.count === 1 ? '' : 's'} across connected mailboxes`;
  badge.textContent = summary.status === 'error' ? '!' : String(summary.count ?? '');
  badge.setAttribute('aria-label', description);
  badge.title = description;

  ['google', 'google2', 'microsoft'].forEach(provider => {
    const providerBadge = document.getElementById(`${provider}-unread`);
    const state = unreadCounts.summary(providerConnected(provider) ? [provider] : []);
    providerBadge.hidden = state.status === 'empty' || state.status === 'pending';
    const label = state.status === 'error'
      ? 'Unread count unavailable. Refresh this inbox to try again.'
      : `${state.count} unread inbox message${state.count === 1 ? '' : 's'}`;
    providerBadge.textContent = state.status === 'error' ? '!' : `${state.count ?? ''} unread`;
    providerBadge.setAttribute('aria-label', label);
    providerBadge.title = label;
  });
  const selected = unreadCounts.summary(providerConnected(selectedProvider) ? [selectedProvider] : []);
  document.getElementById('mark-all-read').disabled = selected.status !== 'ready' || selected.count === 0;
}

function updateMailStamp() {
  const stamp = document.getElementById('mail-updated');
  const at = mailCache.fetchedAt(selectedProvider);
  stamp.textContent = at && providerConnected(selectedProvider)
    ? `${providerName(selectedProvider)} updated ${formatAge(at)}`
    : '';
}

function appendShowMore(container, provider, shown) {
  const limit = mailCache.limit(provider);
  if (shown < limit || limit >= MAIL_MAX) return;
  const more = makeElement('button', 'button button-outline show-more', 'Show more messages');
  more.type = 'button';
  more.addEventListener('click', () => loadMailbox(provider, container, false, Math.min(limit + MAIL_PAGE_SIZE * 2, MAIL_MAX)));
  container.append(more);
}

async function loadMailbox(provider, container, force = false, limit = MAIL_PAGE_SIZE) {
  if (!providerConnected(provider)) {
    clearMailSelection();
    mailboxLoading = false;
    updateSelectionButton();
    startRequest(container);
    container.replaceChildren();
    renderMailboxState();
    updateMailStamp();
    container.append(makeElement('p', 'empty-note', providerConfigured(provider)
      ? 'Connect this mailbox to see recent messages.'
      : providerSetupMessage(provider)));
    return;
  }
  const isCurrent = startRequest(container);
  const cached = !force && mailCache.has(provider) && mailCache.limit(provider) >= limit;
  if (force) clearMailSelection();
  mailboxLoading = true;
  updateSelectionButton();
  if (!cached) setLoading(container, `Loading recent ${providerName(provider)} messages…`);
  try {
    const messages = await mailCache.get(provider, { force, limit });
    if (!isCurrent()) return;
    mailboxLoading = false;
    renderMailList(container, messages, 'No recent messages were found in this inbox.');
    appendShowMore(container, provider, messages.length);
    updateMailStamp();
  } catch (error) {
    if (!isCurrent()) return;
    mailboxLoading = false;
    clearMailSelection();
    setError(container, 'Messages', error, () => loadMailbox(provider, container, true));
  }
}

async function loadOverviewMail(force = false) {
  const container = document.getElementById('overview-emails');
  const providers = ['google', 'google2', 'microsoft'].filter(providerConnected);
  if (!providers.length) {
    container.replaceChildren();
    const row = makeElement('div', 'empty-mail');
    row.append(makeElement('p', '', 'Connect Gmail or Outlook to see recent messages here.'));
    const link = makeElement('button', 'text-button', 'Set up a mailbox →');
    link.type = 'button';
    link.addEventListener('click', () => showPage('settings'));
    row.append(link);
    container.append(row);
    return;
  }
  const isCurrent = startRequest(container);
  setLoading(container, 'Loading recent messages…');
  const results = await Promise.all(providers.map(async provider => {
    try {
      return await mailCache.get(provider, { force });
    } catch (error) {
      return [{ error: `${providerName(provider)}: ${friendlyError(error, 'Mail').message}` }];
    }
  }));
  if (!isCurrent()) return;
  const allMessages = results.flat();
  const errors = allMessages.filter(message => message.error);
  const messages = allMessages.filter(message => !message.error)
    .sort((a, b) => (Date.parse(b.received) || 0) - (Date.parse(a.received) || 0)).slice(0, 4);
  container.replaceChildren();
  if (messages.length) renderMailList(container, messages, '');
  errors.forEach(message => container.append(makeElement('p', 'inline-error-text', message.error)));
  if (!messages.length) container.append(makeElement('p', 'empty-note', 'No recent messages were found.'));
}

function renderTasks(containerId, compact) {
  const container = document.getElementById(containerId);
  const tasks = store.getTasks();
  container.replaceChildren();
  if (!tasks.length) {
    container.append(makeElement('p', 'empty-note', compact ? 'No study tasks yet.' : 'No tasks yet. Add your first one below.'));
    return;
  }
  tasks.forEach(task => {
    if (compact) {
      const label = makeElement('label', `task-row${task.done ? ' is-complete' : ''}`);
      const checkbox = document.createElement('input');
      checkbox.type = 'checkbox';
      checkbox.checked = task.done;
      checkbox.dataset.task = task.id;
      const copy = makeElement('span', 'task-copy');
      copy.append(makeElement('strong', '', task.label));
      label.append(checkbox, copy);
      container.append(label);
      return;
    }
    const row = makeElement('div', `task-row${task.done ? ' is-complete' : ''}`);
    row.dataset.taskRow = task.id;
    const checkbox = document.createElement('input');
    checkbox.type = 'checkbox';
    checkbox.checked = task.done;
    checkbox.dataset.task = task.id;
    checkbox.setAttribute('aria-label', `Mark done: ${task.label}`);
    const copy = makeElement('span', 'task-copy');
    copy.append(makeElement('strong', '', task.label));
    const actions = makeElement('span', 'task-actions');
    const edit = makeElement('button', 'text-button', 'Edit');
    edit.type = 'button';
    edit.dataset.taskEdit = task.id;
    edit.setAttribute('aria-label', `Edit task: ${task.label}`);
    const remove = makeElement('button', 'text-button', 'Delete');
    remove.type = 'button';
    remove.dataset.taskDelete = task.id;
    remove.setAttribute('aria-label', `Delete task: ${task.label}`);
    actions.append(edit, remove);
    row.append(checkbox, copy, actions);
    container.append(row);
  });
}

function beginTaskEdit(id) {
  const row = document.querySelector(`[data-task-row="${CSS.escape(id)}"]`);
  const task = store.getTasks().find(item => item.id === id);
  if (!row || !task) return;
  const form = makeElement('form', 'task-edit');
  const input = document.createElement('input');
  input.type = 'text';
  input.value = task.label;
  input.maxLength = 200;
  input.setAttribute('aria-label', 'Task name');
  const save = makeElement('button', 'button button-dark', 'Save');
  save.type = 'submit';
  const cancel = makeElement('button', 'button button-outline', 'Cancel');
  cancel.type = 'button';
  cancel.addEventListener('click', refreshTasks);
  form.addEventListener('submit', event => {
    event.preventDefault();
    store.updateTask(id, input.value);
    refreshTasks();
  });
  form.append(input, save, cancel);
  row.replaceChildren(form);
  input.focus();
  input.select();
}

function refreshTasks() {
  renderTasks('overview-study-tasks', true);
  renderTasks('study-page-tasks', false);
  updateProgress();
}

function updateProgress() {
  const tasks = store.getTasks();
  const count = tasks.filter(task => task.done).length;
  ['study-progress-label', 'study-progress-label-page'].forEach(id => {
    const node = document.getElementById(id);
    if (node) node.textContent = `${count} of ${tasks.length}`;
  });
  ['study-progress-bar', 'study-progress-bar-page'].forEach(id => {
    const node = document.getElementById(id);
    if (node) node.style.width = tasks.length ? `${count / tasks.length * 100}%` : '0%';
  });
}

function showPage(name) {
  if (name !== 'role' && location.hash.startsWith('#role/')) history.replaceState(null, '', location.pathname + location.search);
  const navName = name === 'role' ? 'career' : name;
  document.querySelectorAll('.page').forEach(page => page.classList.toggle('active', page.id === `page-${name}`));
  document.querySelectorAll('.nav-item[data-page]').forEach(item => {
    const active = item.dataset.page === navName;
    item.classList.toggle('active', active);
    if (active) item.setAttribute('aria-current', 'page'); else item.removeAttribute('aria-current');
  });
  const selected = document.querySelector(`.nav-item[data-page="${navName}"]`);
  document.getElementById('current-breadcrumb').textContent = selected ? selected.textContent.trim() : 'Daily brief';
  window.scrollTo({ top: 0, behavior: 'smooth' });
  if (name === 'inbox') {
    renderMailboxState();
    loadMailbox(selectedProvider, document.getElementById('all-emails'));
  }
  if (name === 'events') {
    selectedEventDay = jordanToday();
    eventsMonth = selectedEventDay.slice(0, 7);
    renderEvents();
    if (!eventsData && !eventsLoading) loadEvents();
    loadInstagramEvents();
  }
}

function saveText(key, value, statusId, message) {
  const status = document.getElementById(statusId);
  try {
    localStorage.setItem(key, value);
    status.textContent = message;
  } catch (error) {
    status.textContent = `Could not save on this device: ${error.message}`;
    status.classList.add('save-error');
    return;
  }
  window.setTimeout(() => { status.textContent = ''; status.classList.remove('save-error'); }, 3000);
}

document.querySelectorAll('.nav-item[data-page]').forEach(item => item.addEventListener('click', () => showPage(item.dataset.page)));
document.querySelectorAll('[data-go]').forEach(button => button.addEventListener('click', () => showPage(button.dataset.go)));
document.querySelectorAll('[data-overview-topic]').forEach(button => button.addEventListener('click', () => {
  selectedOverviewTopic = button.dataset.overviewTopic;
  loadBriefing(selectedOverviewTopic, document.getElementById('overview-news'), '[data-overview-topic]', button);
}));
document.querySelectorAll('[data-provider-select]').forEach(button => button.addEventListener('click', () => {
  if (button.dataset.providerSelect !== selectedProvider) clearMailSelection();
  selectedProvider = button.dataset.providerSelect;
  localStorage.setItem('daybook-selected-provider', selectedProvider);
  document.querySelectorAll('[data-provider-select]').forEach(tab => {
    tab.classList.toggle('selected', tab === button);
    tab.setAttribute('aria-pressed', String(tab === button));
  });
  renderMailboxState();
  updateUnreadBadge();
  loadMailbox(selectedProvider, document.getElementById('all-emails'));
}));

document.getElementById('refresh-brief').addEventListener('click', async () => {
  await Promise.all([
    refreshNewsViews(false, true),
    loadWeather(),
    loadOverviewMail(true)
  ]);
});
document.getElementById('refresh-topic').addEventListener('click', async event => {
  const button = event.currentTarget;
  button.disabled = true;
  try {
    const refresh = briefingSnapshots.refreshTopic(selectedOverviewTopic);
    await loadBriefing(selectedOverviewTopic, document.getElementById('overview-news'), '[data-overview-topic]', document.querySelector(`[data-overview-topic="${selectedOverviewTopic}"]`), false, refresh);
  } finally { button.disabled = false; }
});
document.getElementById('refresh-events').addEventListener('click', () => loadEvents(true));
document.getElementById('refresh-perigon-events').addEventListener('click', () => loadInstagramEvents());
document.getElementById('events-all').addEventListener('click', () => {
  selectedEventDay = '';
  renderEvents();
  document.getElementById('events-month').focus();
});
function changeEventsMonth(offset) {
  const [year, month] = eventsMonth.split('-').map(Number);
  eventsMonth = new Date(Date.UTC(year, month - 1 + offset, 1)).toISOString().slice(0, 7);
  selectedEventDay = '';
  renderEvents();
}
document.getElementById('events-prev').addEventListener('click', () => changeEventsMonth(-1));
document.getElementById('events-next').addEventListener('click', () => changeEventsMonth(1));
document.getElementById('refresh-mail').addEventListener('click', () => loadMailbox(selectedProvider, document.getElementById('all-emails'), true));
document.getElementById('mark-selected-read').addEventListener('click', async () => {
  if (!selectedMessages.size || mailboxLoading) return;
  const provider = selectedProvider;
  const status = document.getElementById('mark-read-status');
  try {
    localMailRead.markAll(provider, selectedMessages);
  } catch (error) {
    status.classList.add('save-error');
    status.textContent = `Could not save local read status: ${error.message}`;
    return;
  }
  const ids = unreadSnapshots.get(provider);
  if (ids) {
    const readIds = localMailRead.ids(provider);
    unreadCounts.start(provider)(ids.filter(id => !readIds.has(id)).length);
    updateUnreadBadge();
  }
  clearMailSelection();
  status.classList.remove('save-error');
  status.textContent = `Selected messages marked as read in Daybook only. ${providerName(provider)} is unchanged.`;
  await Promise.all([loadMailbox(provider, document.getElementById('all-emails')), loadOverviewMail()]);
});
document.getElementById('mark-all-read').addEventListener('click', async () => {
  const provider = selectedProvider;
  const ids = unreadSnapshots.get(provider);
  const status = document.getElementById('mark-read-status');
  if (!ids) return;
  try {
    localMailRead.markAll(provider, ids);
    unreadCounts.start(provider)(0);
    updateUnreadBadge();
    clearMailSelection();
    status.classList.remove('save-error');
    status.textContent = `Marked as read in Daybook only. ${providerName(provider)} is unchanged.`;
    await Promise.all([loadMailbox(provider, document.getElementById('all-emails')), loadOverviewMail()]);
  } catch (error) {
    status.classList.add('save-error');
    status.textContent = `Could not save local read status: ${error.message}`;
  }
});

document.addEventListener('change', event => {
  if (event.target.matches('[data-task]')) {
    store.toggleTask(event.target.dataset.task, event.target.checked);
    refreshTasks();
  }
});

document.addEventListener('click', event => {
  const edit = event.target.closest('[data-task-edit]');
  if (edit) beginTaskEdit(edit.dataset.taskEdit);
  const remove = event.target.closest('[data-task-delete]');
  if (remove) {
    store.removeTask(remove.dataset.taskDelete);
    refreshTasks();
  }
});

document.getElementById('task-add-form').addEventListener('submit', event => {
  event.preventDefault();
  const input = document.getElementById('task-add-input');
  store.addTask(input.value);
  input.value = '';
  refreshTasks();
  input.focus();
});

function setStatus(id, message, isError = false) {
  const node = document.getElementById(id);
  node.textContent = message;
  node.classList.toggle('save-error', isError);
}

document.getElementById('location-form').addEventListener('submit', async event => {
  event.preventDefault();
  const query = document.getElementById('location-query').value.trim();
  const results = document.getElementById('location-results');
  results.replaceChildren();
  if (query.length < 2) {
    setStatus('location-status', 'Enter at least two characters.', true);
    return;
  }
  setStatus('location-status', 'Searching…');
  try {
    const { results: places } = await requestJson(`/api/geocode?q=${encodeURIComponent(query)}`);
    if (!places.length) {
      setStatus('location-status', 'No places matched that search.', true);
      return;
    }
    setStatus('location-status', 'Choose a place:');
    places.forEach(place => {
      const button = makeElement('button', 'location-option', [place.name, place.region, place.country].filter(Boolean).join(', '));
      button.type = 'button';
      button.addEventListener('click', () => {
        store.setLocation({ name: place.name, region: place.country || place.region, latitude: place.latitude, longitude: place.longitude });
        results.replaceChildren();
        updateLocationLabels();
        setStatus('location-status', `Weather location set to ${place.name}.`);
        loadWeather();
      });
      results.append(button);
    });
  } catch (error) {
    setStatus('location-status', friendlyError(error, 'Place search').message, true);
  }
});

document.getElementById('location-reset').addEventListener('click', () => {
  store.setLocation({ name: 'Amman', region: 'Jordan', latitude: 31.9539, longitude: 35.9106 });
  updateLocationLabels();
  setStatus('location-status', 'Weather location reset to Amman, Jordan.');
  loadWeather();
});

let jobResults = [];
let jobFailures = [];
let jobHasExperience = false;
let jobDisplayLimit = 30;
let careerScanId = '';
let careerScanStatus = 'idle';
let careerScanMessage = '';
let careerScanError = '';
let careerPollInFlight = false;
let careerStartQueue = Promise.resolve();

const ROLE_BLOCKS = {
  tailored: { title: 'Tailored CV', button: 'Rewrite my CV for this role', rows: 18 },
  cover: { title: 'Cover note', button: 'Draft a cover note', rows: 10 },
  answers: { title: 'Application answers', button: 'Draft answers to common questions', rows: 12 },
  interview: { title: 'Interview preparation', button: 'Prepare likely questions and talking points', rows: 14 },
  custom: { title: 'Answer a specific question', button: 'Draft an answer', rows: 7 }
};
let roleState = null;
const roleDraftKey = id => `daybook.careerRole.${id}`;

function saveRoleDrafts() {
  if (!roleState) return;
  const s = roleState;
  try {
    localStorage.setItem(roleDraftKey(s.job.id), JSON.stringify({
      tailored: s.tailored, cover: s.cover, answers: s.answers, interview: s.interview, custom: s.custom,
      customQuestion: s.customQuestion, model: s.model, confirmed: [...s.confirmed]
    }));
  } catch { /* storage full or unavailable: drafts stay in memory */ }
}

function appendHighlighted(parent, text, present, missing) {
  const terms = [...present, ...missing].sort((a, b) => b.length - a.length);
  if (!terms.length) { parent.textContent = text; return; }
  const escaped = terms.map(term => term.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'));
  const pattern = new RegExp(`(?<![a-z0-9])(${escaped.join('|')})(?![a-z0-9])`, 'gi');
  let last = 0;
  for (const match of text.matchAll(pattern)) {
    if (match.index > last) parent.append(text.slice(last, match.index));
    parent.append(makeElement('mark', present.includes(match[0].toLowerCase()) ? 'kw-present' : 'kw-missing', match[0]));
    last = match.index + match[0].length;
  }
  parent.append(text.slice(last));
}

function renderRoleBlock(kind) {
  const s = roleState;
  const config = ROLE_BLOCKS[kind];
  const box = s.blocks[kind];
  box.replaceChildren();
  box.append(makeElement('h3', '', config.title));
  if (kind === 'custom') {
    const input = document.createElement('input');
    input.type = 'text';
    input.maxLength = 600;
    input.placeholder = 'Paste the application question here';
    input.value = s.customQuestion;
    input.setAttribute('aria-label', 'Application question');
    input.addEventListener('input', () => { s.customQuestion = input.value; saveRoleDrafts(); });
    box.append(input);
  }
  const run = makeElement('button', 'text-button', s[kind] ? 'Generate again' : config.button);
  run.type = 'button';
  run.disabled = s.busy.has(kind) || !s.data?.models?.length;
  run.addEventListener('click', () => generateRole(kind));
  box.append(run);
  if (s.busy.has(kind)) box.append(makeElement('p', 'news-meta', 'Working… a local model can take a few minutes.'));
  if (s.errors[kind]) box.append(makeElement('p', 'inline-error-text', s.errors[kind]));
  (s.warnings[kind] || []).forEach(text => box.append(makeElement('p', 'inline-error-text', text)));
  if (s[kind]) {
    if (kind === 'tailored') {
      const original = new Set(document.getElementById('experience').value.split(/\r?\n/).map(line => line.trim()).filter(Boolean));
      const changed = s.tailored.split(/\r?\n/).filter(line => line.trim() && !original.has(line.trim())).length;
      box.append(makeElement('p', 'news-meta', `${changed} line(s) differ from your saved CV.`));
    }
    const area = document.createElement('textarea');
    area.rows = config.rows;
    area.value = s[kind];
    area.setAttribute('aria-label', config.title);
    area.addEventListener('input', () => { s[kind] = area.value; saveRoleDrafts(); });
    box.append(area);
    const copy = makeElement('button', 'text-button', 'Copy');
    copy.type = 'button';
    copy.addEventListener('click', () => navigator.clipboard?.writeText(s[kind]));
    box.append(copy);
    if (kind === 'tailored') {
      const save = makeElement('button', 'text-button', 'Download .txt');
      save.type = 'button';
      save.addEventListener('click', () => {
        const url = URL.createObjectURL(new Blob([s.tailored], { type: 'text/plain;charset=utf-8' }));
        const link = document.createElement('a');
        link.href = url;
        link.download = `CV - ${(s.job.company || 'role').replace(/[^\w ]+/g, '')}.txt`;
        link.click();
        URL.revokeObjectURL(url);
      });
      box.append(save);
    }
  }
}

async function generateRole(kind) {
  const s = roleState;
  if (!s || s.busy.has(kind)) return;
  s.busy.add(kind);
  s.errors[kind] = '';
  renderRoleBlock(kind);
  try {
    const body = { url: s.job.url, mode: kind === 'tailored' ? 'rewrite' : 'draft', kind, confirmed: [...s.confirmed], model: s.model || undefined };
    if (kind === 'custom') body.question = s.customQuestion;
    const result = await requestJson('/api/career-tailor', { method: 'POST', body });
    s[kind] = result.text ?? result.tailored ?? '';
    s.warnings[kind] = result.warnings || [];
    saveRoleDrafts();
  } catch (error) {
    s.errors[kind] = error.message;
  } finally {
    s.busy.delete(kind);
    if (roleState === s) renderRoleBlock(kind);
  }
}

function renderRolePage() {
  const s = roleState;
  const root = document.getElementById('role-detail');
  root.replaceChildren();
  const job = s.job;
  root.append(makeElement('h1', '', job.title || 'Untitled role'));
  const meta = [job.company, job.location || (job.regions.includes('worldwide') ? 'Remote worldwide' : ''), job.source, formatDate(job.published), `Match ${Math.round(job.aiScore * 100)}%`].filter(Boolean).join(' · ');
  root.append(makeElement('p', 'news-meta', meta));
  const href = safeUrl(job.url);
  if (href) {
    const original = makeElement('a', '', 'Open the original posting ↗');
    original.href = href;
    original.target = '_blank';
    original.rel = 'noopener noreferrer';
    root.append(original);
  }
  if (!job.hasDescription) {
    root.append(makeElement('p', 'empty-note', 'No posting description was found for this role, so the CV and answers cannot be tailored to it. Open the original posting to read it.'));
    return;
  }
  if (s.loading) { root.append(makeElement('p', 'news-meta', 'Retrieving the job description…')); return; }
  if (s.loadError) { root.append(makeElement('p', 'inline-error-text', s.loadError)); return; }
  const data = s.data;
  root.append(makeElement('p', 'source-note', 'Everything below runs on this computer. Drafts reuse only what your CV already says; confirm any missing skill you genuinely have, and review everything before sending it.'));
  root.append(makeElement('h2', '', 'Job description'));
  root.append(makeElement('p', 'news-meta', `Highlighted: green = already in your CV, orange = missing from your CV. Posting text from ${job.descriptionFrom || job.source}.`));
  const description = makeElement('div', 'role-description');
  appendHighlighted(description, data.description || '', data.present, data.missing);
  root.append(description);
  if (data.missing.length) {
    root.append(makeElement('h2', '', 'Skills missing from your CV'));
    root.append(makeElement('p', 'news-meta', 'Tick the ones you genuinely have experience with. Only ticked skills may be added to your CV and answers.'));
    data.missing.forEach(term => {
      const label = makeElement('label', 'tailor-option');
      const box = document.createElement('input');
      box.type = 'checkbox';
      box.checked = s.confirmed.has(term);
      box.addEventListener('change', () => { if (box.checked) s.confirmed.add(term); else s.confirmed.delete(term); saveRoleDrafts(); });
      label.append(box, document.createTextNode(` ${term}`));
      root.append(label);
    });
  }
  if (data.models.length) {
    const row = makeElement('div', 'tailor-controls');
    row.append(makeElement('span', 'news-meta', 'Local model:'));
    const select = document.createElement('select');
    data.models.forEach(name => select.append(new Option(name, name)));
    select.value = data.models.includes(s.model) ? s.model : data.models[0];
    s.model = select.value;
    select.addEventListener('change', () => { s.model = select.value; saveRoleDrafts(); });
    row.append(select);
    root.append(row);
  } else {
    root.append(makeElement('p', 'inline-error-text', 'No local chat model is installed, so nothing can be drafted yet. Run: ollama pull qwen2.5:7b-instruct'));
  }
  s.blocks = {};
  Object.keys(ROLE_BLOCKS).forEach(kind => {
    s.blocks[kind] = makeElement('section', 'role-block');
    root.append(s.blocks[kind]);
    renderRoleBlock(kind);
  });
}

async function showRole(id) {
  const job = jobResults.find(item => item.id === id);
  if (!job) { showPage('career'); return; }
  let saved = {};
  try { saved = JSON.parse(localStorage.getItem(roleDraftKey(id)) || '{}'); } catch { saved = {}; }
  const s = roleState = {
    job, data: null, loading: job.hasDescription, loadError: '', blocks: {}, busy: new Set(), errors: {}, warnings: {},
    confirmed: new Set(Array.isArray(saved.confirmed) ? saved.confirmed : []), model: saved.model || '',
    tailored: saved.tailored || '', cover: saved.cover || '', answers: saved.answers || '', interview: saved.interview || '',
    custom: saved.custom || '', customQuestion: saved.customQuestion || ''
  };
  showPage('role');
  renderRolePage();
  if (!job.hasDescription) return;
  try {
    s.data = await requestJson('/api/career-tailor', { method: 'POST', body: { url: job.url, mode: 'gaps' } });
  } catch (error) {
    s.loadError = `Could not retrieve this role: ${error.message}`;
  } finally {
    s.loading = false;
    if (roleState === s) renderRolePage();
  }
}

function routeFromHash() {
  const match = /^#role\/([a-f0-9]{12})$/.exec(location.hash);
  if (match) { showRole(match[1]); return; }
  if (document.getElementById('page-role').classList.contains('active')) {
    roleState = null;
    showPage('career');
  }
}
window.addEventListener('hashchange', routeFromHash);
document.getElementById('role-back').addEventListener('click', () => { location.hash = ''; });

function renderJobs() {
  const container = document.getElementById('job-results');
  container.replaceChildren();
  const region = document.getElementById('job-region').value || 'all';
  const eligible = jobResults.filter(job => (!job.expiry || job.expiry * 1000 > Date.now()) &&
    Array.isArray(job.regions) && (region === 'all' ? job.regions.length : job.regions.includes(region)));
  const matched = eligible.filter(job => !job.nearMiss);
  const nearMisses = eligible.filter(job => job.nearMiss);
  const jobs = matched.slice(0, jobDisplayLimit);
  if (careerScanMessage) container.append(makeElement('p', 'source-note', careerScanMessage));
  if (careerScanError) container.append(makeElement('p', 'inline-error-text', careerScanError));
  if (jobFailures.length) container.append(makeElement('p', 'inline-error-text', `Some sources failed (${jobFailures.join(', ')}), so results may be incomplete. Try again.`));
  if (!jobHasExperience) {
    container.append(makeElement('p', 'empty-note', 'Add and save your CV to start finding roles.'));
  } else if (!jobs.length) {
    container.append(makeElement('p', 'empty-note', careerScanStatus === 'scanning'
      ? 'Screened roles will appear here as they are found.'
      : 'No screened roles found in this location. Try again later.'));
  } else {
    container.append(makeElement('p', 'source-note', 'Screened and ordered by local AI similarity. Check the role and requirements; suitability is not guaranteed.'));
  }
  const appendJob = (job, nearMiss) => {
    const item = makeElement('article', 'news-item');
    const heading = makeElement('h3');
    const href = safeUrl(job.url);
    const link = makeElement('a', '', job.title || 'Untitled role');
    link.href = `#role/${job.id}`;
    heading.append(link);
    item.append(heading);
    const meta = [job.company, job.location || (job.regions.includes('worldwide') ? 'Remote worldwide' : ''), job.source, formatDate(job.published)].filter(Boolean).join(' · ');
    if (meta) item.append(makeElement('p', 'news-meta', meta));
    if (href) {
      const original = makeElement('a', 'news-meta', 'Original posting ↗');
      original.href = href;
      original.target = '_blank';
      original.rel = 'noopener noreferrer';
      item.append(original);
    }
    if (!job.hasDescription) item.append(makeElement('p', 'news-meta', (job.source === 'LinkedIn alert' ? 'Could not find this posting on the company site; screened on title, company and location only.' : 'Posting description was not provided by the source; screening used the title only.')));
    else if (job.descriptionTruncated) item.append(makeElement('p', 'news-meta', 'This posting is very long; matching used its first 100,000 characters.'));
    if (nearMiss) item.append(makeElement('p', 'news-meta', `Match score ${Math.round(job.aiScore * 100)}% (below the screening cut-off)`));
    container.append(item);
  };
  jobs.forEach(job => appendJob(job, false));
  if (matched.length > jobs.length) {
    const more = makeElement('button', 'text-button', `Show more roles (${matched.length - jobs.length} remaining)`);
    more.type = 'button';
    more.addEventListener('click', () => { jobDisplayLimit += 30; renderJobs(); });
    container.append(more);
  }
  if (jobHasExperience && nearMisses.length) {
    container.append(makeElement('h3', '', 'Closest near-misses'));
    container.append(makeElement('p', 'source-note', 'These did not pass screening. They are the closest roles found, shown so you can judge how far off they are.'));
    nearMisses.forEach(job => appendJob(job, true));
  }
  const notice = makeElement('p', 'tiny-note', 'Local AI screening is approximate and can miss relevant jobs or include unsuitable ones. Verify qualifications, location and work authorization. Sources and coverage are limited. ');
  const himalayas = makeElement('a', '', 'Himalayas');
  himalayas.href = 'https://himalayas.app/';
  himalayas.target = '_blank';
  himalayas.rel = 'noopener noreferrer';
  notice.append(himalayas);
  container.append(notice);
}

async function refreshCareerStatus() {
  const scanId = careerScanId;
  if (!scanId || careerPollInFlight || careerScanStatus === 'failed') return;
  careerPollInFlight = true;
  try {
    const result = await requestJson('/api/career-scan/status', { method: 'POST', body: { scanId } });
    if (scanId !== careerScanId) return;
    if (!Array.isArray(result.jobs) || !Array.isArray(result.warnings)) throw new Error('The career scan returned an invalid response.');
    jobResults = result.jobs;
    jobFailures = result.warnings;
    careerScanStatus = result.status;
    careerScanMessage = result.message || '';
    careerScanError = result.error ? `Background search stopped: ${result.error} Select Find roles to retry.` : '';
    renderJobs();
  } catch (error) {
    if (scanId !== careerScanId) return;
    careerScanError = `Could not check the background search: ${error.message}`;
    if (error.status === 400) careerScanStatus = 'failed';
    renderJobs();
  } finally { careerPollInFlight = false; }
}

async function searchJobs(saveKeywords = true) {
  const input = document.getElementById('job-keywords');
  const keywords = input.value.trim();
  const experience = document.getElementById('experience').value.trim();
  const container = document.getElementById('job-results');
  const isCurrent = startRequest(container);
  careerScanId = '';
  setStatus('job-status', '');
  setLoading(container, 'Starting background search…');
  try {
    if (saveKeywords) localStorage.setItem(storageKeys.jobKeywords, keywords);
    const region = document.getElementById('job-region').value || 'all';
    const request = careerStartQueue.then(() => requestJson('/api/career-scan', { method: 'POST', body: { cv: experience, preferences: keywords, region } }));
    careerStartQueue = request.catch(() => {});
    const result = await request;
    if (!isCurrent()) return;
    if (typeof result.scanId !== 'string' || (experience && !result.scanId)) throw new Error('The background search returned an invalid response.');
    careerScanId = result.scanId;
    jobHasExperience = Boolean(experience);
    jobResults = [];
    jobFailures = [];
    jobDisplayLimit = 30;
    careerScanStatus = experience ? 'scanning' : 'idle';
    careerScanMessage = experience ? 'Searching in the background.' : '';
    careerScanError = '';
    renderJobs();
    if (careerScanId) await refreshCareerStatus();
    return true;
  } catch (error) {
    if (!isCurrent()) return;
    setError(container, 'Role search', error, () => searchJobs());
    return false;
  }
}

document.getElementById('job-form').addEventListener('submit', event => {
  event.preventDefault();
  searchJobs();
});

document.getElementById('job-region').addEventListener('change', () => { jobDisplayLimit = 30; searchJobs(false); });
window.setInterval(refreshCareerStatus, 10000);

document.getElementById('cv-pdf').addEventListener('change', async event => {
  const input = event.currentTarget;
  const [file] = input.files;
  input.value = '';
  if (!file) return;
  const isCurrent = startRequest(input);
  const status = document.getElementById('cv-pdf-status');
  status.classList.remove('save-error');
  status.textContent = 'Reading PDF on this device…';
  try {
    const pdfjs = await import('/pdfjs/pdf.mjs');
    pdfjs.GlobalWorkerOptions.workerSrc = '/pdfjs/pdf.worker.mjs';
    const text = await extractPdfText(file, pdfjs);
    if (!isCurrent()) return;
    const experience = document.getElementById('experience');
    if (experience.value.trim() && !window.confirm('Replace your current CV notes with the extracted PDF text?')) {
      status.textContent = 'Existing CV notes were kept.';
      return;
    }
    experience.value = text;
    status.textContent = 'Text imported. Review it and select Save on this device.';
    searchJobs(false);
  } catch (error) {
    if (!isCurrent()) return;
    status.classList.add('save-error');
    status.textContent = `Could not import PDF: ${error.message}. Make sure dependencies are installed and the PDF is not password-protected.`;
  }
});

document.getElementById('career-form').addEventListener('submit', event => {
  event.preventDefault();
  try {
    localStorage.setItem(storageKeys.experience, document.getElementById('experience').value);
    localStorage.setItem(storageKeys.goals, document.getElementById('career-goals').value);
    document.getElementById('profile-save-status').textContent = 'Saved on this device';
    document.getElementById('profile-save-status').classList.remove('save-error');
    searchJobs(false);
  } catch (error) {
    document.getElementById('profile-save-status').textContent = `Could not save on this device: ${error.message}`;
    document.getElementById('profile-save-status').classList.add('save-error');
  }
});
document.getElementById('save-study-notes').addEventListener('click', () => saveText(storageKeys.notes, document.getElementById('study-notes').value, 'notes-save-status', 'Notes saved on this device'));

function loadStoredFields() {
  careerScanId = '';
  startRequest(document.getElementById('cv-pdf'));
  startRequest(document.getElementById('job-results'));
  document.getElementById('cv-pdf-status').textContent = '';
  document.getElementById('job-results').replaceChildren();
  document.getElementById('experience').value = store.getText(storageKeys.experience);
  document.getElementById('career-goals').value = store.getText(storageKeys.goals);
  document.getElementById('study-notes').value = store.getText(storageKeys.notes);
  document.getElementById('job-keywords').value = store.getText(storageKeys.jobKeywords);
}

document.getElementById('export-data').addEventListener('click', () => {
  const blob = new Blob([JSON.stringify(store.exportData(), null, 2)], { type: 'application/json' });
  const link = document.createElement('a');
  link.href = URL.createObjectURL(blob);
  link.download = `daybook-backup-${new Date().toISOString().slice(0, 10)}.json`;
  document.body.append(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(link.href), 1000);
  setStatus('data-status', 'Backup downloaded. It contains your notes, so keep it private.');
});

document.getElementById('import-data').addEventListener('change', async event => {
  const [file] = event.target.files;
  event.target.value = '';
  if (!file) return;
  try {
    if (file.size > 1_000_000) throw new Error('This file is too large to be a Daybook backup.');
    store.importData(JSON.parse(await file.text()));
    loadStoredFields();
    const careerUpdated = await searchJobs(false);
    refreshTasks();
    updateLocationLabels();
    loadWeather();
    setStatus('data-status', careerUpdated
      ? 'Backup imported. Notes, tasks, weather location and job keywords were replaced.'
      : 'Backup imported, but the background career search could not be updated. Close the local app.', !careerUpdated);
  } catch (error) {
    setStatus('data-status', `Could not import: ${error instanceof SyntaxError ? 'the file is not valid JSON.' : error.message}`, true);
  }
});

document.getElementById('clear-local-data').addEventListener('click', async () => {
  if (!window.confirm('Clear saved career notes, study notes, study tasks, weather location and job keywords from this browser? Mailbox tokens are kept.')) return;
  store.clearAll();
  loadStoredFields();
  if (!await searchJobs(false)) setStatus('data-status', 'Browser data was cleared, but the background career search could not be stopped. Close the local app.', true);
  refreshTasks();
  updateLocationLabels();
  loadWeather();
});

document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible') refreshLiveData();
});
window.setInterval(() => { if (document.visibilityState === 'visible') refreshLiveData(); }, NEWS_REFRESH_MS);

// News and weather refresh quietly in the background; mail stays once-per-session by design.
let lastLiveRefresh = Date.now();
function refreshLiveData() {
  if (Date.now() - lastLiveRefresh < NEWS_REFRESH_MS - 1000) return;
  lastLiveRefresh = Date.now();
  refreshNewsViews(true);
  loadWeather(true);
}

document.getElementById('today-date').textContent = new Intl.DateTimeFormat(undefined, { weekday: 'long', month: 'long', day: 'numeric' }).format(new Date()).toUpperCase();
loadStoredFields();
document.querySelectorAll('[data-provider-select]').forEach(tab => {
  const selected = tab.dataset.providerSelect === selectedProvider;
  tab.classList.toggle('selected', selected);
  tab.setAttribute('aria-pressed', String(selected));
});
document.querySelector('.nav-item[data-page="overview"]').setAttribute('aria-current', 'page');
if (location.hash.startsWith('#role/')) history.replaceState(null, '', location.pathname + location.search);
updateLocationLabels();
refreshTasks();
if (new URLSearchParams(window.location.search).get('connected') === '1') {
  window.history.replaceState({}, '', '/');
  showPage('settings');
}

async function initialize() {
  const status = loadStatus();
  loadInstagramEvents();
  searchJobs(false);
  const weather = loadWeather();
  const briefing = loadBriefing(selectedOverviewTopic, document.getElementById('overview-news'), '[data-overview-topic]', document.querySelector('[data-overview-topic="for-you"]'));
  loadEvents();
  loadPerigonSettings().catch(error => {
    const status = document.getElementById('perigon-status');
    status.textContent = `Could not load Perigon settings: ${error.message}`;
    status.classList.add('save-error');
  });
  await status;
  await Promise.all([weather, briefing, loadOverviewMail()]);
}

initialize();
