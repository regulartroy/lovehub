'use strict';

const VOLUME_DISALLOWED_MESSAGE = "This speaker doesn't allow volume control from Spotify";

function retryAfterSeconds(res, fallback = 5) {
  const raw = res && res.headers && typeof res.headers.get === 'function'
    ? res.headers.get('retry-after')
    : null;
  if (raw !== null && raw !== undefined && String(raw).trim() !== '') {
    const n = Number(raw);
    if (Number.isFinite(n) && n >= 0) return Math.max(1, Math.ceil(n));
    const date = Date.parse(raw);
    if (Number.isFinite(date)) return Math.max(1, Math.ceil((date - Date.now()) / 1000));
  }
  return fallback;
}

async function providerError(res) {
  try {
    const text = await res.text();
    const json = JSON.parse(text);
    const err = json && json.error;
    if (err && typeof err === 'object') {
      return {
        reason: String(err.reason || ''),
        message: String(err.message || ''),
      };
    }
    return {
      reason: String((json && (json.errorCode || json.reason)) || ''),
      message: typeof err === 'string' ? err : '',
    };
  } catch (_) {
    return { reason: '', message: '' };
  }
}

function createCooldowns(KioskProxyError, provider) {
  const until = new Map();

  function check(key) {
    const end = until.get(key);
    if (!end) return;
    const remaining = end - Date.now();
    if (remaining <= 0) {
      until.delete(key);
      return;
    }
    const retryAfter = Math.ceil(remaining / 1000);
    throw new KioskProxyError(
      'resource-exhausted',
      provider + ' is receiving too many requests. Try again in ' + retryAfter + 's.',
      { status: 'rate_limited', retryAfter },
    );
  }

  function limit(key, res) {
    const retryAfter = retryAfterSeconds(res);
    for (const [k, end] of until) {
      if (end <= Date.now()) until.delete(k);
    }
    until.set(key, Math.max(until.get(key) || 0, Date.now() + retryAfter * 1000));
    console.warn(JSON.stringify({ message: 'Kiosk media rate limited', provider, status: 429, retryAfter }));
    return new KioskProxyError(
      'resource-exhausted',
      provider + ' is receiving too many requests. Try again in ' + retryAfter + 's.',
      { status: 'rate_limited', retryAfter, providerStatus: 429 },
    );
  }

  return { check, limit };
}

function logProviderFailure(provider, operation, status, reason = '') {
  console.warn(JSON.stringify({
    message: 'Kiosk media request failed',
    provider,
    operation,
    status,
    reason: String(reason).slice(0, 80),
  }));
}

module.exports = {
  VOLUME_DISALLOWED_MESSAGE,
  retryAfterSeconds,
  providerError,
  createCooldowns,
  logProviderFailure,
};
