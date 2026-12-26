export const STORAGE_KEYS = {
  tasks: 'daybook-study-tasks',
  experience: 'daybook-career-experience',
  goals: 'daybook-career-goals',
  notes: 'daybook-study-notes',
  location: 'daybook-location',
  jobKeywords: 'daybook-job-keywords'
};

export const STARTER_TASKS = [
  { id: 'review', label: 'Review this week’s course materials', done: false },
  { id: 'discussion', label: 'Draft a note for the class discussion', done: false },
  { id: 'reflect', label: 'Write down one question to revisit', done: false }
];

export const DEFAULT_LOCATION = { name: 'Amman', region: 'Jordan', latitude: 31.9539, longitude: 35.9106 };
const MAX_TASKS = 100;
const MAX_LABEL = 200;
const MAX_TEXT = 50000;

function readJson(storage, key, fallback) {
  try {
    const stored = storage.getItem(key);
    return stored ? JSON.parse(stored) : fallback;
  } catch {
    return fallback;
  }
}

function cleanLabel(label) {
  return String(label ?? '').trim().slice(0, MAX_LABEL);
}

// Accepts the current [{id,label,done}] shape and the legacy array of checked starter IDs.
export function normalizeTasks(raw) {
  if (!Array.isArray(raw)) return STARTER_TASKS.map(task => ({ ...task }));
  if (raw.every(item => typeof item === 'string')) {
    return STARTER_TASKS.map(task => ({ ...task, done: raw.includes(task.id) }));
  }
  const seen = new Set();
  const tasks = [];
  for (const item of raw) {
    if (!item || typeof item !== 'object') continue;
    const label = cleanLabel(item.label);
    const id = String(item.id ?? '');
    if (!label || !id || seen.has(id)) continue;
    seen.add(id);
    tasks.push({ id, label, done: item.done === true });
    if (tasks.length >= MAX_TASKS) break;
  }
  return tasks;
}

export function normalizeLocation(raw) {
  if (!raw || typeof raw !== 'object') return { ...DEFAULT_LOCATION };
  const latitude = Number(raw.latitude);
  const longitude = Number(raw.longitude);
  const name = cleanLabel(raw.name);
  if (!name || !Number.isFinite(latitude) || !Number.isFinite(longitude)
    || latitude < -90 || latitude > 90 || longitude < -180 || longitude > 180) {
    return { ...DEFAULT_LOCATION };
  }
  return { name, region: cleanLabel(raw.region), latitude, longitude };
}

export function createStore(storage = globalThis.localStorage, makeId = () => `t${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`) {
  const saveTasks = tasks => storage.setItem(STORAGE_KEYS.tasks, JSON.stringify(tasks));
  return {
    getTasks() {
      return normalizeTasks(readJson(storage, STORAGE_KEYS.tasks, null));
    },
    addTask(label) {
      const clean = cleanLabel(label);
      const tasks = this.getTasks();
      if (!clean || tasks.length >= MAX_TASKS) return tasks;
      tasks.push({ id: makeId(), label: clean, done: false });
      saveTasks(tasks);
      return tasks;
    },
    updateTask(id, label) {
      const clean = cleanLabel(label);
      const tasks = this.getTasks();
      if (!clean) return tasks;
      const task = tasks.find(item => item.id === id);
      if (task) task.label = clean;
      saveTasks(tasks);
      return tasks;
    },
    toggleTask(id, done) {
      const tasks = this.getTasks();
      const task = tasks.find(item => item.id === id);
      if (task) task.done = Boolean(done);
      saveTasks(tasks);
      return tasks;
    },
    removeTask(id) {
      const tasks = this.getTasks().filter(item => item.id !== id);
      saveTasks(tasks);
      return tasks;
    },
    getLocation() {
      return normalizeLocation(readJson(storage, STORAGE_KEYS.location, null));
    },
    setLocation(location) {
      const clean = normalizeLocation(location);
      storage.setItem(STORAGE_KEYS.location, JSON.stringify(clean));
      return clean;
    },
    getText(key) {
      return storage.getItem(key) || '';
    },
    exportData(now = new Date()) {
      return {
        app: 'daybook',
        version: 1,
        exportedAt: now.toISOString(),
        data: {
          tasks: this.getTasks(),
          location: this.getLocation(),
          experience: this.getText(STORAGE_KEYS.experience),
          goals: this.getText(STORAGE_KEYS.goals),
          notes: this.getText(STORAGE_KEYS.notes),
          jobKeywords: this.getText(STORAGE_KEYS.jobKeywords)
        }
      };
    },
    // Validates the shape before writing anything so a wrong file never half-imports.
    importData(payload) {
      if (!payload || payload.app !== 'daybook' || payload.version !== 1 || typeof payload.data !== 'object' || !payload.data) {
        throw new Error('This file is not a Daybook export.');
      }
      const data = payload.data;
      const text = value => (typeof value === 'string' ? value.slice(0, MAX_TEXT) : '');
      saveTasks(normalizeTasks(data.tasks));
      storage.setItem(STORAGE_KEYS.location, JSON.stringify(normalizeLocation(data.location)));
      storage.setItem(STORAGE_KEYS.experience, text(data.experience));
      storage.setItem(STORAGE_KEYS.goals, text(data.goals));
      storage.setItem(STORAGE_KEYS.notes, text(data.notes));
      storage.setItem(STORAGE_KEYS.jobKeywords, text(data.jobKeywords).slice(0, 1000));
    },
    clearAll() {
      Object.values(STORAGE_KEYS).forEach(key => storage.removeItem(key));
    }
  };
}
