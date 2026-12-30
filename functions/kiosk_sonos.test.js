'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const {
  readSonosConfig,
  sonosConfigured,
  buildSonosAuthorizeUrl,
  parseSonosControl,
  sonosControlRequest,
  normalizeSonosGroups,
  normalizeSonosFavorites,
  KIOSK_SONOS_CALLBACK_URL,
} = require('./kiosk_sonos');

test('sonos config missing means not configured', () => {
  assert.equal(sonosConfigured(readSonosConfig({})), false);
  assert.equal(sonosConfigured(readSonosConfig({ SONOS_CLIENT_ID: 'a', SONOS_CLIENT_SECRET: 'b', KIOSK_OAUTH_STATE_SECRET: 'c' })), true);
});

test('sonos authorize url', () => {
  const u = new URL(buildSonosAuthorizeUrl({ clientId: 'cid', redirectUri: KIOSK_SONOS_CALLBACK_URL, state: 'st' }));
  assert.equal(u.origin + u.pathname, 'https://api.sonos.com/login/v3/oauth');
  assert.equal(u.searchParams.get('scope'), 'playback-control-all');
  assert.equal(u.searchParams.get('redirect_uri'), KIOSK_SONOS_CALLBACK_URL);
});

test('sonos control mapping', () => {
  assert.equal(sonosControlRequest(parseSonosControl({ action: 'next', groupId: 'g1' })).path, '/groups/g1/playback/skipToNextTrack');
  assert.deepEqual(sonosControlRequest(parseSonosControl({ action: 'volume', groupId: 'g1', volume: 40 })).body, { volume: 40 });
  assert.throws(() => parseSonosControl({ action: 'play' }));
  assert.deepEqual(sonosControlRequest(parseSonosControl({ action: 'favorite', groupId: 'g1', favoriteId: 'f1' })).body.favoriteId, 'f1');
});

test('sonos groups and favourites normalisation', () => {
  const groups = normalizeSonosGroups(
    { groups: [{ id: 'g1', name: 'Kitchen + Lounge', playerIds: ['p1', 'p2'] }], players: [{ id: 'p1', name: 'Kitchen' }, { id: 'p2', name: 'Lounge' }] },
    { g1: { playback: { playbackState: 'PLAYBACK_STATE_PLAYING' }, volume: { volume: 22 }, metadata: { currentItem: { track: { name: 'Song', artist: { name: 'Band' } } } } } },
  );
  assert.equal(groups[0].isPlaying, true);
  assert.deepEqual(groups[0].rooms, ['Kitchen', 'Lounge']);
  assert.equal(groups[0].volume, 22);
  assert.equal(groups[0].track.title, 'Song');
  assert.deepEqual(normalizeSonosFavorites({ items: [{ id: 'f', name: 'Radio' }] }), [{ id: 'f', name: 'Radio', description: '', imageUrl: null }]);
});
