const KEY = 'daybook-local-read-mail';

export function createLocalMailRead(storage) {
  function read() {
    const text = storage.getItem(KEY);
    if (!text) return {};
    const data = JSON.parse(text);
    if (!data || typeof data !== 'object' || Array.isArray(data)) throw new Error('Local read status is invalid.');
    return data;
  }
  return {
    ids(provider) {
      const ids = read()[provider] ?? [];
      if (!Array.isArray(ids) || !ids.every(id => typeof id === 'string')) throw new Error('Local read status is invalid.');
      return new Set(ids);
    },
    markAll(provider, ids) {
      const data = read();
      const existing = this.ids(provider);
      for (const id of ids) existing.add(id);
      data[provider] = [...existing];
      storage.setItem(KEY, JSON.stringify(data));
    },
    clear(provider) {
      const data = read();
      delete data[provider];
      storage.setItem(KEY, JSON.stringify(data));
    }
  };
}
