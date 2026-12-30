'use strict';

// LoveHub home-kiosk backend proxy (Spotify + Hive).
//
// Security model
// - Callable endpoints require a Firebase Auth ID token (checked by the
//   callable protocol).
// - Spotify is linked per LoveHub user: every signed-in user can link their
//   OWN Spotify account. Tokens live server-side only, in
//   `kioskPrivate/spotify/users/{uid}` (deny-all `kioskPrivate/{document=**}`).
// - A hub chooses which member's linked account its kiosk controls via the
//   non-secret pointer `sharedHubs/{hubId}.kioskSpotifyUid`. With no pointer,
//   the kiosk uses the signed-in user's own account. Playback calls are
//   allowed for the account owner, or for members of a hub whose pointer
//   names that account.
// - Legacy hub tokens in `kioskPrivate/{hubId}.spotify` are still read as a
//   fallback (none exist in production).
// - App credentials (Spotify client id/secret) are read from runtime
//   environment variables, never from client code or git. They are optional:
//   until they exist the Spotify/Hive endpoints answer 503 not_configured.

const crypto = require('node:crypto');
const {
  VOLUME_DISALLOWED_MESSAGE,
  providerError,
  createCooldowns,
  logProviderFailure,
} = require('./kiosk_media_errors');

const SPOTIFY_AUTH_URL = 'https://accounts.spotify.com/authorize';
const SPOTIFY_TOKEN_URL = 'https://accounts.spotify.com/api/token';
const SPOTIFY_API = 'https://api.spotify.com/v1';
const SPOTIFY_SCOPES = [
  'user-read-playback-state',
  'user-modify-playback-state',
  'user-read-currently-playing',
].join(' ');

const SPOTIFY_ACTIONS = new Set([
  'play',
  'pause',
  'next',
  'previous',
  'volume',
  'transfer',
]);

const HIVE_MODES = new Set(['schedule', 'manual', 'boost', 'off']);

class KioskProxyError extends Error {
  constructor(code, message, details) {
    super(message);
    this.name = 'KioskProxyError';
    this.code = code;
    this.details = details;
  }
}

/** Signed OAuth `state`: hubId.uid.nonce.hmac, so the callback cannot be forged. */
function signOAuthState({ hubId, uid, nonce }, secret) {
  if (!secret) throw new KioskProxyError('failed-precondition', 'OAuth state secret missing.');
  const payload = [hubId, uid, nonce].map(encodeURIComponent).join('.');
  const mac = crypto.createHmac('sha256', secret).update(payload).digest('base64url');
  return `${payload}.${mac}`;
}

function verifyOAuthState(state, secret, { maxAgeMs = 10 * 60_000, now = Date.now() } = {}) {
  if (typeof state !== 'string') return null;
  const parts = state.split('.');
  if (parts.length !== 4) return null;
  const payload = parts.slice(0, 3).join('.');
  const expected = crypto.createHmac('sha256', secret).update(payload).digest('base64url');
  const a = Buffer.from(parts[3]);
  const b = Buffer.from(expected);
  if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) return null;
  const [hubId, uid, nonce] = parts.slice(0, 3).map(decodeURIComponent);
  const issued = Number(String(nonce).split('-')[0]);
  if (!Number.isFinite(issued) || now - issued > maxAgeMs) return null;
  return { hubId, uid };
}

function buildSpotifyAuthorizeUrl({ clientId, redirectUri, state }) {
  const url = new URL(SPOTIFY_AUTH_URL);
  url.searchParams.set('response_type', 'code');
  url.searchParams.set('client_id', clientId);
  url.searchParams.set('scope', SPOTIFY_SCOPES);
  url.searchParams.set('redirect_uri', redirectUri);
  url.searchParams.set('state', state);
  return url.toString();
}

/** Validates a playback control request from the kiosk. */
function parseSpotifyControl(data) {
  const action = data && data.action;
  if (!SPOTIFY_ACTIONS.has(action)) {
    throw new KioskProxyError('invalid-argument', 'Unknown playback action.');
  }
  const out = { action };
  if (action === 'volume') {
    const v = Number(data.volumePercent);
    if (!Number.isFinite(v) || v < 0 || v > 100) {
      throw new KioskProxyError('invalid-argument', 'Volume must be 0–100.');
    }
    out.volumePercent = Math.round(v);
    if (data.deviceId !== undefined && data.deviceId !== null && data.deviceId !== '') {
      if (typeof data.deviceId !== 'string') {
        throw new KioskProxyError('invalid-argument', 'Invalid speaker.');
      }
      out.deviceId = data.deviceId;
    }
  }
  if (action === 'transfer') {
    if (typeof data.deviceId !== 'string' || !data.deviceId) {
      throw new KioskProxyError('invalid-argument', 'Missing speaker.');
    }
    out.deviceId = data.deviceId;
  }
  return out;
}

/** Maps a validated control onto a Spotify Web API request. */
function spotifyControlRequest(control) {
  switch (control.action) {
    case 'play':
      return { method: 'PUT', path: '/me/player/play' };
    case 'pause':
      return { method: 'PUT', path: '/me/player/pause' };
    case 'next':
      return { method: 'POST', path: '/me/player/next' };
    case 'previous':
      return { method: 'POST', path: '/me/player/previous' };
    case 'volume': {
      const query = new URLSearchParams({
        volume_percent: String(Math.round(control.volumePercent)),
      });
      if (control.deviceId) query.set('device_id', control.deviceId);
      return { method: 'PUT', path: '/me/player/volume?' + query.toString() };
    }
    case 'transfer':
      return {
        method: 'PUT',
        path: '/me/player',
        body: { device_ids: [control.deviceId], play: true },
      };
    default:
      throw new KioskProxyError('invalid-argument', 'Unknown playback action.');
  }
}

/** Normalises Spotify's /me/player response for the kiosk panel. */
function normalizeSpotifyState(player, devices) {
  const item = player && player.item;
  const list = (devices && devices.devices) || [];
  const device = (player && player.device) || list.find((d) => d.is_active) || null;
  const listed = device && list.find(
    (d) => (device.id && d.id === device.id) || (!device.id && d.is_active),
  );
  const supportsVolume = !(
    (device && device.supports_volume === false) ||
    (listed && listed.supports_volume === false) ||
    (player && player.actions && player.actions.disallows &&
      player.actions.disallows.set_volume === true)
  );
  return {
    connected: true,
    isPlaying: Boolean(player && player.is_playing),
    activeDeviceId: device && typeof device.id === 'string' ? device.id : null,
    activeDeviceName: device && device.name ? device.name : null,
    supportsVolume,
    positionMs: (player && player.progress_ms) || 0,
    volumePercent:
      player && player.device && typeof player.device.volume_percent === 'number'
        ? player.device.volume_percent
        : null,
    track: item
      ? {
          title: item.name,
          artist: (item.artists || []).map((a) => a.name).join(', '),
          album: item.album ? item.album.name : '',
          durationMs: item.duration_ms || 0,
          artUrl:
            item.album && item.album.images && item.album.images[0]
              ? item.album.images[0].url
              : null,
        }
      : null,
    devices: ((devices && devices.devices) || []).map((d) => ({
      id: d.id,
      name: d.name,
      type: d.type,
      isActive: Boolean(d.is_active),
      volumePercent: d.volume_percent,
      supportsVolume: d.supports_volume !== false,
    })),
  };
}

/** Validates a Hive heating/home control request from the kiosk. */
function parseHiveControl(data) {
  const action = data && data.action;
  switch (action) {
    case 'setTarget': {
      const t = Number(data.targetTemp);
      if (!Number.isFinite(t) || t < 5 || t > 32) {
        throw new KioskProxyError('invalid-argument', 'Target must be 5–32 °C.');
      }
      return { action, targetTemp: Math.round(t * 2) / 2 };
    }
    case 'setMode':
      if (!HIVE_MODES.has(data.mode)) {
        throw new KioskProxyError('invalid-argument', 'Unknown heating mode.');
      }
      return { action, mode: data.mode };
    case 'hotWater':
      return {
        action,
        on: typeof data.on === 'boolean' ? data.on : undefined,
        boost: typeof data.boost === 'boolean' ? data.boost : undefined,
      };
    case 'setDevice':
      if (typeof data.deviceId !== 'string' || typeof data.on !== 'boolean') {
        throw new KioskProxyError('invalid-argument', 'Missing device or state.');
      }
      return { action, deviceId: data.deviceId, on: data.on };
    default:
      throw new KioskProxyError('invalid-argument', 'Unknown Hive action.');
  }
}

/**
 * Hive adapter placeholder. Hive has no public API; community clients use
 * the Cognito login + Beekeeper endpoints. Wire this once Tom completes the
 * one-time Hive login + 2FA, storing the refresh session server-side.
 */
const hiveAdapter = {
  async readState() {
    throw new KioskProxyError('unavailable', 'Hive is not configured yet.');
  },
  async applyControl() {
    throw new KioskProxyError('unavailable', 'Hive is not configured yet.');
  },
};

/**
 * Runtime config, read from environment variables (functions/.env.<project>
 * or Secret Manager bindings added later). Deliberately NOT `defineSecret`:
 * a declared secret that does not exist yet makes `firebase deploy` fail,
 * and the Spotify credentials do not exist until Tom creates the app.
 */
function readKioskConfig(env = process.env) {
  const pick = (k) => (typeof env[k] === 'string' && env[k].trim() ? env[k].trim() : '');
  return {
    spotifyClientId: pick('SPOTIFY_CLIENT_ID'),
    spotifyClientSecret: pick('SPOTIFY_CLIENT_SECRET'),
    oauthStateSecret: pick('KIOSK_OAUTH_STATE_SECRET'),
  };
}

function spotifyConfigured(cfg) {
  return Boolean(cfg.spotifyClientId && cfg.spotifyClientSecret && cfg.oauthStateSecret);
}

const KIOSK_CALLBACK_URL =
  'https://europe-west2-lovehub-26107.cloudfunctions.net/kioskSpotifyAuthCallback';

/**
 * Builds the Cloud Functions. Called lazily so requiring this module for
 * unit tests does not need firebase-functions.
 */
function createKioskFunctions({ assertHubMember, firestore, env = process.env }) {
  const { onCall, onRequest, HttpsError } = require('firebase-functions/v2/https');
  const region = 'europe-west2';
  const config = () => readKioskConfig(env);
  const cooldowns = createCooldowns(KioskProxyError, 'Spotify');
  const accountKey = (account) => account.kind === 'legacy'
    ? 'legacy:' + account.hubId
    : 'user:' + account.uid;

  const NOT_ALLOWLISTED =
    'Spotify has not allowed this account yet. Ask Tom to add your Spotify email to LoveHub.';

  function notConfigured(what) {
    return new HttpsError('unavailable', `${what} is not configured yet.`, {
      status: 'not_configured',
    });
  }

  function requireAuth(request, action) {
    const uid = request.auth && request.auth.uid;
    if (!uid) throw new HttpsError('unauthenticated', `Sign in to ${action}.`);
    return uid;
  }

  async function requireMember(request, action) {
    const uid = requireAuth(request, action);
    const hubId = request.data && request.data.hubId;
    try {
      await assertHubMember(uid, hubId, firestore(), action);
    } catch (error) {
      throw new HttpsError(error.code || 'permission-denied', error.message);
    }
    return { uid, hubId };
  }

  /** Optional hubId: verified membership when present. */
  async function optionalHub(request, uid, action) {
    const hubId = request.data && request.data.hubId;
    if (hubId === undefined || hubId === null || hubId === '') return null;
    try {
      await assertHubMember(uid, hubId, firestore(), action);
    } catch (error) {
      throw new HttpsError(error.code || 'permission-denied', error.message);
    }
    return hubId;
  }

  function wrap(error) {
    if (error instanceof HttpsError) return error;
    if (error instanceof KioskProxyError) {
      return new HttpsError(error.code, error.message, error.details);
    }
    return new HttpsError('internal', 'Kiosk proxy error.');
  }

  const db = () => firestore();
  const userTokenRef = (uid) => db().doc(`kioskPrivate/spotify/users/${uid}`);
  const hubRef = (hubId) => db().collection('sharedHubs').doc(hubId);

  async function readUserTokens(uid) {
    const snap = await userTokenRef(uid).get();
    if (!snap.exists) return null;
    const data = snap.data() || {};
    return data.refreshToken ? data : null;
  }

  async function hubInfo(hubId) {
    const snap = await hubRef(hubId).get();
    const data = snap.exists ? snap.data() || {} : {};
    const profiles = data.memberProfiles && typeof data.memberProfiles === 'object' ? data.memberProfiles : {};
    const members = Array.isArray(data.members) ? data.members.filter((m) => typeof m === 'string') : Object.keys(profiles);
    const pointer = typeof data.kioskSpotifyUid === 'string' && data.kioskSpotifyUid ? data.kioskSpotifyUid : null;
    return { members, profiles, pointer };
  }

  function memberName(info, uid) {
    const p = info && info.profiles && info.profiles[uid];
    return (p && typeof p.displayName === 'string' && p.displayName) || null;
  }

  /**
   * Which Spotify account a playback request controls.
   * Returns { kind: 'user', uid } | { kind: 'legacy', hubId } | null.
   */
  async function resolveAccount(callerUid, hubId) {
    if (hubId) {
      const info = await hubInfo(hubId);
      if (info.pointer && info.members.includes(info.pointer)) {
        return { kind: 'user', uid: info.pointer, selectedUid: info.pointer, info };
      }
      const own = await readUserTokens(callerUid);
      if (own) return { kind: 'user', uid: callerUid, selectedUid: null, info };
      const legacy = await db().doc(`kioskPrivate/${hubId}`).get();
      const legacySpotify = legacy.exists ? legacy.get('spotify') : null;
      if (legacySpotify && legacySpotify.refreshToken) {
        return { kind: 'legacy', hubId, selectedUid: null, info };
      }
      return { kind: 'user', uid: callerUid, selectedUid: null, info };
    }
    return { kind: 'user', uid: callerUid, selectedUid: null, info: null };
  }

  function basicAuth(cfg) {
    return Buffer.from(`${cfg.spotifyClientId}:${cfg.spotifyClientSecret}`).toString('base64');
  }

  function accountRef(account) {
    return account.kind === 'legacy'
      ? db().doc(`kioskPrivate/${account.hubId}`)
      : userTokenRef(account.uid);
  }

  async function loadTokens(account) {
    if (account.kind === 'legacy') {
      const snap = await accountRef(account).get();
      const spotify = snap.exists ? snap.get('spotify') : null;
      if (!spotify || !spotify.refreshToken) {
        throw new KioskProxyError('failed-precondition', 'Spotify is not linked yet.', { status: 'not_linked' });
      }
      return spotify;
    }
    const tokens = await readUserTokens(account.uid);
    if (!tokens) {
      throw new KioskProxyError('failed-precondition', 'Spotify is not linked yet.', { status: 'not_linked' });
    }
    return tokens;
  }

  async function saveTokens(account, tokens) {
    if (account.kind === 'legacy') {
      await accountRef(account).set({ spotify: tokens }, { merge: true });
    } else {
      await accountRef(account).set(tokens, { merge: true });
    }
  }

  async function spotifyAccessToken(account, cfg) {
    const tokens = await loadTokens(account);
    if (tokens.accessToken && tokens.expiresAt && tokens.expiresAt > Date.now() + 60_000) {
      return tokens.accessToken;
    }
    const res = await fetch(SPOTIFY_TOKEN_URL, {
      method: 'POST',
      headers: {
        Authorization: `Basic ${basicAuth(cfg)}`,
        'Content-Type': 'application/x-www-form-urlencoded',
      },
      body: new URLSearchParams({
        grant_type: 'refresh_token',
        refresh_token: tokens.refreshToken,
      }),
    });
    if (res.status === 429) throw cooldowns.limit(accountKey(account), res);
    if (res.status >= 500 || res.status === 408) {
      logProviderFailure('Spotify', 'refresh', res.status);
      throw new KioskProxyError('unavailable', 'Spotify is temporarily unavailable.', { status: 'transient' });
    }
    if (!res.ok) {
      throw new KioskProxyError('unauthenticated', 'Spotify needs reconnecting.', { status: 'reconnect' });
    }
    const json = await res.json();
    const next = {
      ...tokens,
      accessToken: json.access_token,
      refreshToken: json.refresh_token || tokens.refreshToken,
      expiresAt: Date.now() + (json.expires_in || 3600) * 1000,
    };
    await saveTokens(account, next);
    return next.accessToken;
  }

  async function spotifyFetch(account, cfg, method, path, body) {
    const key = accountKey(account);
    cooldowns.check(key);
    const token = await spotifyAccessToken(account, cfg);
    cooldowns.check(key);
    let res;
    try {
      res = await fetch(`${SPOTIFY_API}${path}`, {
      method,
      headers: {
        Authorization: `Bearer ${token}`,
        ...(body ? { 'Content-Type': 'application/json' } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
    });
    } catch (_) {
      logProviderFailure('Spotify', method, 0, 'network');
      throw new KioskProxyError('unavailable', 'Could not reach Spotify. Please try again.', { status: 'transient' });
    }
    if (res.status === 429) throw cooldowns.limit(key, res);
    return res;
  }

  function notAllowlistedError() {
    return new KioskProxyError('permission-denied', NOT_ALLOWLISTED, { status: 'not_allowlisted' });
  }

  /** Account summary for the kiosk panel: own link, hub members, selection. */
  async function accountSummary(callerUid, hubId) {
    const mine = await readUserTokens(callerUid);
    const out = {
      me: {
        uid: callerUid,
        linked: Boolean(mine),
        displayName: mine ? mine.displayName || null : null,
      },
      hubId: hubId || null,
      selectedUid: null,
      members: [],
      account: null,
    };
    let info = null;
    if (hubId) {
      info = await hubInfo(hubId);
      out.selectedUid = info.pointer && info.members.includes(info.pointer) ? info.pointer : null;
      for (const uid of info.members) {
        const t = uid === callerUid ? mine : await readUserTokens(uid);
        out.members.push({
          uid,
          name: memberName(info, uid),
          linked: Boolean(t),
          spotifyDisplayName: t ? t.displayName || null : null,
        });
      }
    }
    const account = await resolveAccount(callerUid, hubId);
    if (account.kind === 'legacy') {
      const legacy = await db().doc(`kioskPrivate/${hubId}`).get();
      const s = legacy.get('spotify') || {};
      out.account = { uid: s.linkedBy || null, displayName: s.displayName || null, linked: true, legacy: true };
    } else {
      const t = account.uid === callerUid ? mine : await readUserTokens(account.uid);
      const member = out.members.find((m) => m.uid === account.uid);
      out.account = {
        uid: account.uid,
        name: member ? member.name : null,
        displayName: t ? t.displayName || null : null,
        linked: Boolean(t),
        legacy: false,
      };
    }
    return { summary: out, account };
  }

  async function playbackAccount(request) {
    const uid = requireAuth(request, 'control Spotify');
    const hubId = await optionalHub(request, uid, 'control Spotify');
    const account = await resolveAccount(uid, hubId);
    return { uid, hubId, account };
  }

  function htmlPage(title, message) {
    const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
    return `<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${esc(title)}</title></head>` +
      `<body style="font-family:system-ui,sans-serif;background:#111;color:#eee;display:flex;min-height:90vh;align-items:center;justify-content:center;text-align:center">` +
      `<div style="max-width:420px;padding:24px"><h2 style="color:#1ED760">${esc(title)}</h2><p>${esc(message)}</p></div></body></html>`;
  }

  return {
    // Returns the Spotify authorize URL so the signed-in user can link
    // their OWN Spotify account. hubId is optional.
    kioskSpotifyAuthStart: onCall({ region }, async (request) => {
      const uid = requireAuth(request, 'link Spotify');
      await optionalHub(request, uid, 'link Spotify');
      const cfg = config();
      if (!spotifyConfigured(cfg)) throw notConfigured('Spotify');
      const nonce = `${Date.now()}-${crypto.randomBytes(8).toString('hex')}`;
      const state = signOAuthState({ hubId: 'user', uid, nonce }, cfg.oauthStateSecret);
      const url = new URL(buildSpotifyAuthorizeUrl({
        clientId: cfg.spotifyClientId,
        redirectUri: KIOSK_CALLBACK_URL,
        state,
      }));
      url.searchParams.set('show_dialog', 'true');
      return { url: url.toString(), redirectUri: KIOSK_CALLBACK_URL };
    }),

    // Spotify redirects the browser here with ?code&state.
    kioskSpotifyAuthCallback: onRequest({ region }, async (req, res) => {
      const cfg = config();
      if (!spotifyConfigured(cfg)) {
        res.status(503).json({
          status: 'not_configured',
          message: 'Spotify is not configured yet.',
        });
        return;
      }
      res.set('Content-Type', 'text/html; charset=utf-8');
      if (typeof req.query.error === 'string') {
        res.status(403).send(htmlPage('Spotify was not linked', `${NOT_ALLOWLISTED} If you cancelled, just start again from the kiosk.`));
        return;
      }
      const verified = verifyOAuthState(req.query.state, cfg.oauthStateSecret);
      if (!verified || verified.hubId !== 'user' || typeof req.query.code !== 'string') {
        res.status(400).send(htmlPage('Spotify link expired', 'Spotify link expired or invalid. Start again from LoveHub.'));
        return;
      }
      const tokenRes = await fetch(SPOTIFY_TOKEN_URL, {
        method: 'POST',
        headers: {
          Authorization: `Basic ${basicAuth(cfg)}`,
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: new URLSearchParams({
          grant_type: 'authorization_code',
          code: req.query.code,
          redirect_uri: KIOSK_CALLBACK_URL,
        }),
      });
      if (!tokenRes.ok) {
        res.status(502).send(htmlPage('Spotify did not accept the link', 'Start again from LoveHub.'));
        return;
      }
      const json = await tokenRes.json();
      let displayName = null;
      let spotifyUserId = null;
      let profileStatus = 0;
      try {
        const me = await fetch(`${SPOTIFY_API}/me`, {
          headers: { Authorization: `Bearer ${json.access_token}` },
        });
        profileStatus = me.status;
        if (me.ok) {
          const profile = await me.json();
          displayName = profile.display_name || profile.id || null;
          spotifyUserId = profile.id || null;
        }
      } catch (_) {
        // Profile is cosmetic.
      }
      if (profileStatus === 403) {
        res.status(403).send(htmlPage('Spotify account not allowed yet', NOT_ALLOWLISTED));
        return;
      }
      const record = {
        refreshToken: json.refresh_token,
        accessToken: json.access_token,
        expiresAt: Date.now() + (json.expires_in || 3600) * 1000,
        linkedBy: verified.uid,
        linkedAt: Date.now(),
        displayName,
        spotifyUserId,
      };
      if (!record.refreshToken) {
        // Re-authorisation can omit the refresh token; keep the stored one.
        const prev = await readUserTokens(verified.uid);
        if (prev) record.refreshToken = prev.refreshToken;
      }
      await userTokenRef(verified.uid).set(record, { merge: true });
      res.status(200).send(htmlPage(
        'Spotify connected',
        `${displayName ? `${displayName} is linked. ` : ''}You can close this tab and return to the kiosk.`,
      ));
    }),

    // Playback state plus the per-user link summary for the panel.
    kioskSpotifyState: onCall({ region }, async (request) => {
      const uid = requireAuth(request, 'use Spotify');
      const cfg = config();
      if (!spotifyConfigured(cfg)) throw notConfigured('Spotify');
      try {
        const hubId = await optionalHub(request, uid, 'use Spotify');
        const { summary, account } = await accountSummary(uid, hubId);
        if (!summary.account || !summary.account.linked) {
          return { ...normalizeSpotifyState(null, null), connected: false, link: summary, reason: 'not_linked' };
        }
        const [player, devices] = await Promise.all([
          spotifyFetch(account, cfg, 'GET', '/me/player'),
          spotifyFetch(account, cfg, 'GET', '/me/player/devices'),
        ]);
        if (player.status === 403 || devices.status === 403) {
          return {
            ...normalizeSpotifyState(null, null),
            connected: false,
            link: summary,
            reason: 'not_allowlisted',
            message: NOT_ALLOWLISTED,
          };
        }
        if (player.status === 401 || devices.status === 401) {
          return {
            ...normalizeSpotifyState(null, null),
            connected: false,
            link: summary,
            reason: 'reconnect',
            message: 'Spotify needs reconnecting.',
          };
        }
        for (const res of [player, devices]) {
          if (res.status !== 200 && res.status !== 204) {
            logProviderFailure('Spotify', 'state', res.status);
            throw new KioskProxyError('unavailable', 'Spotify is temporarily unavailable.', {
              status: 'transient',
              providerStatus: res.status,
            });
          }
        }
        let playerJson;
        let devicesJson;
        try {
          playerJson = player.status === 200 ? await player.json() : null;
          devicesJson = devices.status === 200 ? await devices.json() : null;
          if ((player.status === 200 && (!playerJson || typeof playerJson !== 'object')) ||
              (devices.status === 200 && (!devicesJson || typeof devicesJson !== 'object'))) {
            throw new Error('Invalid Spotify response');
          }
        } catch (_) {
          throw new KioskProxyError('unavailable', 'Spotify returned an incomplete response.', { status: 'transient' });
        }
        const state = normalizeSpotifyState(playerJson, devicesJson);
        if (playerJson && playerJson.is_playing && !playerJson.item) {
          // Ads or unavailable items: keep the last known track on the client.
          state.preservePlayback = true;
        }
        if (!state.track && !state.message) {
          state.message = playerJson ? null : 'Nothing playing';
        }
        return { ...state, link: summary };
      } catch (error) {
        throw wrap(error);
      }
    }),

    kioskSpotifyDevices: onCall({ region }, async (request) => {
      const cfg = config();
      if (!spotifyConfigured(cfg)) throw notConfigured('Spotify');
      try {
        const { account } = await playbackAccount(request);
        const devices = await spotifyFetch(account, cfg, 'GET', '/me/player/devices');
        if (devices.status === 403) throw notAllowlistedError();
        if (!devices.ok) {
          logProviderFailure('Spotify', 'devices', devices.status);
          throw new KioskProxyError('unavailable', 'Could not load Spotify speakers.', { status: 'transient' });
        }
        const json = devices.status === 204 ? null : await devices.json();
        return { devices: normalizeSpotifyState(null, json).devices };
      } catch (error) {
        throw wrap(error);
      }
    }),

    // Playback actions, plus account management:
    //   { action: 'unlink' }                       removes the caller's own link
    //   { action: 'selectAccount', accountUid }    hub pointer (null = signed-in user)
    kioskSpotifyControl: onCall({ region }, async (request) => {
      const cfg = config();
      const data = request.data || {};
      try {
        if (data.action === 'unlink') {
          const uid = requireAuth(request, 'unlink Spotify');
          await userTokenRef(uid).delete();
          return { ok: true };
        }
        if (data.action === 'selectAccount') {
          const { hubId } = await requireMember(request, 'choose the kiosk Spotify account');
          const target = data.accountUid;
          if (target === null || target === undefined || target === '') {
            const { FieldValue } = require('firebase-admin/firestore');
            await hubRef(hubId).set({ kioskSpotifyUid: FieldValue.delete() }, { merge: true });
            return { ok: true, selectedUid: null };
          }
          if (typeof target !== 'string') {
            throw new KioskProxyError('invalid-argument', 'Unknown account.');
          }
          const info = await hubInfo(hubId);
          if (!info.members.includes(target)) {
            throw new KioskProxyError('permission-denied', 'That person is not a member of this hub.');
          }
          await hubRef(hubId).set({ kioskSpotifyUid: target }, { merge: true });
          return { ok: true, selectedUid: target };
        }
        if (!spotifyConfigured(cfg)) throw notConfigured('Spotify');
        const { account } = await playbackAccount(request);
        const control = parseSpotifyControl(data);
        const call = spotifyControlRequest(control);
        const res = await spotifyFetch(account, cfg, call.method, call.path, call.body);
        if (!res.ok) {
          const info = await providerError(res);
          logProviderFailure('Spotify', control.action, res.status, info.reason);
          if (res.status === 403) {
            if (control.action === 'volume' &&
                (info.reason === 'VOLUME_CONTROL_DISALLOW' || /volume/i.test(info.message))) {
              throw new KioskProxyError('failed-precondition', VOLUME_DISALLOWED_MESSAGE, {
                status: 'volume_disallowed',
                reason: info.reason || 'VOLUME_CONTROL_DISALLOW',
                providerStatus: 403,
              });
            }
            if (/not registered|developer dashboard/i.test(info.message)) {
              throw notAllowlistedError();
            }
            if (info.reason === 'PREMIUM_REQUIRED') {
              throw new KioskProxyError('failed-precondition', 'Spotify Premium is required to control playback.', {
                status: 'control_rejected',
                providerStatus: 403,
              });
            }
            throw new KioskProxyError('failed-precondition', 'Spotify does not allow that on this speaker.', {
              status: 'control_rejected',
              providerStatus: 403,
            });
          }
          if (res.status === 401) {
            throw new KioskProxyError('unauthenticated', 'Spotify needs reconnecting.', { status: 'reconnect' });
          }
          if (res.status === 404) {
            throw new KioskProxyError('failed-precondition', 'No active Spotify speaker. Choose a speaker and try again.', {
              status: 'no_active_device',
              providerStatus: 404,
            });
          }
          throw new KioskProxyError('unavailable', 'Spotify did not accept that.', {
            status: res.status >= 500 ? 'transient' : 'control_rejected',
            providerStatus: res.status,
          });
        }
        return { ok: true };
      } catch (error) {
        throw wrap(error);
      }
    }),

    kioskHiveState: onCall({ region }, async (request) => {
      await requireMember(request, 'read Hive');
      try {
        return await hiveAdapter.readState();
      } catch (error) {
        throw wrap(error);
      }
    }),

    kioskHiveControl: onCall({ region }, async (request) => {
      await requireMember(request, 'control Hive');
      try {
        parseHiveControl(request.data);
        return await hiveAdapter.applyControl();
      } catch (error) {
        throw wrap(error);
      }
    }),
  };
}

module.exports = {
  KioskProxyError,
  signOAuthState,
  verifyOAuthState,
  buildSpotifyAuthorizeUrl,
  parseSpotifyControl,
  spotifyControlRequest,
  normalizeSpotifyState,
  parseHiveControl,
  hiveAdapter,
  createKioskFunctions,
  readKioskConfig,
  spotifyConfigured,
  KIOSK_CALLBACK_URL,
};
