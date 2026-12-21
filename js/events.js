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
