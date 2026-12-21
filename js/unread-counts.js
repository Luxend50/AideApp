export function createUnreadCounts() {
  const entries = new Map();
  return {
    start(provider) {
      const request = {};
      entries.set(provider, { request, status: 'pending' });
      return count => {
        if (entries.get(provider)?.request !== request) return;
        entries.set(provider, Number.isSafeInteger(count) && count >= 0
          ? { status: 'ready', count }
          : { status: 'error' });
      };
    },
    clear(provider) {
      entries.delete(provider);
    },
    summary(providers) {
      if (!providers.length) return { status: 'empty' };
      const states = providers.map(provider => entries.get(provider));
      if (states.some(state => state?.status === 'error')) return { status: 'error' };
      if (states.some(state => !state || state.status === 'pending')) return { status: 'pending' };
      return { status: 'ready', count: states.reduce((total, state) => total + state.count, 0) };
    }
  };
}
