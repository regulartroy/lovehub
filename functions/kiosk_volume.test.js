'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { createKioskFunctions } = require('./kiosk_proxy');
const { createSonosFunctions } = require('./kiosk_sonos');
const { retryAfterSeconds } = require('./kiosk_media_errors');

function fixture(t) {
  const tokens = { refreshToken: 'refresh', accessToken: 'access', expiresAt: Date.now() + 3600000 };
  const data = {
    'kioskPrivate/spotify/hubs/h1': tokens,
    'kioskPrivate/sonos/hubs/h1': tokens,
  };
  const doc = (path) => ({
    get: async () => ({
      exists: Boolean(data[path]),
      data: () => data[path],
      get: (key) => data[path] && data[path][key],
    }),
    set: async () => {},
    delete: async () => { delete data[path]; },
  });
  const firestore = () => ({
    doc,
    collection: (name) => ({ doc: (id) => doc(name + '/' + id) }),
  });
  const env = {
    SPOTIFY_CLIENT_ID: 'id',
    SPOTIFY_CLIENT_SECRET: 'secret',
    KIOSK_OAUTH_STATE_SECRET: 'state',
    SONOS_CLIENT_ID: 'sid',
    SONOS_CLIENT_SECRET: 'ssecret',
  };
  const options = { assertHubMember: async () => {}, firestore, env };
  const spotify = createKioskFunctions(options);
  const sonos = createSonosFunctions(options);
  const f = {
    calls: [],
    player: () => json(200, {
      is_playing: true,
      device: { id: 'nest', name: 'Nest', volume_percent: 30, supports_volume: true },
      item: { name: 'Dreams', artists: [{ name: 'Fleetwood Mac' }] },
    }),
    devices: () => json(200, {
      devices: [{ id: 'nest', name: 'Nest', type: 'CastAudio', is_active: true, volume_percent: 30, supports_volume: true }],
    }),
    control: () => new Response(null, { status: 204 }),
    sonosFailure: null,
    fixed: false,
  };
  t.mock.method(console, 'warn', () => {});
  t.mock.method(globalThis, 'fetch', async (input, init = {}) => {
    const url = new URL(String(input));
    f.calls.push({ url: url.toString(), method: init.method, body: init.body });
    if (url.hostname === 'api.spotify.com') {
      if (init.method !== 'GET') return f.control();
      if (url.pathname === '/v1/me/player') return f.player();
      if (url.pathname === '/v1/me/player/devices') return f.devices();
    }
    if (f.sonosFailure) return f.sonosFailure(url);
    if (init.method !== 'GET') return new Response(null, { status: 204 });
    if (url.pathname.endsWith('/households')) return json(200, { households: [{ id: 'h1' }] });
    if (url.pathname.endsWith('/groups')) return json(200, { groups: [{ id: 'g1', name: 'Kitchen' }], players: [] });
    if (url.pathname.endsWith('/groupVolume')) return json(200, { volume: 20, fixed: f.fixed });
    if (url.pathname.endsWith('/playback')) return json(200, { playbackState: 'PLAYBACK_STATE_PLAYING' });
    if (url.pathname.endsWith('/favorites')) return json(200, { items: [] });
    return json(200, {});
  });
  const call = (fns, name, body = {}) => fns[name].run({ auth: { uid: 'u1' }, data: { hubId: 'h1', ...body } });
  f.state = () => call(spotify, 'kioskSpotifyState');
  f.devicesState = () => call(spotify, 'kioskSpotifyDevices');
  f.send = (body) => call(spotify, 'kioskSpotifyControl', body);
  f.sonosState = () => call(sonos, 'kioskSonosState');
  f.sonosSend = (body) => call(sonos, 'kioskSonosControl', body);
  return f;
}

function json(status, body, headers = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', ...headers },
  });
}

test('Spotify volume uses an integer query parameter and optional device', async (t) => {
  const f = fixture(t);
  await f.send({ action: 'volume', volumePercent: 42.6 });
  await f.send({ action: 'volume', volumePercent: 0, deviceId: 'nest' });
  const first = new URL(f.calls[0].url);
  const second = new URL(f.calls[1].url);
  assert.equal(f.calls[0].method, 'PUT');
  assert.equal(first.pathname, '/v1/me/player/volume');
  assert.equal(first.searchParams.get('volume_percent'), '43');
  assert.equal(first.searchParams.has('device_id'), false);
  assert.equal(f.calls[0].body, undefined);
  assert.equal(second.searchParams.get('volume_percent'), '0');
  assert.equal(second.searchParams.get('device_id'), 'nest');
});

test('Spotify state reports device volume support', async (t) => {
  const f = fixture(t);
  const initial = await f.state();
  assert.equal(initial.supportsVolume, true);
  assert.equal(initial.activeDeviceId, 'nest');
  f.player = () => json(200, {
    is_playing: true,
    device: { id: 'nest', name: 'Nest', volume_percent: null, supports_volume: false },
    item: { name: 'Dreams' },
  });
  // The shared 4s per-hub cache still holds the first reading.
  const realNow = Date.now;
  Date.now = () => realNow() + 5_000;
  try {
    assert.equal((await f.state()).supportsVolume, false);
  } finally {
    Date.now = realNow;
  }
});

test('Spotify control distinguishes unsupported volume and missing speakers', async (t) => {
  const f = fixture(t);
  f.control = () => json(403, { error: { status: 403, message: 'Player command failed: Volume control disallowed', reason: 'VOLUME_CONTROL_DISALLOW' } });
  await assert.rejects(f.send({ action: 'volume', volumePercent: 50 }), (e) =>
    e.code === 'failed-precondition' &&
    e.details.status === 'volume_disallowed' &&
    e.message === "This speaker doesn't allow volume control from Spotify");

  f.control = () => json(403, { error: { status: 403, message: 'User not registered in the Developer Dashboard' } });
  await assert.rejects(f.send({ action: 'play' }), (e) => e.details.status === 'not_allowlisted');

  f.control = () => json(404, { error: { status: 404, reason: 'NO_ACTIVE_DEVICE' } });
  await assert.rejects(f.send({ action: 'volume', volumePercent: 50 }), (e) => e.details.status === 'no_active_device');
});

test('Spotify 204 is empty playback; server and network failures are errors', async (t) => {
  const f = fixture(t);
  f.player = () => new Response(null, { status: 204 });
  const empty = await f.state();
  assert.equal(empty.connected, true);
  assert.equal(empty.track, null);

  f.player = () => json(503, {});
  const realNow = Date.now;
  Date.now = () => realNow() + 5_000;
  t.after(() => {
    Date.now = realNow;
  });
  await assert.rejects(f.state(), (e) => e.code === 'unavailable' && e.details.status === 'transient');
  await assert.rejects(f.devicesState().then(() => {
    f.devices = () => json(500, {});
    return f.devicesState();
  }), (e) => e.code === 'unavailable');

  f.player = () => { throw new Error('network down'); };
  await assert.rejects(f.state(), (e) => e.code === 'unavailable');
});

test('Spotify rate limit honours Retry-After without contacting Spotify again', async (t) => {
  const f = fixture(t);
  let now = Date.now();
  t.mock.method(Date, 'now', () => now);
  f.player = () => json(429, {}, { 'Retry-After': '12' });
  await assert.rejects(f.state(), (e) =>
    e.code === 'resource-exhausted' && e.details.retryAfter === 12);
  const count = f.calls.length;
  now += 5000;
  await assert.rejects(f.send({ action: 'pause' }), (e) =>
    e.code === 'resource-exhausted' && e.details.retryAfter === 7);
  assert.equal(f.calls.length, count);
  now += 7001;
  f.player = () => new Response(null, { status: 204 });
  assert.equal((await f.state()).connected, true);
});

test('Retry-After accepts seconds and HTTP dates', () => {
  assert.equal(retryAfterSeconds(new Response(null, { headers: { 'Retry-After': '3' } })), 3);
  const date = new Date(Date.now() + 10000).toUTCString();
  const seconds = retryAfterSeconds(new Response(null, { headers: { 'Retry-After': date } }));
  assert.ok(seconds >= 9 && seconds <= 11);
  assert.equal(retryAfterSeconds(new Response(null)), 5);
});

test('Sonos reports fixed volume, transient failures and rate limits', async (t) => {
  const f = fixture(t);
  f.fixed = true;
  assert.equal((await f.sonosState()).groups[0].supportsVolume, false);

  f.sonosFailure = () => json(502, {});
  await assert.rejects(f.sonosState(), (e) => e.code === 'unavailable');

  f.sonosFailure = () => json(429, {}, { 'Retry-After': '9' });
  await assert.rejects(f.sonosState(), (e) =>
    e.code === 'resource-exhausted' && e.details.retryAfter === 9);
  const count = f.calls.length;
  await assert.rejects(f.sonosSend({ action: 'volume', groupId: 'g1', volume: 30 }), (e) =>
    e.code === 'resource-exhausted');
  assert.equal(f.calls.length, count);
});

test('Sonos detail failures do not return a partial empty playback state', async (t) => {
  const f = fixture(t);
  const original = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    if (String(input).endsWith('/groupVolume')) return json(503, {});
    return original(input, init);
  };
  try {
    await assert.rejects(f.sonosState(), (e) => e.code === 'unavailable');
  } finally {
    globalThis.fetch = original;
  }
});
