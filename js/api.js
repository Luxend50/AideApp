export class ApiError extends Error {
  constructor(message, status = 0) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
  }
}

// Status 0 means the local service could not be reached at all.
export async function requestJson(path, { method = 'GET', body, signal, fetchImpl = globalThis.fetch } = {}) {
  const headers = { Accept: 'application/json' };
  const options = { method, headers, cache: 'no-store' };
  if (signal) options.signal = signal;
  if (body !== undefined) {
    headers['Content-Type'] = 'application/json';
    options.body = JSON.stringify(body);
  }
  let response;
  try {
    response = await fetchImpl(path, options);
  } catch (error) {
    throw new ApiError(error.message || 'Network request failed.', 0);
  }
  let data;
  try {
    data = await response.json();
  } catch {
    throw new ApiError(`The local service returned an unreadable response (${response.status}).`, response.status);
  }
  if (!response.ok) throw new ApiError(data.error || `Request failed (${response.status}).`, response.status);
  return data;
}
