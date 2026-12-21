// Lets only the most recent request for a given key apply its result.
export function createRequestTracker() {
  const latest = new WeakMap();
  return function startRequest(key) {
    const token = Symbol('request');
    latest.set(key, token);
    return () => latest.get(key) === token;
  };
}
