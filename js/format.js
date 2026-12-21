export function formatDate(value, locale) {
  if (!value) return '';
  const compact = /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$/.exec(value);
  const parsed = compact
    ? new Date(`${compact[1]}-${compact[2]}-${compact[3]}T${compact[4]}:${compact[5]}:${compact[6]}Z`)
    : new Date(value);
  if (Number.isNaN(parsed.getTime())) return value;
  return new Intl.DateTimeFormat(locale, { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' }).format(parsed);
}

export function formatAge(timestamp, now = Date.now()) {
  const seconds = Math.max(0, Math.round((now - timestamp) / 1000));
  if (seconds < 45) return 'just now';
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) return `${minutes} min ago`;
  const hours = Math.round(minutes / 60);
  return `${hours} hr ago`;
}

// Turns an API error into a message plus, when useful, a place to fix it.
export function friendlyError(error, subject = 'This') {
  const status = error && typeof error.status === 'number' ? error.status : -1;
  const detail = (error && error.message) || 'Unknown error.';
  if (status === 0) {
    return { message: `${subject} could not be loaded because the local Daybook service is not reachable. Check that the server window is still running, then try again.`, settings: false };
  }
  if (status === 401 || status === 503) return { message: detail, settings: true };
  if (status === 429) return { message: `${subject} is being rate limited by the provider. Wait a minute, then try again.`, settings: false };
  if (status === 502 || status === 504) return { message: `${subject} could not be loaded because the provider did not respond cleanly (${detail}). Try again shortly.`, settings: false };
  return { message: `${subject} could not be loaded: ${detail}`, settings: false };
}
