const storageKeys = {
  tasks: 'daybook-study-tasks',
  experience: 'daybook-career-experience',
  goals: 'daybook-career-goals',
  notes: 'daybook-study-notes'
};

const starterTasks = [
  { id: 'review', label: 'Review this week’s course materials' },
  { id: 'discussion', label: 'Draft a note for the class discussion' },
  { id: 'reflect', label: 'Write down one question to revisit' }
];
const topicLabels = { world: 'World', 'middle-east': 'Middle East', jordan: 'Jordan' };
let connectionStatus = {
  googleConnected: false,
  microsoftConnected: false,
  googleConfigured: false,
  googleClientSecretConfigured: false,
  microsoftConfigured: false
};
let selectedProvider = localStorage.getItem('daybook-selected-provider') || 'google';
let selectedOverviewTopic = 'world';
let selectedBriefingTopic = 'world';

function readStoredJson(key, fallback) {
  try {
    const stored = localStorage.getItem(key);
    return stored ? JSON.parse(stored) : fallback;
  } catch {
    return fallback;
  }
}

function makeElement(tag, className, text) {
  const element = document.createElement(tag);
  if (className) element.className = className;
  if (text !== undefined) element.textContent = text;
  return element;
}

async function requestJson(path) {
  const response = await fetch(path, { headers: { Accept: 'application/json' }, cache: 'no-store' });
  let data;
  try {
    data = await response.json();
  } catch {
    throw new Error(`The local service returned an unreadable response (${response.status}).`);
  }
  if (!response.ok) throw new Error(data.error || `Request failed (${response.status}).`);
  return data;
}

function setLoading(container, message) {
  container.replaceChildren(makeElement('p', 'loading-note', message));
}

function setError(container, message, retryAction) {
  container.replaceChildren();
  const box = makeElement('div', 'inline-error');
  box.append(makeElement('p', '', message));
  if (retryAction) {
    const retry = makeElement('button', 'text-button', 'Try again');
    retry.type = 'button';
    retry.addEventListener('click', retryAction);
    box.append(retry);
  }
  container.append(box);
}

function formatDate(value) {
  if (!value) return '';
  const dateValue = /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$/.exec(value);
  const parsed = dateValue
    ? new Date(`${dateValue[1]}-${dateValue[2]}-${dateValue[3]}T${dateValue[4]}:${dateValue[5]}:${dateValue[6]}Z`)
    : new Date(value);
  if (Number.isNaN(parsed.getTime())) return value;
  return new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' }).format(parsed);
}

function renderNews(container, articles, emptyMessage) {
  container.replaceChildren();
  if (!Array.isArray(articles) || articles.length === 0) {
    container.append(makeElement('p', 'empty-note', emptyMessage));
    return;
  }
  articles.forEach(article => {
    const item = makeElement('article', 'news-item');
    const heading = makeElement('h3');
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
    item.append(heading);
    if (article.summary) item.append(makeElement('p', 'news-summary', article.summary));
    const meta = [article.source, formatDate(article.published)].filter(Boolean).join(' · ');
    if (meta) item.append(makeElement('p', 'news-meta', meta));
    container.append(item);
  });
}

async function loadBriefing(topic, container, buttonSelector, currentButton, labelId) {
  if (currentButton) {
    document.querySelectorAll(buttonSelector).forEach(button => button.classList.toggle('selected', button === currentButton));
  }
  setLoading(container, `Loading ${topicLabels[topic]} headlines…`);
  if (labelId) {
    document.getElementById(labelId).textContent = `${topicLabels[topic].toUpperCase()} HEADLINES`;
    document.getElementById('briefing-source').textContent = topic === 'jordan' ? 'Jordan News' : 'BBC News';
  }
  try {
    const result = await requestJson(`/api/briefing?topic=${encodeURIComponent(topic)}`);
    renderNews(container, result.articles, 'No recent headlines were returned for this topic.');
  } catch (error) {
    setError(container, `Headlines could not be loaded: ${error.message}`, () => loadBriefing(topic, container, buttonSelector, currentButton, labelId));
  }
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

async function loadWeather() {
  const container = document.getElementById('weather-content');
  setLoading(container, 'Loading local forecast…');
  try {
    const result = await requestJson('/api/weather');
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
    setError(container, `Weather could not be loaded: ${error.message}`, loadWeather);
  }
}

function renderMailList(container, messages, emptyMessage) {
  container.replaceChildren();
  if (!Array.isArray(messages) || messages.length === 0) {
    container.append(makeElement('p', 'empty-note', emptyMessage));
    return;
  }
  messages.forEach(message => {
    const row = makeElement('article', 'mail-row');
    const sender = makeElement('div', 'mail-sender', message.from || 'Unknown sender');
    const body = makeElement('div', 'mail-summary');
    body.append(makeElement('strong', '', message.subject || '(no subject)'), makeElement('p', '', message.preview || 'No preview available.'));
    const meta = makeElement('div', 'mail-meta');
    meta.append(makeElement('span', '', message.provider || ''), makeElement('time', '', formatDate(message.received)));
    row.append(sender, body, meta);
    if (message.url) {
      try {
        const url = new URL(message.url);
        if (['https:', 'http:'].includes(url.protocol)) {
          row.tabIndex = 0;
          row.setAttribute('role', 'link');
          row.setAttribute('aria-label', `Open email: ${message.subject || 'no subject'}`);
          row.addEventListener('click', event => {
            if (event.target.closest('a')) return;
            window.open(url.href, '_blank', 'noopener,noreferrer');
          });
          row.addEventListener('keydown', event => {
            if (event.key === 'Enter' || event.key === ' ') {
              event.preventDefault();
              window.open(url.href, '_blank', 'noopener,noreferrer');
            }
          });
        }
      } catch {
        // A missing or malformed message link leaves the preview readable.
      }
    }
    container.append(row);
  });
}

function providerConnected(provider) {
  return provider === 'google' ? connectionStatus.googleConnected : connectionStatus.microsoftConnected;
}

function providerConfigured(provider) {
  return provider === 'google'
    ? connectionStatus.googleConfigured && connectionStatus.googleClientSecretConfigured
    : connectionStatus.microsoftConfigured;
}

function providerName(provider) {
  return provider === 'google' ? 'Gmail' : 'Outlook';
}

function providerSetupMessage(provider) {
  if (provider === 'google') {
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
  const count = Number(connectionStatus.googleConnected) + Number(connectionStatus.microsoftConnected);
  const status = document.getElementById('connection-status');
  status.innerHTML = '';
  const indicator = makeElement('i');
  status.append(indicator, document.createTextNode(count ? `${count} mailbox${count > 1 ? 'es' : ''} connected` : 'Local app · no mailbox connected'));
  indicator.className = count ? 'connected' : '';
  document.getElementById('inbox-count').hidden = count === 0;

  ['google', 'microsoft'].forEach(provider => {
    const label = provider === 'google' ? 'google' : 'microsoft';
    const state = document.getElementById(`${label}-connection`);
    const connect = document.getElementById(`${label}-connect`);
    const disconnect = document.getElementById(`${label}-disconnect`);
    disconnect.hidden = !providerConnected(provider);
    if (providerConnected(provider)) {
      state.textContent = 'Connected · read-only';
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
  const label = provider === 'google' ? 'google' : 'microsoft';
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
    await loadStatus();
    status.textContent = `${providerName(provider)} disconnected on this device. Revoke Daybook separately in your account settings to remove its authorization.`;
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

async function loadMailbox(provider, container) {
  if (!providerConnected(provider)) {
    container.replaceChildren();
    renderMailboxState();
    container.append(makeElement('p', 'empty-note', providerConfigured(provider)
      ? 'Connect this mailbox to see recent messages.'
      : providerSetupMessage(provider)));
    return;
  }
  setLoading(container, `Loading recent ${providerName(provider)} messages…`);
  try {
    const result = await requestJson(`/api/messages?provider=${encodeURIComponent(provider)}`);
    renderMailList(container, result.messages, 'No recent messages were found in this inbox.');
  } catch (error) {
    setError(container, `Messages could not be loaded: ${error.message}`, () => loadMailbox(provider, container));
  }
}

async function loadOverviewMail() {
  const container = document.getElementById('overview-emails');
  const providers = ['google', 'microsoft'].filter(providerConnected);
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
  setLoading(container, 'Loading recent messages…');
  const results = await Promise.all(providers.map(async provider => {
    try {
      const result = await requestJson(`/api/messages?provider=${encodeURIComponent(provider)}`);
      return result.messages || [];
    } catch (error) {
      return [{ error: `${providerName(provider)}: ${error.message}` }];
    }
  }));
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
  const checkedTasks = readStoredJson(storageKeys.tasks, []);
  container.replaceChildren();
  starterTasks.forEach(task => {
    const label = makeElement('label', `task-row${checkedTasks.includes(task.id) ? ' is-complete' : ''}`);
    const checkbox = document.createElement('input');
    checkbox.type = 'checkbox';
    checkbox.checked = checkedTasks.includes(task.id);
    checkbox.dataset.task = task.id;
    const copy = makeElement('span', 'task-copy');
    copy.append(makeElement('strong', '', task.label));
    if (!compact) copy.append(makeElement('small', '', 'Example study task'));
    label.append(checkbox, copy);
    container.append(label);
  });
}

function updateProgress() {
  const checked = readStoredJson(storageKeys.tasks, []);
  const count = starterTasks.filter(task => checked.includes(task.id)).length;
  ['study-progress-label', 'study-progress-label-page'].forEach(id => {
    const node = document.getElementById(id);
    if (node) node.textContent = `${count} of ${starterTasks.length}`;
  });
  ['study-progress-bar', 'study-progress-bar-page'].forEach(id => {
    const node = document.getElementById(id);
    if (node) node.style.width = `${count / starterTasks.length * 100}%`;
  });
}

function showPage(name) {
  document.querySelectorAll('.page').forEach(page => page.classList.toggle('active', page.id === `page-${name}`));
  document.querySelectorAll('.nav-item[data-page]').forEach(item => item.classList.toggle('active', item.dataset.page === name));
  const selected = document.querySelector(`.nav-item[data-page="${name}"]`);
  document.getElementById('current-breadcrumb').textContent = selected ? selected.textContent.trim() : 'Daily brief';
  window.scrollTo({ top: 0, behavior: 'smooth' });
  if (name === 'inbox') {
    renderMailboxState();
    loadMailbox(selectedProvider, document.getElementById('all-emails'));
  }
  if (name === 'briefing') loadBriefing(selectedBriefingTopic, document.getElementById('briefing-news'), '[data-briefing-topic]', null, 'briefing-label');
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
document.querySelectorAll('[data-briefing-topic]').forEach(button => button.addEventListener('click', () => {
  selectedBriefingTopic = button.dataset.briefingTopic;
  loadBriefing(selectedBriefingTopic, document.getElementById('briefing-news'), '[data-briefing-topic]', button, 'briefing-label');
}));
document.querySelectorAll('[data-provider-select]').forEach(button => button.addEventListener('click', () => {
  selectedProvider = button.dataset.providerSelect;
  localStorage.setItem('daybook-selected-provider', selectedProvider);
  document.querySelectorAll('[data-provider-select]').forEach(tab => tab.classList.toggle('selected', tab === button));
  renderMailboxState();
  loadMailbox(selectedProvider, document.getElementById('all-emails'));
}));

document.getElementById('refresh-brief').addEventListener('click', async () => {
  await Promise.all([
    loadBriefing(selectedOverviewTopic, document.getElementById('overview-news'), '[data-overview-topic]', document.querySelector(`[data-overview-topic="${selectedOverviewTopic}"]`)),
    loadWeather(),
    loadOverviewMail()
  ]);
});
document.getElementById('refresh-news').addEventListener('click', () => loadBriefing(selectedBriefingTopic, document.getElementById('briefing-news'), '[data-briefing-topic]', document.querySelector(`[data-briefing-topic="${selectedBriefingTopic}"]`), 'briefing-label'));
document.getElementById('refresh-mail').addEventListener('click', () => loadMailbox(selectedProvider, document.getElementById('all-emails')));

document.addEventListener('change', event => {
  if (event.target.matches('[data-task]')) {
    const checked = readStoredJson(storageKeys.tasks, []);
    const next = event.target.checked
      ? [...new Set([...checked, event.target.dataset.task])]
      : checked.filter(id => id !== event.target.dataset.task);
    localStorage.setItem(storageKeys.tasks, JSON.stringify(next));
    renderTasks('overview-study-tasks', true);
    renderTasks('study-page-tasks', false);
    updateProgress();
  }
});

document.getElementById('career-form').addEventListener('submit', event => {
  event.preventDefault();
  try {
    localStorage.setItem(storageKeys.experience, document.getElementById('experience').value);
    localStorage.setItem(storageKeys.goals, document.getElementById('career-goals').value);
    document.getElementById('profile-save-status').textContent = 'Saved on this device';
  } catch (error) {
    document.getElementById('profile-save-status').textContent = `Could not save on this device: ${error.message}`;
    document.getElementById('profile-save-status').classList.add('save-error');
  }
});
document.getElementById('save-study-notes').addEventListener('click', () => saveText(storageKeys.notes, document.getElementById('study-notes').value, 'notes-save-status', 'Notes saved on this device'));

document.getElementById('clear-local-data').addEventListener('click', () => {
  if (!window.confirm('Clear saved career notes, study notes, and study progress from this browser? Mailbox tokens are kept.')) return;
  Object.values(storageKeys).forEach(key => localStorage.removeItem(key));
  document.getElementById('experience').value = '';
  document.getElementById('career-goals').value = '';
  document.getElementById('study-notes').value = '';
  renderTasks('overview-study-tasks', true);
  renderTasks('study-page-tasks', false);
  updateProgress();
});

document.getElementById('today-date').textContent = new Intl.DateTimeFormat(undefined, { weekday: 'long', month: 'long', day: 'numeric' }).format(new Date()).toUpperCase();
document.getElementById('experience').value = localStorage.getItem(storageKeys.experience) || '';
document.getElementById('career-goals').value = localStorage.getItem(storageKeys.goals) || '';
document.getElementById('study-notes').value = localStorage.getItem(storageKeys.notes) || '';
document.querySelectorAll('[data-provider-select]').forEach(tab => tab.classList.toggle('selected', tab.dataset.providerSelect === selectedProvider));
renderTasks('overview-study-tasks', true);
renderTasks('study-page-tasks', false);
updateProgress();
if (new URLSearchParams(window.location.search).get('connected') === '1') {
  window.history.replaceState({}, '', '/');
  showPage('settings');
}

async function initialize() {
  await loadStatus();
  await loadWeather();
  await loadBriefing(selectedOverviewTopic, document.getElementById('overview-news'), '[data-overview-topic]', document.querySelector('[data-overview-topic="world"]'));
  await loadOverviewMail();
}

initialize();
