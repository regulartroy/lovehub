'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');

const {
  parseSsoHtml,
  formatCognitoTimestamp,
  createSrpSession,
  computeSrpSignature,
  generateDeviceVerifier,
  normalizeHiveTarget,
  parseHiveControl,
  normalizeHiveState,
  createHiveFunctions,
} = require('./kiosk_hive');

// Realistic Hive Beekeeper /nodes/all fixture shaped like pyhiveapi responses
const SAMPLE_BEEKEEPER_PAYLOAD = {
  user: { id: 'user-1', temperatureUnit: 'C' },
  devices: [
    {
      id: 'dev-thermo-1',
      type: 'thermostatui',
      props: { online: true, battery: 90 },
    },
    {
      id: 'dev-trv-1',
      type: 'trv',
      props: { online: false, battery: 45 },
    },
    {
      id: 'dev-receiver-1',
      type: 'boilermodule',
      props: { online: true },
    },
  ],
  products: [
    {
      id: 'prod-trv-bed',
      type: 'trvcontrol',
      parent: 'dev-trv-1',
      state: { name: 'Bedroom TRV', mode: 'SCHEDULE', target: 18.0, boost: null },
      props: { temperature: 17.2, working: true, minHeat: 5, maxHeat: 32 },
    },
    {
      id: 'prod-heat-main',
      type: 'heating',
      parent: 'dev-thermo-1',
      state: { name: 'Downstairs', mode: 'BOOST', target: 22.0, boost: 45 },
      props: {
        temperature: 19.4,
        working: true,
        minHeat: 5,
        maxHeat: 32,
        previous: { mode: 'SCHEDULE', target: 20.0 },
      },
    },
    {
      id: 'prod-hw-1',
      type: 'hotwater',
      parent: 'dev-receiver-1',
      state: { name: 'Hot Water', mode: 'BOOST', status: 'ON', boost: 30 },
      props: { previous: { mode: 'SCHEDULE' } },
    },
  ],
  actions: [],
};

test('parseSsoHtml supports both double and single quoted window assignments', () => {
  const doubleQuoted = `<script>window.HiveSSOPoolId = "eu-west-1_SamNfoWtf", window.HiveSSOPublicCognitoClientId = "3rl4i0ajrmtdm8sbre54p9dvd9"</script>`;
  const singleQuoted = `<script>window.HiveSSOPoolId = 'eu-west-1_SamNfoWtf', window.HiveSSOPublicCognitoClientId = '3rl4i0ajrmtdm8sbre54p9dvd9'</script>`;
  for (const html of [doubleQuoted, singleQuoted]) {
    assert.deepEqual(parseSsoHtml(html), {
      poolId: 'eu-west-1_SamNfoWtf',
      clientId: '3rl4i0ajrmtdm8sbre54p9dvd9',
      region: 'eu-west-1',
      poolName: 'SamNfoWtf',
    });
  }
  assert.equal(parseSsoHtml('<html>no config</html>'), null);
});

test('formatCognitoTimestamp strips leading zero from single-digit days', () => {
  const d1 = new Date(Date.UTC(2026, 0, 5, 9, 4, 7));
  assert.equal(formatCognitoTimestamp(d1), 'Mon Jan 5 09:04:07 UTC 2026');
  const d2 = new Date(Date.UTC(2026, 11, 31, 23, 59, 59));
  assert.equal(formatCognitoTimestamp(d2), 'Thu Dec 31 23:59:59 UTC 2026');
});

test('SRP session, signature and device verifier produce valid base64 outputs', () => {
  const srp = createSrpSession(12345678901234567890n);
  assert.ok(srp.largeAHex.length > 10);
  const sig = computeSrpSignature({
    srp,
    prefix: 'SamNfoWtf',
    username: 'user-uuid-1',
    password: 'test-password',
    srpBHex: 'abcdef1234567890'.repeat(16),
    saltHex: '74a68d37cf9b4ee5bac9523bdfed27e0',
    secretBlockB64: Buffer.from('secret-block-data').toString('base64'),
    timestamp: 'Thu Dec 31 00:00:00 UTC 2026',
  });
  assert.equal(Buffer.from(sig, 'base64').length, 32);

  const dev = generateDeviceVerifier('eu-west-1_group', 'eu-west-1_devkey');
  assert.ok(dev.devicePassword.length > 20);
  assert.ok(Buffer.from(dev.deviceSecretVerifierConfig.PasswordVerifier, 'base64').length > 100);
  assert.ok(Buffer.from(dev.deviceSecretVerifierConfig.Salt, 'base64').length >= 16);
});

test('parseHiveControl validates all actions and clamps half-degree targets', () => {
  assert.equal(normalizeHiveTarget(20.3), 20.5);
  assert.deepEqual(parseHiveControl({ action: 'setTarget', targetTemp: 21.2 }), {
    action: 'setTarget',
    targetTemp: 21,
  });
  assert.throws(() => parseHiveControl({ action: 'setTarget', targetTemp: 35 }));
  assert.deepEqual(parseHiveControl({ action: 'boostHeating', minutes: 30, targetTemp: 22.5 }), {
    action: 'boostHeating',
    minutes: 30,
    targetTemp: 22.5,
  });
  assert.deepEqual(parseHiveControl({ action: 'cancelBoost', zoneId: 'z1' }), {
    action: 'cancelBoost',
    zoneId: 'z1',
  });
  assert.deepEqual(parseHiveControl({ action: 'setHotWater', boost: true, minutes: 60 }), {
    action: 'setHotWater',
    boost: true,
    minutes: 60,
  });
  assert.throws(() => parseHiveControl({ action: 'setHotWater' }));
  assert.throws(() => parseHiveControl({ action: 'unknown' }));
});

test('normalizeHiveState parses primary heating zone, TRV zone, boost & hot water', () => {
  const nowMs = Date.UTC(2026, 11, 31, 10, 0, 0);
  const state = normalizeHiveState(SAMPLE_BEEKEEPER_PAYLOAD, {
    nowMs,
    link: { linked: true, email: 'tom@example.com' },
  });

  assert.equal(state.connected, true);
  // Main 'heating' product sorted before TRV
  assert.equal(state.zones.length, 2);
  assert.equal(state.zones[0].id, 'prod-heat-main');
  assert.equal(state.zones[0].name, 'Downstairs');
  assert.equal(state.currentTemp, 19.4);
  assert.equal(state.targetTemp, 22);
  assert.equal(state.mode, 'boost');
  assert.equal(state.heatingOn, true);
  assert.equal(state.boostMinutesRemaining, 45);
  assert.equal(state.boostEndsAt, new Date(nowMs + 45 * 60_000).toISOString());
  assert.equal(state.online, true);

  // Second zone (TRV) offline
  assert.equal(state.zones[1].id, 'prod-trv-bed');
  assert.equal(state.zones[1].online, false);

  // Hot water
  assert.equal(state.hasHotWater, true);
  assert.equal(state.hotWaterOn, true);
  assert.equal(state.hotWaterBoost, true);
  assert.equal(state.hotWaterBoostMinutes, 30);
  assert.equal(state.link.email, 'tom@example.com');
});

// In-memory Firestore fake for end-to-end callable tests
function makeFakeFirestore() {
  const store = new Map();
  const doc = (path) => ({
    path,
    async get() {
      const val = store.get(path);
      return { exists: val !== undefined, data: () => (val ? structuredClone(val) : undefined) };
    },
    async set(data) {
      store.set(path, structuredClone(data));
    },
    async delete() {
      store.delete(path);
    },
  });
  return {
    store,
    db: {
      doc,
      async runTransaction(fn) {
        const tx = {
          get: (ref) => ref.get(),
          set: (ref, data) => ref.set(data),
        };
        return fn(tx);
      },
    },
  };
}

function fakeResponse(status, body, headers = {}) {
  return {
    status,
    ok: status >= 200 && status < 300,
    headers: { get: (k) => headers[k.toLowerCase()] || null },
    async text() {
      return typeof body === 'string' ? body : JSON.stringify(body);
    },
    async json() {
      return body;
    },
  };
}

test('full link -> SMS MFA -> device registration -> state cache -> control -> unlink flow', async () => {
  const { store, db } = makeFakeFirestore();
  const calls = [];
  let beekeeperReads = 0;

  const fetchImpl = async (url, opts = {}) => {
    const target = opts.headers && opts.headers['X-Amz-Target'];
    const body = opts.body ? JSON.parse(opts.body) : null;
    calls.push({ url, method: opts.method, target, body });

    if (url.startsWith('https://sso.hivehome.com/')) {
      return fakeResponse(
        200,
        `<script>window.HiveSSOPoolId = 'eu-west-1_SamNfoWtf', window.HiveSSOPublicCognitoClientId = '3rl4i0ajrmtdm8sbre54p9dvd9'</script>`,
      );
    }
    if (target === 'AWSCognitoIdentityProviderService.InitiateAuth') {
      if (body.AuthFlow === 'USER_SRP_AUTH') {
        return fakeResponse(200, {
          ChallengeName: 'PASSWORD_VERIFIER',
          ChallengeParameters: {
            USERNAME: 'cognito-user-1',
            USER_ID_FOR_SRP: 'cognito-user-1',
            SALT: '74a68d37cf9b4ee5bac9523bdfed27e0',
            SRP_B: 'abcdef1234567890'.repeat(16),
            SECRET_BLOCK: Buffer.from('block').toString('base64'),
          },
        });
      }
      if (body.AuthFlow === 'REFRESH_TOKEN_AUTH') {
        return fakeResponse(200, {
          AuthenticationResult: {
            IdToken: 'refreshed-id-token',
            AccessToken: 'refreshed-access-token',
            ExpiresIn: 3600,
          },
        });
      }
    }
    if (target === 'AWSCognitoIdentityProviderService.RespondToAuthChallenge') {
      if (body.ChallengeName === 'PASSWORD_VERIFIER') {
        return fakeResponse(200, {
          ChallengeName: 'SMS_MFA',
          Session: 'sms-session-123',
          ChallengeParameters: { CODE_DELIVERY_DESTINATION: '+*******1234' },
        });
      }
      if (body.ChallengeName === 'SMS_MFA') {
        return fakeResponse(200, {
          AuthenticationResult: {
            IdToken: 'id-token-1',
            AccessToken: 'access-token-1',
            RefreshToken: 'refresh-token-1',
            ExpiresIn: 3600,
            NewDeviceMetadata: {
              DeviceKey: 'eu-west-1_dev-1',
              DeviceGroupKey: '-group-1',
            },
          },
        });
      }
    }
    if (
      target === 'AWSCognitoIdentityProviderService.ConfirmDevice' ||
      target === 'AWSCognitoIdentityProviderService.UpdateDeviceStatus'
    ) {
      return fakeResponse(200, {});
    }
    if (url.includes('/nodes/all')) {
      beekeeperReads += 1;
      return fakeResponse(200, SAMPLE_BEEKEEPER_PAYLOAD);
    }
    if (url.includes('/nodes/heating/prod-heat-main') && opts.method === 'POST') {
      return fakeResponse(200, { ok: true });
    }
    throw new Error(`Unexpected fetch: ${opts.method} ${url} ${target}`);
  };

  const fns = createHiveFunctions({
    assertHubMember: async () => {},
    firestore: () => db,
    fetchImpl,
  });

  // 1. Unlinked state
  const unlinked = await fns.kioskHiveState.run({ auth: { uid: 'tom' }, data: { hubId: 'hub1' } });
  assert.equal(unlinked.connected, false);
  assert.equal(unlinked.reason, 'not_linked');

  // 2. Link start -> SMS challenge
  const start = await fns.kioskHiveLinkStart.run({
    auth: { uid: 'tom' },
    data: { hubId: 'hub1', email: 'tom@example.com', password: 'super-secret-password' },
  });
  assert.equal(start.status, 'challenge');
  assert.equal(start.challenge, 'SMS_MFA');
  assert.equal(start.session, 'sms-session-123');

  // Verify password is NEVER stored anywhere in Firestore
  for (const [, val] of store.entries()) {
    assert.equal(JSON.stringify(val).includes('super-secret-password'), false);
  }

  // 3. Link verify -> device registered & tokens stored
  const verified = await fns.kioskHiveLinkVerify.run({
    auth: { uid: 'tom' },
    data: { hubId: 'hub1', session: 'sms-session-123', code: '123456' },
  });
  assert.equal(verified.status, 'linked');
  assert.equal(verified.link.email, 'tom@example.com');
  assert.equal(store.has('kioskPrivate/hive/pending/hub1'), false);
  const saved = store.get('kioskPrivate/hive/hubs/hub1');
  assert.equal(saved.refreshToken, 'refresh-token-1');
  assert.equal(saved.deviceKey, 'eu-west-1_dev-1');
  assert.ok(saved.devicePassword);
  assert.equal(JSON.stringify(saved).includes('super-secret-password'), false);

  // 4. Read state twice -> second call hits 30s cache
  const s1 = await fns.kioskHiveState.run({ auth: { uid: 'tom' }, data: { hubId: 'hub1' } });
  const s2 = await fns.kioskHiveState.run({ auth: { uid: 'tom' }, data: { hubId: 'hub1' } });
  assert.equal(s1.connected, true);
  assert.equal(s1.currentTemp, 19.4);
  assert.equal(s2.currentTemp, 19.4);
  assert.equal(beekeeperReads, 1);

  // 5. Control setTarget -> posts to Beekeeper and invalidates cache
  const ctrl = await fns.kioskHiveControl.run({
    auth: { uid: 'tom' },
    data: { hubId: 'hub1', action: 'setTarget', targetTemp: 21.5 },
  });
  assert.equal(ctrl.ok, true);
  assert.equal(beekeeperReads, 2);
  const postCall = calls.find((c) => c.url.includes('/nodes/heating/prod-heat-main'));
  assert.deepEqual(postCall.body, { target: 21.5 });

  // 6. Unlink -> removes token doc
  const unlinkedRes = await fns.kioskHiveUnlink.run({ auth: { uid: 'tom' }, data: { hubId: 'hub1' } });
  assert.equal(unlinkedRes.ok, true);
  assert.equal(store.has('kioskPrivate/hive/hubs/hub1'), false);
});

test('transparent refresh returns auth_expired when refresh token is rejected', async () => {
  const { store, db } = makeFakeFirestore();
  store.set('kioskPrivate/hive/hubs/hub1', {
    linkId: 'link-1',
    email: 'tom@example.com',
    username: 'u1',
    idToken: 'expired-token',
    accessToken: 'a1',
    refreshToken: 'bad-refresh',
    expiresAtMs: Date.now() - 10_000,
    deviceKey: 'dk1',
  });

  const fetchImpl = async (url, opts = {}) => {
    if (url.startsWith('https://sso.hivehome.com/')) {
      return fakeResponse(200, '');
    }
    if (opts.headers && opts.headers['X-Amz-Target'] === 'AWSCognitoIdentityProviderService.InitiateAuth') {
      return fakeResponse(
        400,
        { message: 'Invalid Refresh Token' },
        { 'x-amzn-errortype': 'NotAuthorizedException' },
      );
    }
    throw new Error(`Unexpected: ${url}`);
  };

  const fns = createHiveFunctions({
    assertHubMember: async () => {},
    firestore: () => db,
    fetchImpl,
  });

  const res = await fns.kioskHiveState.run({ auth: { uid: 'tom' }, data: { hubId: 'hub1' } });
  assert.equal(res.connected, false);
  assert.equal(res.reason, 'auth_expired');
});
