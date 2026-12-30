'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const {
  signOAuthState,
  verifyOAuthState,
  buildSpotifyAuthorizeUrl,
  parseSpotifyControl,
  spotifyControlRequest,
  normalizeSpotifyState,
  parseHiveControl,
} = require('./kiosk_proxy');

test('oauth state round trip and tamper rejection', () => {
  const state = signOAuthState({ hubId: 'hub1', uid: 'user1', nonce: `${Date.now()}-abc` }, 's3cret');
  assert.deepEqual(verifyOAuthState(state, 's3cret'), { hubId: 'hub1', uid: 'user1' });
  assert.equal(verifyOAuthState(state, 'other'), null);
  assert.equal(verifyOAuthState(state.replace('hub1', 'hub2'), 's3cret'), null);
  const old = signOAuthState({ hubId: 'h', uid: 'u', nonce: `${Date.now() - 3600_000}-x` }, 's3cret');
  assert.equal(verifyOAuthState(old, 's3cret'), null);
});

test('authorize url carries scopes and state', () => {
  const url = new URL(buildSpotifyAuthorizeUrl({ clientId: 'cid', redirectUri: 'https://example.test/cb', state: 'st' }));
  assert.equal(url.searchParams.get('client_id'), 'cid');
  assert.equal(url.searchParams.get('state'), 'st');
  assert.match(url.searchParams.get('scope'), /user-modify-playback-state/);
});

test('spotify control validation and mapping', () => {
  assert.deepEqual(spotifyControlRequest(parseSpotifyControl({ action: 'pause' })), { method: 'PUT', path: '/me/player/pause' });
  assert.equal(parseSpotifyControl({ action: 'volume', volumePercent: 42.4 }).volumePercent, 42);
  assert.throws(() => parseSpotifyControl({ action: 'volume', volumePercent: 140 }));
  assert.throws(() => parseSpotifyControl({ action: 'transfer' }));
  assert.throws(() => parseSpotifyControl({ action: 'delete' }));
  assert.deepEqual(spotifyControlRequest(parseSpotifyControl({ action: 'transfer', deviceId: 'd1' })).body, { device_ids: ['d1'], play: true });
});

test('spotify state normalisation', () => {
  const s = normalizeSpotifyState(
    { is_playing: true, progress_ms: 1000, device: { volume_percent: 30 }, item: { name: 'Dreams', artists: [{ name: 'Fleetwood Mac' }], album: { name: 'Rumours', images: [{ url: 'https://i.test/a.jpg' }] }, duration_ms: 250000 } },
    { devices: [{ id: 'k', name: 'Kitchen', type: 'Speaker', is_active: true, volume_percent: 30 }] },
  );
  assert.equal(s.track.artist, 'Fleetwood Mac');
  assert.equal(s.devices[0].isActive, true);
  assert.equal(normalizeSpotifyState(null, null).track, null);
});

test('hive control validation', () => {
  assert.equal(parseHiveControl({ action: 'setTarget', targetTemp: 20.3 }).targetTemp, 20.5);
  assert.throws(() => parseHiveControl({ action: 'setTarget', targetTemp: 40 }));
  assert.throws(() => parseHiveControl({ action: 'setMode', mode: 'party' }));
  assert.deepEqual(parseHiveControl({ action: 'setMode', mode: 'boost' }), { action: 'setMode', mode: 'boost' });
  assert.throws(() => parseHiveControl({ action: 'setDevice', deviceId: 'x' }));
});

const { readKioskConfig, spotifyConfigured, createKioskFunctions } = require('./kiosk_proxy');

test('config is optional and read from env', () => {
  assert.equal(spotifyConfigured(readKioskConfig({})), false);
  assert.equal(spotifyConfigured(readKioskConfig({ SPOTIFY_CLIENT_ID: 'a', SPOTIFY_CLIENT_SECRET: 'b' })), false);
  assert.equal(
    spotifyConfigured(readKioskConfig({ SPOTIFY_CLIENT_ID: 'a', SPOTIFY_CLIENT_SECRET: 'b', KIOSK_OAUTH_STATE_SECRET: 'c' })),
    true,
  );
});

test('kiosk functions load without any secrets declared', () => {
  const fns = createKioskFunctions({ assertHubMember: async () => {}, firestore: () => ({}), env: {} });
  assert.deepEqual(Object.keys(fns).sort(), [
    'kioskHiveControl',
    'kioskHiveState',
    'kioskSpotifyAuthCallback',
    'kioskSpotifyAuthStart',
    'kioskSpotifyControl',
    'kioskSpotifyDevices',
    'kioskSpotifyState',
  ]);
  for (const f of Object.values(fns)) {
    assert.equal(f.__endpoint.secretEnvironmentVariables, undefined);
  }
});
