export const EVENT_SOURCES = [
  'eTathkara', 'Platinumlist', 'Wherepicks Amman', 'Wherepicks Jordan', 'Wherepicks concerts',
  'Plan Jordan', 'Jo Vibe', 'Jordan Football Association', 'Tzkrti', 'Eventbrite', 'BOOK@'
];

export async function loadEventSources(requestSource, onUpdate, sources = EVENT_SOURCES, previousSources = new Map()) {
  const results = Array.from({ length: sources.length });
  function snapshot() {
    const events = [];
    const sourceResults = new Map();
    const unavailable = new Set();
    const urls = new Set();
    const titles = new Set();
    let completed = 0;
    let successful = 0;
    results.forEach((result, index) => {
      if (result) {
        completed++;
        if (result.failed) unavailable.add(sources[index]);
        else successful++;
      }
      const value = result && !result.failed ? result.value : previousSources.get(sources[index]);
      if (!value) return;
      sourceResults.set(sources[index], value);
      value.unavailable.forEach(name => unavailable.add(name));
      value.events.forEach(event => {
        const titleKey = (event.title || '').replace(/[^\p{L}\p{N}]/gu, '').toLowerCase() + '|' + event.startDate;
        if (urls.has(event.url) || titles.has(titleKey)) return;
        urls.add(event.url);
        titles.add(titleKey);
        events.push(event);
      });
    });
    return { events, sourceResults, unavailable: [...unavailable], completed, successful, total: sources.length };
  }
  await Promise.all(sources.map(async (source, index) => {
    try {
      const value = await requestSource(source);
      if (!value || !Array.isArray(value.events) || !Array.isArray(value.unavailable)
        || value.unavailable.some(name => typeof name !== 'string')
        || value.events.some(event => !event || ['title', 'url', 'startDate', 'endDate']
          .some(field => typeof event[field] !== 'string' || !event[field]))) {
        throw new Error('Invalid event source response.');
      }
      results[index] = { value };
    } catch (error) {
      results[index] = { failed: true };
    }
    onUpdate(snapshot());
  }));
  return snapshot();
}

export function jordanToday(now = new Date()) {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Amman', year: 'numeric', month: '2-digit', day: '2-digit'
  }).formatToParts(now);
  const value = type => parts.find(part => part.type === type).value;
  return `${value('year')}-${value('month')}-${value('day')}`;
}

export function monthDays(year, month) {
  const first = new Date(Date.UTC(year, month, 1));
  const last = new Date(Date.UTC(year, month + 1, 0)).getUTCDate();
  return {
    leading: first.getUTCDay(),
    days: Array.from({ length: last }, (_, index) =>
      new Date(Date.UTC(year, month, index + 1)).toISOString().slice(0, 10))
  };
}

export function upcomingEventsForMonth(events, year, month, today) {
  const { days } = monthDays(year, month);
  return events.filter(event =>
    event.startDate <= days.at(-1) && event.endDate >= days[0] && event.endDate >= today
  ).sort((a, b) => Number(a.startDate < today) - Number(b.startDate < today)
    || a.startDate.localeCompare(b.startDate) || a.title.localeCompare(b.title));
}

export function calendarEventsForMonth(events, saved, year, month, today) {
  const prefix = `${year}-${String(month + 1).padStart(2, '0')}-`;
  const manual = saved.filter(entry => entry.date.startsWith(prefix)).map(entry => ({
    title: entry.title, url: entry.url, startDate: entry.date, endDate: entry.date,
    source: 'Instagram via Perigon · Date chosen by you · Verify details', perigonCalendar: true
  }));
  return [...upcomingEventsForMonth(events, year, month, today), ...manual]
    .sort((a, b) => Number(a.startDate < today) - Number(b.startDate < today)
      || a.startDate.localeCompare(b.startDate) || a.title.localeCompare(b.title));
}
