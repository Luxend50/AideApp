// Keeps one promise per provider so mail is fetched once per page session unless forced.
export function createMailCache(fetcher, now = Date.now) {
  const entries = new Map();
  return {
    get(provider, { force = false, limit = 10 } = {}) {
      const existing = entries.get(provider);
      if (!force && existing && existing.limit >= limit) return existing.promise;
      const promise = Promise.resolve(fetcher(provider, limit));
      const entry = { promise, limit, fetchedAt: null };
      entries.set(provider, entry);
      promise.then(
        () => { if (entries.get(provider) === entry) entry.fetchedAt = now(); },
        () => { if (entries.get(provider) === entry) entries.delete(provider); }
      );
      return promise;
    },
    has(provider) {
      return entries.has(provider);
    },
    fetchedAt(provider) {
      const entry = entries.get(provider);
      return entry ? entry.fetchedAt : null;
    },
    limit(provider) {
      const entry = entries.get(provider);
      return entry ? entry.limit : 0;
    },
    clear(provider) {
      entries.delete(provider);
    }
  };
}
