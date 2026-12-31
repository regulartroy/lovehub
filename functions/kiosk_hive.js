'use strict';

// LoveHub home-kiosk Hive (British Gas) proxy — one shared Hive account per hub.
//
// Auth matches pyhiveapi / Home Assistant's Hive integration:
// - Dynamically fetches Cognito pool/client config from https://sso.hivehome.com/
// - AWS Cognito USER_SRP_AUTH (SRP-6a) -> PASSWORD_VERIFIER -> SMS_MFA (if required)
// - Registers a remembered Cognito device (ConfirmDevice + UpdateDeviceStatus)
//   so subsequent REFRESH_TOKEN_AUTH calls do not require SMS codes.
// - NEVER stores or logs the user's Hive password.
// - Stores only refresh/session tokens and device keys in
//   `kioskPrivate/hive/hubs/{hubId}` (covered by deny-all Firestore rules).

const crypto = require('node:crypto');
const { onCall, HttpsError } = require('firebase-functions/v2/https');

const { KioskProxyError } = require('./kiosk_proxy');

const HIVE_SSO_URL = 'https://sso.hivehome.com/';
const HIVE_BEEKEEPER_BASE = 'https://beekeeper.hivehome.com/1.0';
const HIVE_USER_AGENT = 'Hive/12.04.0 iOS/18.3.1 Apple';

const DEFAULT_COGNITO_CONFIG = Object.freeze({
  poolId: 'eu-west-1_SamNfoWtf',
  clientId: '3rl4i0ajrmtdm8sbre54p9dvd9',
  region: 'eu-west-1',
  poolName: 'SamNfoWtf',
});

// AWS Cognito SRP-6a group parameters (3072-bit safe prime, RFC 5054 / amazon-cognito-identity-js)
const N_HEX =
  'FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1' +
  '29024E088A67CC74020BBEA63B139B22514A08798E3404DD' +
  'EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245' +
  'E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED' +
  'EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3D' +
  'C2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F' +
  '83655D23DCA3AD961C62F356208552BB9ED529077096966D' +
  '670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B' +
  'E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9' +
  'DE2BCBF6955817183995497CEA956AE515D2261898FA0510' +
  '15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64' +
  'ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7' +
  'ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6B' +
  'F12FFA06D98A0864D87602733EC86A64521F2B18177B200C' +
  'BBE117577A615D6C770988C0BAD946E208E24FA074E5AB31' +
  '43DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF';

const BIG_N = BigInt('0x' + N_HEX);
const BIG_G = 2n;
const INFO_BITS = Buffer.from('Caldera Derived Key', 'utf8');

const STATE_CACHE_TTL_MS = 30_000;
const SSO_CONFIG_CACHE_TTL_MS = 6 * 60 * 60 * 1000;
const PENDING_CHALLENGE_TTL_MS = 10 * 60 * 1000;
const TOKEN_REFRESH_SKEW_MS = 120_000;

const HIVE_MODES = new Set(['schedule', 'manual', 'boost', 'off']);
const HIVE_ACTIONS = new Set([
  'setTarget',
  'setMode',
  'boostHeating',
  'cancelBoost',
  'setHotWater',
  'setDevice',
]);

// ── SRP-6a Math Helpers ──────────────────────────────────────────────────────

function bigIntToHex(n) {
  return n.toString(16);
}

function padHex(input) {
  let hex = typeof input === 'bigint' ? bigIntToHex(input) : String(input);
  if (hex.length % 2 === 1) {
    hex = '0' + hex;
  } else if (/^[89a-fA-F]/.test(hex)) {
    hex = '00' + hex;
  }
  return hex;
}

function sha256Hex(buf) {
  return crypto.createHash('sha256').update(buf).digest('hex');
}

function hexHash(hexStr) {
  return sha256Hex(Buffer.from(hexStr, 'hex'));
}

function modPow(base, exp, mod) {
  let result = 1n;
  let b = ((base % mod) + mod) % mod;
  let e = exp;
  while (e > 0n) {
    if (e & 1n) result = (result * b) % mod;
    e >>= 1n;
    b = (b * b) % mod;
  }
  return result;
}

function randomBigInt(bytes) {
  return BigInt('0x' + crypto.randomBytes(bytes).toString('hex'));
}

const BIG_K = BigInt('0x' + hexHash(padHex(BIG_N) + padHex(BIG_G)));

function computeHkdf(ikm, salt) {
  const prk = crypto.createHmac('sha256', salt).update(ikm).digest();
  const info = Buffer.concat([INFO_BITS, Buffer.from([1])]);
  return crypto.createHmac('sha256', prk).update(info).digest().subarray(0, 16);
}

function formatCognitoTimestamp(date = new Date()) {
  const days = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  const pad2 = (n) => String(n).padStart(2, '0');
  return (
    `${days[date.getUTCDay()]} ${months[date.getUTCMonth()]} ${date.getUTCDate()} ` +
    `${pad2(date.getUTCHours())}:${pad2(date.getUTCMinutes())}:${pad2(date.getUTCSeconds())} ` +
    `UTC ${date.getUTCFullYear()}`
  );
}

function createSrpSession(smallA = null) {
  const a = smallA != null ? smallA : randomBigInt(128) % BIG_N;
  const A = modPow(BIG_G, a, BIG_N);
  if (A % BIG_N === 0n) {
    throw new Error('SRP safety check for A failed');
  }
  return { smallA: a, largeA: A, largeAHex: bigIntToHex(A) };
}

function computeSrpSignature({
  srp,
  prefix,
  username,
  password,
  srpBHex,
  saltHex,
  secretBlockB64,
  timestamp,
}) {
  const B = BigInt('0x' + srpBHex);
  const u = BigInt('0x' + hexHash(padHex(srp.largeA) + padHex(B)));
  if (u === 0n) throw new Error('SRP U cannot be zero');

  const credHash = sha256Hex(Buffer.from(`${prefix}${username}:${password}`, 'utf8'));
  const x = BigInt('0x' + hexHash(padHex(saltHex) + credHash));
  const gx = modPow(BIG_G, x, BIG_N);
  const base = (((B - ((BIG_K * gx) % BIG_N)) % BIG_N) + BIG_N) % BIG_N;
  const exp = srp.smallA + u * x;
  const S = modPow(base, exp, BIG_N);

  const hkdf = computeHkdf(
    Buffer.from(padHex(S), 'hex'),
    Buffer.from(padHex(u), 'hex'),
  );
  const secretBlock = Buffer.from(secretBlockB64, 'base64');
  const msg = Buffer.concat([
    Buffer.from(prefix, 'utf8'),
    Buffer.from(username, 'utf8'),
    secretBlock,
    Buffer.from(timestamp, 'utf8'),
  ]);
  return crypto.createHmac('sha256', hkdf).update(msg).digest('base64');
}

function generateDeviceVerifier(deviceGroupKey, deviceKey) {
  const devicePassword = crypto.randomBytes(40).toString('base64');
  const credHash = sha256Hex(
    Buffer.from(`${deviceGroupKey}${deviceKey}:${devicePassword}`, 'utf8'),
  );
  const saltHex = padHex(randomBigInt(16));
  const x = BigInt('0x' + hexHash(saltHex + credHash));
  const verifierHex = padHex(modPow(BIG_G, x, BIG_N));
  return {
    devicePassword,
    deviceSecretVerifierConfig: {
      PasswordVerifier: Buffer.from(verifierHex, 'hex').toString('base64'),
      Salt: Buffer.from(saltHex, 'hex').toString('base64'),
    },
  };
}

// ── SSO Config & AWS Cognito JSON-RPC ────────────────────────────────────────

function parseSsoHtml(html) {
  if (typeof html !== 'string' || !html) return null;
  const values = {};
  const re = /window\.(\w+)\s*=\s*(["'])(.*?)\2/g;
  let m;
  while ((m = re.exec(html)) !== null) {
    values[m[1]] = m[3];
  }
  const poolId = values.HiveSSOPoolId;
  const clientId = values.HiveSSOPublicCognitoClientId;
  if (!poolId || !clientId || !poolId.includes('_')) return null;
  const [region, poolName] = poolId.split('_');
  if (!region || !poolName) return null;
  return { poolId, clientId, region, poolName };
}

function createCognitoConfigLoader(fetchImpl) {
  let cached = null;
  let expiresAt = 0;

  return async function loadConfig() {
    const now = Date.now();
    if (cached && now < expiresAt) return cached;
    try {
      const res = await fetchImpl(HIVE_SSO_URL, {
        method: 'GET',
        headers: { 'User-Agent': HIVE_USER_AGENT, Accept: 'text/html,*/*' },
      });
      if (res.ok) {
        const parsed = parseSsoHtml(await res.text());
        if (parsed) {
          cached = parsed;
          expiresAt = now + SSO_CONFIG_CACHE_TTL_MS;
          return cached;
        }
      }
    } catch (_) {
      // Fall back to known-good defaults if SSO bootstrap page is unreachable.
    }
    return cached || DEFAULT_COGNITO_CONFIG;
  };
}

class CognitoError extends Error {
  constructor(type, message, status) {
    super(message || type || 'Cognito error');
    this.name = 'CognitoError';
    this.errorType = type || 'UnknownError';
    this.status = status || 400;
  }
}

async function cognitoCall(fetchImpl, region, action, payload) {
  const url = `https://cognito-idp.${region}.amazonaws.com/`;
  const res = await fetchImpl(url, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/x-amz-json-1.1',
      'X-Amz-Target': `AWSCognitoIdentityProviderService.${action}`,
    },
    body: JSON.stringify(payload),
  });
  const text = await res.text();
  let json = {};
  try {
    json = text ? JSON.parse(text) : {};
  } catch (_) {
    json = { message: text.slice(0, 200) };
  }
  if (!res.ok) {
    const rawType =
      (res.headers && typeof res.headers.get === 'function' && res.headers.get('x-amzn-errortype')) ||
      json.__type ||
      'CognitoError';
    const errorType = String(rawType).split('#').pop().split(':')[0];
    throw new CognitoError(errorType, json.message || json.Message || errorType, res.status);
  }
  return json;
}

// ── Hive Beekeeper Normalization & Control Validation ────────────────────────

function normalizeHiveTarget(value) {
  const n = Number(value);
  if (!Number.isFinite(n) || n < 5 || n > 32) {
    throw new KioskProxyError('invalid-argument', 'Target temperature must be 5–32 °C.');
  }
  return Math.round(n * 2) / 2;
}

function parseHiveControl(data) {
  const action = data && data.action;
  if (!HIVE_ACTIONS.has(action)) {
    throw new KioskProxyError('invalid-argument', 'Unknown Hive action.');
  }
  const zoneId = typeof data.zoneId === 'string' && data.zoneId.trim() ? data.zoneId.trim() : null;

  if (action === 'setTarget') {
    return {
      action,
      targetTemp: normalizeHiveTarget(data.targetTemp),
      ...(zoneId ? { zoneId } : {}),
    };
  }
  if (action === 'setMode') {
    if (!HIVE_MODES.has(data.mode)) {
      throw new KioskProxyError('invalid-argument', 'Unknown heating mode.');
    }
    const out = { action, mode: data.mode, ...(zoneId ? { zoneId } : {}) };
    if (data.mode === 'boost') {
      if (data.minutes != null) {
        const mins = Math.round(Number(data.minutes));
        if (!Number.isFinite(mins) || mins < 15 || mins > 360) {
          throw new KioskProxyError('invalid-argument', 'Boost duration must be 15–360 minutes.');
        }
        out.minutes = mins;
      }
      if (data.targetTemp != null) {
        out.targetTemp = normalizeHiveTarget(data.targetTemp);
      }
    }
    return out;
  }
  if (action === 'boostHeating') {
    const mins = data.minutes != null ? Math.round(Number(data.minutes)) : 60;
    if (!Number.isFinite(mins) || mins < 15 || mins > 360) {
      throw new KioskProxyError('invalid-argument', 'Boost duration must be 15–360 minutes.');
    }
    const out = { action, minutes: mins, ...(zoneId ? { zoneId } : {}) };
    if (data.targetTemp != null) {
      out.targetTemp = normalizeHiveTarget(data.targetTemp);
    }
    return out;
  }
  if (action === 'cancelBoost') {
    return { action, ...(zoneId ? { zoneId } : {}) };
  }
  if (action === 'setHotWater') {
    const out = { action };
    if (typeof data.on === 'boolean') out.on = data.on;
    if (typeof data.boost === 'boolean') out.boost = data.boost;
    if (data.minutes != null) {
      const mins = Math.round(Number(data.minutes));
      if (!Number.isFinite(mins) || mins < 15 || mins > 360) {
        throw new KioskProxyError('invalid-argument', 'Hot water boost must be 15–360 minutes.');
      }
      out.minutes = mins;
    }
    if (out.on === undefined && out.boost === undefined) {
      throw new KioskProxyError('invalid-argument', 'Specify hot water on or boost.');
    }
    return out;
  }
  if (action === 'setDevice') {
    if (typeof data.deviceId !== 'string' || !data.deviceId || typeof data.on !== 'boolean') {
      throw new KioskProxyError('invalid-argument', 'Device id and state required.');
    }
    return { action, deviceId: data.deviceId, on: data.on };
  }
  throw new KioskProxyError('invalid-argument', 'Unknown Hive action.');
}

function asNumber(v) {
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
}

function parseHeatingMode(rawMode, boostVal) {
  const isBoost =
    String(rawMode || '').toUpperCase() === 'BOOST' ||
    (boostVal != null && boostVal !== false && boostVal !== 0);
  if (isBoost) return 'boost';
  const upper = String(rawMode || '').toUpperCase();
  if (upper === 'MANUAL') return 'manual';
  if (upper === 'OFF') return 'off';
  return 'schedule';
}

function findOnlineStatus(product, devicesById) {
  if (product && product.props && typeof product.props.online === 'boolean') {
    return product.props.online;
  }
  if (product && product.parent && devicesById.has(product.parent)) {
    const dev = devicesById.get(product.parent);
    if (dev && dev.props && typeof dev.props.online === 'boolean') {
      return dev.props.online;
    }
  }
  if (product && product.id && devicesById.has(product.id)) {
    const dev = devicesById.get(product.id);
    if (dev && dev.props && typeof dev.props.online === 'boolean') {
      return dev.props.online;
    }
  }
  return true;
}

/**
 * Normalizes Hive Beekeeper `/nodes/all?products=true&devices=true&actions=true`
 * into a compact kiosk payload.
 */
function normalizeHiveState(payload, { nowMs = Date.now(), link = null } = {}) {
  const products = Array.isArray(payload && payload.products) ? payload.products : [];
  const devices = Array.isArray(payload && payload.devices) ? payload.devices : [];
  const devicesById = new Map();
  for (const d of devices) {
    if (d && typeof d.id === 'string') devicesById.set(d.id, d);
  }

  const zones = [];
  let hotWater = null;

  for (const p of products) {
    if (!p || typeof p.id !== 'string') continue;
    const type = String(p.type || '').toLowerCase();
    const st = (p.state && typeof p.state === 'object') ? p.state : {};
    const props = (p.props && typeof p.props === 'object') ? p.props : {};

    if (type === 'heating' || type === 'trvcontrol') {
      const currentTemp = asNumber(props.temperature);
      const targetTemp = asNumber(st.target);
      const rawBoost = st.boost;
      const boostMinutes =
        typeof rawBoost === 'number' && rawBoost > 0 ? Math.round(rawBoost) : null;
      const mode = parseHeatingMode(st.mode, rawBoost);
      const heatingOn =
        typeof props.working === 'boolean'
          ? props.working
          : mode !== 'off' &&
            currentTemp != null &&
            targetTemp != null &&
            currentTemp < targetTemp;
      const prev = props.previous && typeof props.previous === 'object' ? props.previous : {};
      zones.push({
        id: p.id,
        type: p.type,
        name: typeof st.name === 'string' && st.name.trim() ? st.name.trim() : 'Heating',
        currentTemp: currentTemp != null ? Math.round(currentTemp * 10) / 10 : null,
        targetTemp: targetTemp != null ? Math.round(targetTemp * 2) / 2 : null,
        mode,
        heatingOn,
        boostMinutesRemaining: mode === 'boost' ? boostMinutes : null,
        boostEndsAt:
          mode === 'boost' && boostMinutes != null
            ? new Date(nowMs + boostMinutes * 60_000).toISOString()
            : null,
        previousMode: typeof prev.mode === 'string' ? prev.mode : null,
        previousTarget: asNumber(prev.target),
        online: findOnlineStatus(p, devicesById),
      });
    } else if (type === 'hotwater' && !hotWater) {
      const rawBoost = st.boost;
      const boostMinutes =
        typeof rawBoost === 'number' && rawBoost > 0 ? Math.round(rawBoost) : null;
      const boost =
        String(st.mode || '').toUpperCase() === 'BOOST' ||
        (rawBoost != null && rawBoost !== false && rawBoost !== 0);
      const upperMode = String(st.mode || '').toUpperCase();
      const upperStatus = String(st.status || '').toUpperCase();
      const isOn = boost || upperStatus === 'ON' || upperMode === 'MANUAL';
      const prev = props.previous && typeof props.previous === 'object' ? props.previous : {};
      hotWater = {
        id: p.id,
        type: p.type,
        name: typeof st.name === 'string' && st.name.trim() ? st.name.trim() : 'Hot Water',
        mode: upperMode || 'SCHEDULE',
        isOn,
        boost,
        boostMinutesRemaining: boost ? boostMinutes : null,
        previousMode: typeof prev.mode === 'string' ? prev.mode : null,
        online: findOnlineStatus(p, devicesById),
      };
    }
  }

  // Prefer main 'heating' product first, then TRVs.
  zones.sort((a, b) => {
    const aMain = a.type.toLowerCase() === 'heating' ? 0 : 1;
    const bMain = b.type.toLowerCase() === 'heating' ? 0 : 1;
    return aMain - bMain;
  });

  const primary = zones[0] || null;
  return {
    connected: true,
    reason: null,
    message: primary ? null : 'No Hive heating zones found on this account.',
    currentTemp: primary ? primary.currentTemp : null,
    targetTemp: primary ? primary.targetTemp : null,
    mode: primary ? primary.mode : 'off',
    heatingOn: primary ? primary.heatingOn : false,
    boostEndsAt: primary ? primary.boostEndsAt : null,
    boostMinutesRemaining: primary ? primary.boostMinutesRemaining : null,
    online: primary ? primary.online : true,
    hasHotWater: hotWater != null,
    hotWaterOn: hotWater ? hotWater.isOn : false,
    hotWaterBoost: hotWater ? hotWater.boost : false,
    hotWaterBoostMinutes: hotWater ? hotWater.boostMinutesRemaining : null,
    zones,
    hotWater,
    link,
  };
}

// ── Cloud Functions Factory ──────────────────────────────────────────────────

function createHiveFunctions({
  assertHubMember,
  firestore,
  fetchImpl = global.fetch,
  region = 'europe-west2',
} = {}) {
  const loadCognitoConfig = createCognitoConfigLoader(fetchImpl);
  const stateCache = new Map(); // hubId -> { fetchedAt, raw, normalized }

  const tokenRef = (hubId) => firestore().doc(`kioskPrivate/hive/hubs/${hubId}`);
  const pendingRef = (hubId) => firestore().doc(`kioskPrivate/hive/pending/${hubId}`);

  function wrap(error) {
    if (error instanceof HttpsError) return error;
    if (error instanceof KioskProxyError) {
      return new HttpsError(error.code, error.message, error.details);
    }
    if (error && error.name === 'MembershipError') {
      return new HttpsError(error.code || 'permission-denied', error.message);
    }
    return new HttpsError('internal', 'Hive kiosk proxy failed.');
  }

  async function requireMember(request, action) {
    const uid = request.auth && request.auth.uid;
    if (!uid) {
      throw new HttpsError('unauthenticated', `Sign in to ${action}.`);
    }
    const hubId = request.data && request.data.hubId;
    await assertHubMember(uid, hubId, firestore(), action);
    return { uid, hubId };
  }

  function linkSummary(hubId, doc) {
    return {
      hubId,
      linked: Boolean(doc && doc.refreshToken),
      email: (doc && doc.email) || null,
      linkedBy: (doc && doc.linkedBy) || null,
      linkedAt: (doc && doc.linkedAt) || null,
      linkId: (doc && doc.linkId) || null,
    };
  }

  async function readTokens(hubId) {
    const snap = await tokenRef(hubId).get();
    const data = snap.exists ? snap.data() || {} : null;
    return data && data.refreshToken ? data : null;
  }

  async function finalizeAuthAndSave({ hubId, uid, email, username, authResult, cfg }) {
    const idToken = authResult && authResult.IdToken;
    const accessToken = authResult && authResult.AccessToken;
    const refreshToken = authResult && authResult.RefreshToken;
    const expiresIn = Number(authResult && authResult.ExpiresIn) || 3600;
    if (!idToken || !accessToken || !refreshToken) {
      throw new KioskProxyError('internal', 'Hive did not return session tokens.');
    }

    let deviceKey = null;
    let deviceGroupKey = null;
    let devicePassword = null;

    const meta = authResult.NewDeviceMetadata;
    if (meta && meta.DeviceKey && meta.DeviceGroupKey) {
      try {
        const verifier = generateDeviceVerifier(meta.DeviceGroupKey, meta.DeviceKey);
        await cognitoCall(fetchImpl, cfg.region, 'ConfirmDevice', {
          AccessToken: accessToken,
          DeviceKey: meta.DeviceKey,
          DeviceName: 'LoveHub Kiosk',
          DeviceSecretVerifierConfig: verifier.deviceSecretVerifierConfig,
        });
        await cognitoCall(fetchImpl, cfg.region, 'UpdateDeviceStatus', {
          AccessToken: accessToken,
          DeviceKey: meta.DeviceKey,
          DeviceRememberedStatus: 'remembered',
        });
        deviceKey = meta.DeviceKey;
        deviceGroupKey = meta.DeviceGroupKey;
        devicePassword = verifier.devicePassword;
      } catch (err) {
        // Non-fatal: tokens still work, device remembrance just couldn't be confirmed.
        console.warn('Hive device registration skipped:', err && err.errorType ? err.errorType : 'error');
      }
    }

    const record = {
      linkId: crypto.randomBytes(12).toString('hex'),
      email,
      username,
      idToken,
      accessToken,
      refreshToken,
      expiresAtMs: Date.now() + expiresIn * 1000,
      deviceKey,
      deviceGroupKey,
      devicePassword,
      linkedBy: uid,
      linkedAt: new Date().toISOString(),
    };

    await tokenRef(hubId).set(record);
    await pendingRef(hubId).delete().catch(() => {});
    invalidateStateCache(hubId);
    return record;
  }

  async function refreshHubTokens(hubId, current) {
    const cfg = await loadCognitoConfig();
    const authParams = { REFRESH_TOKEN: current.refreshToken };
    if (current.deviceKey) authParams.DEVICE_KEY = current.deviceKey;

    let res;
    try {
      res = await cognitoCall(fetchImpl, cfg.region, 'InitiateAuth', {
        ClientId: cfg.clientId,
        AuthFlow: 'REFRESH_TOKEN_AUTH',
        AuthParameters: authParams,
      });
    } catch (err) {
      if (err instanceof CognitoError && err.errorType === 'NotAuthorizedException') {
        throw new KioskProxyError('unauthenticated', 'Hive session expired. Link Hive again.', {
          status: 'auth_expired',
        });
      }
      throw new KioskProxyError('unavailable', 'Could not refresh Hive session.', {
        status: 'transient',
      });
    }

    const ar = res && res.AuthenticationResult;
    if (!ar || !ar.IdToken) {
      throw new KioskProxyError('unauthenticated', 'Hive session expired. Link Hive again.', {
        status: 'auth_expired',
      });
    }

    const updated = {
      ...current,
      idToken: ar.IdToken,
      accessToken: ar.AccessToken || current.accessToken,
      expiresAtMs: Date.now() + (Number(ar.ExpiresIn) || 3600) * 1000,
    };

    // Guard against clobbering an unlink or replacement link.
    await firestore().runTransaction(async (tx) => {
      const snap = await tx.get(tokenRef(hubId));
      const latest = snap.exists ? snap.data() || {} : null;
      if (!latest || latest.linkId !== current.linkId) return;
      tx.set(tokenRef(hubId), {
        ...latest,
        idToken: updated.idToken,
        accessToken: updated.accessToken,
        expiresAtMs: updated.expiresAtMs,
      });
    });

    return updated;
  }

  async function beekeeperFetch(hubId, tokens, method, path, body = null) {
    let active = tokens;
    if (!active.idToken || Date.now() >= (Number(active.expiresAtMs) || 0) - TOKEN_REFRESH_SKEW_MS) {
      active = await refreshHubTokens(hubId, active);
    }

    const doReq = (idToken) =>
      fetchImpl(`${HIVE_BEEKEEPER_BASE}${path}`, {
        method,
        headers: {
          'Content-Type': 'application/json',
          Accept: '*/*',
          'User-Agent': HIVE_USER_AGENT,
          Authorization: idToken,
        },
        ...(body != null ? { body: JSON.stringify(body) } : {}),
      });

    let res = await doReq(active.idToken);
    if (res.status === 401 || res.status === 403) {
      active = await refreshHubTokens(hubId, active);
      res = await doReq(active.idToken);
    }
    return { res, tokens: active };
  }

  // hubId -> Promise of an in-flight Hive read, so concurrent clients share it.
  const inflightReads = new Map();
  // hubId -> { until, failures } after Hive answers 429 / throttles.
  const hiveBackoff = new Map();
  // Bumped when a hub's cache is invalidated so a read that started earlier
  // cannot write stale data back into the cache.
  const cacheGeneration = new Map();

  function invalidateStateCache(hubId) {
    stateCache.delete(hubId);
    cacheGeneration.set(hubId, (cacheGeneration.get(hubId) || 0) + 1);
  }

  function backoffError(hubId) {
    const b = hiveBackoff.get(hubId);
    if (!b || Date.now() >= b.until) return null;
    const retryAfter = Math.max(1, Math.ceil((b.until - Date.now()) / 1000));
    return new KioskProxyError(
      'resource-exhausted',
      `Hive is receiving too many requests. Try again in ${retryAfter}s.`,
      { status: 'rate_limited', retryAfter },
    );
  }

  function noteHiveThrottle(hubId, res) {
    const prev = hiveBackoff.get(hubId);
    const failures = (prev && Date.now() < prev.until + 10 * 60_000 ? prev.failures : 0) + 1;
    let seconds = Math.min(15 * 60, 30 * 2 ** Math.min(failures - 1, 6));
    const header = res && res.headers && typeof res.headers.get === 'function'
      ? Number(res.headers.get('retry-after'))
      : NaN;
    if (Number.isFinite(header) && header > 0) seconds = Math.max(seconds, Math.ceil(header));
    hiveBackoff.set(hubId, { until: Date.now() + seconds * 1000, failures });
    console.warn(JSON.stringify({ message: 'Hive rate limited', hubId, seconds, failures }));
  }

  async function readHiveState(hubId, tokens) {
    const generation = cacheGeneration.get(hubId) || 0;
    const { res } = await beekeeperFetch(
      hubId,
      tokens,
      'GET',
      '/nodes/all?products=true&devices=true&actions=true',
    );
    if (res.status === 401 || res.status === 403) {
      throw new KioskProxyError('unauthenticated', 'Hive session expired. Link Hive again.', {
        status: 'auth_expired',
      });
    }
    if (res.status === 429) {
      noteHiveThrottle(hubId, res);
      throw backoffError(hubId);
    }
    if (!res.ok) {
      console.error('Hive nodes/all failed', JSON.stringify({ status: res.status }));
      throw new KioskProxyError('unavailable', 'Could not reach Hive right now.', {
        status: 'transient',
        providerStatus: res.status,
      });
    }
    const raw = await res.json();
    if ((cacheGeneration.get(hubId) || 0) === generation) {
      stateCache.set(hubId, { fetchedAt: Date.now(), linkId: tokens.linkId, raw });
    }
    hiveBackoff.delete(hubId);
    return raw;
  }

  async function fetchRawState(hubId, tokens, { forceRefresh = false } = {}) {
    const cached = stateCache.get(hubId);
    const fresh =
      cached &&
      cached.linkId === tokens.linkId &&
      Date.now() - cached.fetchedAt < STATE_CACHE_TTL_MS;
    if (!forceRefresh && fresh) return cached.raw;

    const limited = backoffError(hubId);
    if (limited) {
      // Serve the last good reading while Hive is throttling us.
      if (cached && cached.linkId === tokens.linkId) return cached.raw;
      throw limited;
    }

    const pending = inflightReads.get(hubId);
    const generation = cacheGeneration.get(hubId) || 0;
    if (pending && pending.generation === generation) {
      return pending.promise;
    }
    if (pending) {
      // Let an older read finish first so it cannot land after ours.
      try {
        await pending.promise;
      } catch (_) {
        // Ignore; we are about to read again.
      }
    }

    const entry = { startedAt: Date.now(), generation, promise: null };
    entry.promise = readHiveState(hubId, tokens).finally(() => {
      if (inflightReads.get(hubId) === entry) inflightReads.delete(hubId);
    });
    inflightReads.set(hubId, entry);
    return entry.promise;
  }

  const callOpts = { region, cors: true, enforceAppCheck: false };

  return {
    kioskHiveLinkStart: onCall(callOpts, async (request) => {
      try {
        const { uid, hubId } = await requireMember(request, 'link Hive');
        const email =
          typeof request.data?.email === 'string' ? request.data.email.trim() : '';
        const password =
          typeof request.data?.password === 'string' ? request.data.password : '';
        if (!email || !email.includes('@') || !password) {
          throw new KioskProxyError('invalid-argument', 'Enter your Hive email and password.');
        }

        const cfg = await loadCognitoConfig();
        const srp = createSrpSession();

        let initRes;
        try {
          initRes = await cognitoCall(fetchImpl, cfg.region, 'InitiateAuth', {
            AuthFlow: 'USER_SRP_AUTH',
            ClientId: cfg.clientId,
            AuthParameters: {
              USERNAME: email,
              SRP_A: srp.largeAHex,
            },
          });
        } catch (err) {
          if (
            err instanceof CognitoError &&
            (err.errorType === 'UserNotFoundException' ||
              err.errorType === 'NotAuthorizedException')
          ) {
            throw new KioskProxyError('unauthenticated', 'Incorrect Hive email or password.', {
              status: 'invalid_credentials',
            });
          }
          console.error('Hive InitiateAuth failed', JSON.stringify({ type: err && err.errorType }));
          throw new KioskProxyError('unavailable', 'Could not reach Hive sign-in right now.', {
            status: 'transient',
          });
        }

        if (initRes.ChallengeName !== 'PASSWORD_VERIFIER' || !initRes.ChallengeParameters) {
          throw new KioskProxyError(
            'failed-precondition',
            `Unexpected Hive sign-in step (${initRes.ChallengeName || 'unknown'}).`,
          );
        }

        const params = initRes.ChallengeParameters;
        const srpUser = params.USER_ID_FOR_SRP || params.USERNAME || email;
        const timestamp = formatCognitoTimestamp(new Date());
        const signature = computeSrpSignature({
          srp,
          prefix: cfg.poolName,
          username: srpUser,
          password,
          srpBHex: params.SRP_B,
          saltHex: params.SALT,
          secretBlockB64: params.SECRET_BLOCK,
          timestamp,
        });

        let verifyRes;
        try {
          verifyRes = await cognitoCall(fetchImpl, cfg.region, 'RespondToAuthChallenge', {
            ClientId: cfg.clientId,
            ChallengeName: 'PASSWORD_VERIFIER',
            ChallengeResponses: {
              TIMESTAMP: timestamp,
              USERNAME: srpUser,
              PASSWORD_CLAIM_SECRET_BLOCK: params.SECRET_BLOCK,
              PASSWORD_CLAIM_SIGNATURE: signature,
            },
          });
        } catch (err) {
          if (
            err instanceof CognitoError &&
            (err.errorType === 'NotAuthorizedException' ||
              err.errorType === 'UserNotFoundException')
          ) {
            throw new KioskProxyError('unauthenticated', 'Incorrect Hive email or password.', {
              status: 'invalid_credentials',
            });
          }
          console.error('Hive PASSWORD_VERIFIER failed', JSON.stringify({ type: err && err.errorType }));
          throw new KioskProxyError('unavailable', 'Hive sign-in failed. Try again.', {
            status: 'transient',
          });
        }

        if (verifyRes.ChallengeName === 'SMS_MFA' && verifyRes.Session) {
          await pendingRef(hubId).set({
            email,
            username: srpUser,
            session: verifyRes.Session,
            startedBy: uid,
            createdAtMs: Date.now(),
          });
          return {
            status: 'challenge',
            challenge: 'SMS_MFA',
            session: verifyRes.Session,
            destination:
              (verifyRes.ChallengeParameters &&
                verifyRes.ChallengeParameters.CODE_DELIVERY_DESTINATION) ||
              null,
          };
        }

        if (verifyRes.AuthenticationResult) {
          const saved = await finalizeAuthAndSave({
            hubId,
            uid,
            email,
            username: srpUser,
            authResult: verifyRes.AuthenticationResult,
            cfg,
          });
          return { status: 'linked', link: linkSummary(hubId, saved) };
        }

        throw new KioskProxyError(
          'failed-precondition',
          `Unsupported Hive sign-in challenge (${verifyRes.ChallengeName || 'unknown'}).`,
        );
      } catch (error) {
        throw wrap(error);
      }
    }),

    kioskHiveLinkVerify: onCall(callOpts, async (request) => {
      try {
        const { uid, hubId } = await requireMember(request, 'verify Hive sign-in');
        const session =
          typeof request.data?.session === 'string' ? request.data.session.trim() : '';
        const code =
          typeof request.data?.code === 'string'
            ? request.data.code.replace(/\s+/g, '')
            : '';
        if (!session || !/^\d{4,8}$/.test(code)) {
          throw new KioskProxyError('invalid-argument', 'Enter the SMS code from Hive.');
        }

        const pendingSnap = await pendingRef(hubId).get();
        const pending = pendingSnap.exists ? pendingSnap.data() || {} : null;
        if (
          !pending ||
          pending.session !== session ||
          Date.now() - Number(pending.createdAtMs || 0) > PENDING_CHALLENGE_TTL_MS
        ) {
          throw new KioskProxyError(
            'failed-precondition',
            'That sign-in code has expired. Start Hive linking again.',
            { status: 'challenge_expired' },
          );
        }

        const cfg = await loadCognitoConfig();
        let verifyRes;
        try {
          verifyRes = await cognitoCall(fetchImpl, cfg.region, 'RespondToAuthChallenge', {
            ClientId: cfg.clientId,
            ChallengeName: 'SMS_MFA',
            Session: session,
            ChallengeResponses: {
              SMS_MFA_CODE: code,
              USERNAME: pending.username,
            },
          });
        } catch (err) {
          if (
            err instanceof CognitoError &&
            (err.errorType === 'CodeMismatchException' ||
              err.errorType === 'NotAuthorizedException' ||
              err.errorType === 'ExpiredCodeException')
          ) {
            throw new KioskProxyError(
              'unauthenticated',
              'That SMS code was not accepted. Check the code or start again.',
              { status: 'invalid_code' },
            );
          }
          console.error('Hive SMS_MFA failed', JSON.stringify({ type: err && err.errorType }));
          throw new KioskProxyError('unavailable', 'Could not verify the SMS code right now.', {
            status: 'transient',
          });
        }

        if (!verifyRes || !verifyRes.AuthenticationResult) {
          throw new KioskProxyError('unauthenticated', 'Hive did not complete sign-in.', {
            status: 'invalid_code',
          });
        }

        const saved = await finalizeAuthAndSave({
          hubId,
          uid,
          email: pending.email,
          username: pending.username,
          authResult: verifyRes.AuthenticationResult,
          cfg,
        });
        return { status: 'linked', link: linkSummary(hubId, saved) };
      } catch (error) {
        throw wrap(error);
      }
    }),

    kioskHiveUnlink: onCall(callOpts, async (request) => {
      try {
        const { hubId } = await requireMember(request, 'unlink Hive');
        await tokenRef(hubId).delete().catch(() => {});
        await pendingRef(hubId).delete().catch(() => {});
        invalidateStateCache(hubId);
        return { ok: true, link: linkSummary(hubId, null) };
      } catch (error) {
        throw wrap(error);
      }
    }),

    kioskHiveState: onCall(callOpts, async (request) => {
      try {
        const { hubId } = await requireMember(request, 'read Hive');
        const tokens = await readTokens(hubId);
        const link = linkSummary(hubId, tokens);
        if (!tokens) {
          return {
            connected: false,
            reason: 'not_linked',
            message: 'Link your Hive account to control heating from the kiosk.',
            zones: [],
            hotWater: null,
            hasHotWater: false,
            link,
          };
        }
        const forceRefresh = request.data && request.data.forceRefresh === true;
        try {
          const raw = await fetchRawState(hubId, tokens, { forceRefresh });
          return normalizeHiveState(raw, { link });
        } catch (err) {
          if (err instanceof KioskProxyError && err.details && err.details.status === 'auth_expired') {
            return {
              connected: false,
              reason: 'auth_expired',
              message: err.message,
              zones: [],
              hotWater: null,
              hasHotWater: false,
              link,
            };
          }
          throw err;
        }
      } catch (error) {
        throw wrap(error);
      }
    }),

    kioskHiveControl: onCall(callOpts, async (request) => {
      try {
        const { hubId } = await requireMember(request, 'control Hive');
        const tokens = await readTokens(hubId);
        if (!tokens) {
          throw new KioskProxyError('failed-precondition', 'Hive is not linked for this hub.', {
            status: 'not_linked',
          });
        }
        const control = parseHiveControl(request.data);
        const raw = await fetchRawState(hubId, tokens);
        const state = normalizeHiveState(raw, { link: linkSummary(hubId, tokens) });

        let targetNode = null;
        let payload = null;

        if (control.action === 'setHotWater') {
          if (!state.hotWater) {
            throw new KioskProxyError('failed-precondition', 'No Hive hot water controller found.');
          }
          targetNode = state.hotWater;
          if (control.boost === true) {
            payload = { mode: 'BOOST', boost: control.minutes || 60 };
          } else if (control.boost === false) {
            const prev = (state.hotWater.previousMode || 'SCHEDULE').toUpperCase();
            payload = { mode: prev === 'BOOST' ? 'SCHEDULE' : prev };
          } else if (control.on === true) {
            payload = { mode: 'MANUAL' };
          } else if (control.on === false) {
            payload = { mode: 'OFF' };
          }
        } else if (control.action === 'setDevice') {
          throw new KioskProxyError('unimplemented', 'Hive smart-plug switching is not enabled yet.');
        } else {
          const zone = control.zoneId
            ? state.zones.find((z) => z.id === control.zoneId)
            : state.zones[0];
          if (!zone) {
            throw new KioskProxyError('failed-precondition', 'No Hive heating zone found.');
          }
          targetNode = zone;
          if (control.action === 'setTarget') {
            payload = { target: control.targetTemp };
          } else if (control.action === 'setMode') {
            if (control.mode === 'boost') {
              const boostTarget =
                control.targetTemp != null
                  ? control.targetTemp
                  : Math.max(22, Number(zone.targetTemp || 20));
              payload = {
                mode: 'BOOST',
                boost: control.minutes || 60,
                target: normalizeHiveTarget(boostTarget),
              };
            } else {
              payload = { mode: control.mode.toUpperCase() };
            }
          } else if (control.action === 'boostHeating') {
            const boostTarget =
              control.targetTemp != null
                ? control.targetTemp
                : Math.max(22, Number(zone.targetTemp || 20));
            payload = {
              mode: 'BOOST',
              boost: control.minutes || 60,
              target: normalizeHiveTarget(boostTarget),
            };
          } else if (control.action === 'cancelBoost') {
            const prevMode = (zone.previousMode || 'SCHEDULE').toUpperCase();
            const safeMode = prevMode === 'BOOST' ? 'SCHEDULE' : prevMode;
            payload = { mode: safeMode };
            if ((safeMode === 'MANUAL' || safeMode === 'OFF') && zone.previousTarget != null) {
              payload.target = normalizeHiveTarget(zone.previousTarget);
            }
          }
        }

        const { res } = await beekeeperFetch(
          hubId,
          tokens,
          'POST',
          `/nodes/${encodeURIComponent(targetNode.type)}/${encodeURIComponent(targetNode.id)}`,
          payload,
        );
        if (res.status === 401 || res.status === 403) {
          throw new KioskProxyError('unauthenticated', 'Hive session expired. Link Hive again.', {
            status: 'auth_expired',
          });
        }
        if (res.status === 429) {
          noteHiveThrottle(hubId, res);
          throw backoffError(hubId);
        }
        if (!res.ok) {
          console.error('Hive setState failed', JSON.stringify({ action: control.action, status: res.status }));
          throw new KioskProxyError('unavailable', 'Hive did not accept that change.', {
            status: res.status >= 500 ? 'transient' : 'control_rejected',
            providerStatus: res.status,
          });
        }

        invalidateStateCache(hubId);
        // Best-effort fresh state so the UI updates immediately.
        try {
          const fresh = await fetchRawState(hubId, tokens, { forceRefresh: true });
          return { ok: true, state: normalizeHiveState(fresh, { link: linkSummary(hubId, tokens) }) };
        } catch (_) {
          return { ok: true };
        }
      } catch (error) {
        throw wrap(error);
      }
    }),
  };
}

module.exports = {
  DEFAULT_COGNITO_CONFIG,
  HIVE_SSO_URL,
  HIVE_BEEKEEPER_BASE,
  parseSsoHtml,
  formatCognitoTimestamp,
  createSrpSession,
  computeSrpSignature,
  generateDeviceVerifier,
  cognitoCall,
  normalizeHiveTarget,
  parseHiveControl,
  normalizeHiveState,
  createHiveFunctions,
};
