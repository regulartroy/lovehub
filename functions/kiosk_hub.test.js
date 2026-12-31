
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { createKioskFunctions, signOAuthState, verifyOAuthState } = require('./kiosk_proxy');
const { createSonosFunctions } = require('./kiosk_sonos');
const { assertHubMember } = require('./membership');

function json(status, body) {
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
}

function fixture(t, configured = true) {
  const data = new Map([
    ['sharedHubs/h1', { members: ['u1', 'u2'] }],
    ['sharedHubs/h2', { members: ['u3'] }],
  ]);
  const doc = (path) => ({
    path,
    get: async () => ({
      exists: data.has(path),
      data: () => data.get(path),
      get: (key) => data.get(path)?.[key],
    }),
    set: async (value) => { data.set(path, { ...value }); },
    delete: async () => { data.delete(path); },
  });
  const db = {
    doc,
    collection: (name) => ({ doc: (id) => doc(name + '/' + id) }),
    runTransaction: async (fn) => fn({
      get: (ref) => ref.get(),
      set: (ref, value) => { data.set(ref.path, { ...value }); },
    }),
  };
  const env = configured ? {
    SPOTIFY_CLIENT_ID: 'id',
    SPOTIFY_CLIENT_SECRET: 'secret',
    KIOSK_OAUTH_STATE_SECRET: 'state',
    SONOS_CLIENT_ID: 'sid',
    SONOS_CLIENT_SECRET: 'ssecret',
  } : {};
  const options = { assertHubMember, firestore: () => db, env };
  const fns = { ...createKioskFunctions(options), ...createSonosFunctions(options) };
  const f = { data, fns, account: 'one', profileStatus: 200, onRefresh: null };
  t.mock.method(globalThis, 'fetch', async (input, init = {}) => {
    const url = new URL(String(input));
    if (url.pathname === '/api/token' || url.pathname.endsWith('/access')) {
      if (init.body.get('grant_type') === 'refresh_token') {
        if (f.onRefresh) await f.onRefresh();
        return json(200, { access_token: 'refreshed', refresh_token: 'rotated', expires_in: 3600 });
      }
      return json(200, {
        access_token: 'access-' + f.account,
        refresh_token: 'refresh-' + f.account,
        expires_in: 3600,
      });
    }
    if (url.hostname === 'api.spotify.com' && url.pathname === '/v1/me') {
      if (f.profileStatus !== 200) return json(f.profileStatus, {});
      return json(200, { id: 'sp-' + f.account, display_name: 'Account ' + f.account });
    }
    if (url.hostname === 'api.ws.sonos.com') {
      if (url.pathname.endsWith('/households')) return json(200, { households: [{ id: 'house-' + f.account, name: 'Home ' + f.account }] });
      if (url.pathname.endsWith('/groups')) return json(200, { groups: [], players: [] });
      if (url.pathname.endsWith('/favorites')) return json(200, { items: [] });
      return new Response(null, { status: 204 });
    }
    if (url.pathname.endsWith('/devices')) {
      return json(200, { devices: [{ id: 'dev', name: 'Speaker', is_active: true }] });
    }
    return new Response(null, { status: 204 });
  });
  f.call = (uid, name, body) => fns[name].run({ auth: uid ? { uid } : undefined, data: body });
  f.begin = async (name, uid = 'u1', hubId = 'h1') =>
    new URL((await f.call(uid, name, { hubId })).url).searchParams.get('state');
  f.callback = async (name, query) => {
    const res = {
      code: 200,
      body: null,
      set() { return this; },
      status(code) { this.code = code; return this; },
      send(body) { this.body = body; return this; },
      json(body) { this.body = body; return this; },
    };
    await fns[name]({ query, method: 'GET', headers: {} }, res);
    return res;
  };
  return f;
}

for (const [provider, title] of [['spotify', 'Spotify'], ['sonos', 'Sonos']]) {
  const start = 'kiosk' + title + 'AuthStart';
  const callback = 'kiosk' + title + 'AuthCallback';
  const stateName = 'kiosk' + title + 'State';
  const control = 'kiosk' + title + 'Control';
  const path = 'kioskPrivate/' + provider + '/hubs/h1';
  const playback = provider === 'spotify' ? { action: 'play' } : { action: 'play', groupId: 'g1' };

  test(title + ': hub members share, replace and unlink one hub account', async (t) => {
    const f = fixture(t);
    const st = await f.begin(start);
    assert.deepEqual(verifyOAuthState(st, 'state'), { hubId: 'h1', uid: 'u1' });
    const linked = await f.callback(callback, { state: st, code: 'code' });
    assert.equal(linked.code, 200);
    assert.match(linked.body, /linked for this hub/);

    const saved = f.data.get(path);
    assert.equal(saved.linkedBy, 'u1');
    assert.equal(typeof saved.linkedAt, 'number');
    assert.equal(saved.displayName, provider === 'spotify' ? 'Account one' : 'Home one');
    assert.equal(saved[provider + 'UserId'], provider === 'spotify' ? 'sp-one' : 'house-one');
    assert.equal(f.data.has('kioskPrivate/' + provider + '/users/u1'), false);

    const shared = await f.call('u2', stateName, { hubId: 'h1' });
    assert.equal(shared.connected, true);
    assert.equal(shared.link.account.linked, true);
    assert.equal(shared.link.members, undefined);
    assert.equal(JSON.stringify(shared).includes('refresh-one'), false);
    assert.equal(JSON.stringify(shared).includes('access-one'), false);
    await f.call('u2', control, { hubId: 'h1', ...playback });
    if (provider === 'spotify') {
      assert.equal((await f.call('u2', 'kioskSpotifyDevices', { hubId: 'h1' })).devices.length, 1);
    }

    const other = await f.call('u3', stateName, { hubId: 'h2' });
    assert.equal(other.link.account.linked, false);

    const endpoints = [
      [start, { hubId: 'h1' }],
      [stateName, { hubId: 'h1' }],
      [control, { hubId: 'h1', ...playback }],
      [control, { hubId: 'h1', action: 'unlink' }],
      ...(provider === 'spotify' ? [['kioskSpotifyDevices', { hubId: 'h1' }]] : []),
    ];
    for (const [name, body] of endpoints) {
      await assert.rejects(f.call(null, name, body), (e) => e.code === 'unauthenticated');
      await assert.rejects(f.call('u3', name, body), (e) => e.code === 'permission-denied');
      const { hubId, ...missing } = body;
      await assert.rejects(f.call('u1', name, missing), (e) => e.code === 'invalid-argument');
    }

    const replacement = await f.begin(start, 'u2');
    f.account = 'two';
    assert.equal((await f.callback(callback, { state: replacement, code: 'code2' })).code, 200);
    assert.equal(f.data.get(path).linkedBy, 'u2');
    assert.equal(f.data.get(path).refreshToken, 'refresh-two');

    await f.call('u1', control, { hubId: 'h1', action: 'unlink' });
    assert.equal(f.data.has(path), false);
    assert.equal((await f.call('u2', stateName, { hubId: 'h1' })).reason, 'not_linked');
  });

  test(title + ': callbacks reject old, cross-provider and removed-member states', async (t) => {
    const f = fixture(t);
    assert.equal((await f.callback(callback, {})).code, 400);
    const old = signOAuthState({
      hubId: provider === 'spotify' ? 'user' : 'sonos',
      uid: 'u1',
      nonce: Date.now() + '-abc',
    }, 'state');
    assert.equal((await f.callback(callback, { state: old, code: 'x' })).code, 400);

    const otherStart = provider === 'spotify' ? 'kioskSonosAuthStart' : 'kioskSpotifyAuthStart';
    assert.equal((await f.callback(callback, { state: await f.begin(otherStart), code: 'x' })).code, 400);

    const st = await f.begin(start);
    f.data.set('sharedHubs/h1', { members: ['u2'] });
    assert.equal((await f.callback(callback, { state: st, code: 'x' })).code, 403);
    assert.equal(f.data.has(path), false);
  });

  test(title + ': refreshing keeps only the current hub account', async (t) => {
    const f = fixture(t);
    f.data.set(path, { linkId: 'l1', refreshToken: 'old', accessToken: 'expired', expiresAt: 0, displayName: 'House' });
    await f.call('u1', control, { hubId: 'h1', ...playback });
    assert.equal(f.data.get(path).refreshToken, 'rotated');
    assert.equal(f.data.get(path).displayName, 'House');

    f.data.set(path, { ...f.data.get(path), expiresAt: 0 });
    f.onRefresh = async () => { f.data.delete(path); };
    await assert.rejects(f.call('u1', control, { hubId: 'h1', ...playback }));
    assert.equal(f.data.has(path), false);
  });
}

test('Spotify callback explains when an account is not allowlisted', async (t) => {
  const f = fixture(t);
  const st = await f.begin('kioskSpotifyAuthStart');
  f.profileStatus = 403;
  const res = await f.callback('kioskSpotifyAuthCallback', { state: st, code: 'x' });
  assert.equal(res.code, 403);
  assert.ok(res.body.includes("Spotify hasn't allowed this account yet. Ask Tom to add its email to the LoveHub Spotify app."));
  assert.equal(f.data.has('kioskPrivate/spotify/hubs/h1'), false);
});

test('Sonos remains not configured without developer credentials', async (t) => {
  const f = fixture(t, false);
  const res = await f.callback('kioskSonosAuthCallback', {});
  assert.equal(res.code, 503);
  assert.equal(res.body.status, 'not_configured');
  assert.equal((await f.call('u1', 'kioskSonosState', { hubId: 'h1' })).reason, 'not_configured');
  await assert.rejects(f.call('u1', 'kioskSonosAuthStart', { hubId: 'h1' }), (e) => e.details.status === 'not_configured');
});
