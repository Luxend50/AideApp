const DISCARDED_KEY = 'daybook-perigon-discarded';
const CALENDAR_KEY = 'daybook-perigon-calendar';

function isCalendarDate(value) {
  if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(value) || value.startsWith('0000-')) return false;
  const date = new Date(`${value}T00:00:00Z`);
  return !Number.isNaN(date.getTime()) && date.toISOString().slice(0, 10) === value;
}

export function createPerigonCalendar(storage = globalThis.localStorage) {
  function list() {
    const raw = storage.getItem(CALENDAR_KEY);
    if (!raw) return [];
    const entries = JSON.parse(raw);
    if (!Array.isArray(entries) || entries.some(entry => !entry || typeof entry.url !== 'string'
      || typeof entry.title !== 'string' || !isCalendarDate(entry.date))) {
      throw new Error('Saved calendar entries are invalid.');
    }
    return entries;
  }
  return {
    list,
    add(url, title, date) {
      if (!url || !title || !isCalendarDate(date)) throw new Error('Choose a valid date for this entry.');
      const entries = list();
      if (!entries.some(entry => entry.url === url && entry.date === date)) {
        storage.setItem(CALENDAR_KEY, JSON.stringify([...entries, { url, title, date }]));
      }
    },
    remove(url, date) {
      storage.setItem(CALENDAR_KEY, JSON.stringify(list().filter(entry => entry.url !== url || entry.date !== date)));
    }
  };
}

export function perigonCategory(lead) {
  const text = `${lead.context || ''} ${lead.kind || ''}`.toLowerCase();
  if (/\b(concert|orchestra|music|recital)\b|حفلة|حفل|موسيقى/.test(text)) return 'Music and concerts';
  if (/\b(workshop|class|course)\b|ورشة|دورة/.test(text)) return 'Workshops and classes';
  if (/\b(exhibition|exhibit|gallery)\b|معرض/.test(text)) return 'Exhibitions';
  if (/\b(market|fair|bazaar)\b|بازار|سوق/.test(text)) return 'Markets and fairs';
  if (/\b(festival)\b|مهرجان/.test(text)) return 'Festivals';
  if (/\b(theatre|theater|show|performance|play)\b|مسرح/.test(text)) return 'Performances';
  return 'Other events';
}

export function groupPerigonLeads(entries) {
  const groups = new Map();
  for (const entry of entries) {
    const category = perigonCategory(entry.lead);
    if (!groups.has(category)) groups.set(category, []);
    groups.get(category).push(entry);
  }
  return new Map([...groups].sort(([a], [b]) =>
    Number(a === 'Other events') - Number(b === 'Other events') || a.localeCompare(b)));
}

export function perigonTitle(lead) {
  const context = typeof lead.context === 'string' ? lead.context.trim() : '';
  if (context) {
    return context.length > 100 ? `${context.slice(0, 97).trimEnd()}...` : context;
  }
  return String(lead.kind || 'Event').replace(/^possible\s+/i, '');
}

export function createPerigonDiscards(storage = globalThis.localStorage) {
  function read() {
    const raw = storage.getItem(DISCARDED_KEY);
    if (!raw) return [];
    const urls = JSON.parse(raw);
    if (!Array.isArray(urls) || urls.some(url => typeof url !== 'string')) throw new Error('Saved discarded entries are invalid.');
    return urls;
  }
  return {
    list: read,
    add(url) {
      const urls = read();
      if (!urls.includes(url)) storage.setItem(DISCARDED_KEY, JSON.stringify([...urls, url]));
    }
  };
}
