'use strict';

// LoveHub home-kiosk backend proxy scaffold (Spotify + Hive).
//
// NOT DEPLOYED. These handlers are exported from index.js only once the
// kiosk backend is deliberately deployed (see docs/kiosk-setup.md). Until
// then the /kiosk preview runs Spotify and Hive in interactive demo mode.
//
// Security model
// - Callable endpoints require a Firebase Auth ID token (checked by the
//   callable protocol) and hub membership (assertHubMember).
// - Spotify / Hive tokens live server-side only, in `kioskPrivate/{hubId}`,
//   which firestore.rules must deny to every client before deploy.
// - App secrets (Spotify client id/secret) come from Secret Manager via
//   defineSecret, never from client code or git.

const crypto = require('node:crypto');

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
  constructor(code, message) {
    super(message);
    this.name = 'KioskProxyError';
    this.code = code;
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
    case 'volume':
      return {
        method: 'PUT',
        path: `/me/player/volume?volume_percent=${control.volumePercent}`,
      };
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
  return {
    connected: true,
    isPlaying: Boolean(player && player.is_playing),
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
    throw new KioskProxyError('failed-precondition', 'Hive is not linked yet.');
  },
  async applyControl() {
    throw new KioskProxyError('failed-precondition', 'Hive is not linked yet.');
  },
};

/**
 * Builds the Cloud Functions. Called lazily so requiring this module for
 * unit tests does not need firebase-functions secrets.
 */
function createKioskFunctions({ assertHubMember, firestore }) {
  const { onCall, onRequest, HttpsError } = require('firebase-functions/v2/https');
  const { defineSecret } = require('firebase-functions/params');

  const spotifyClientId = defineSecret('SPOTIFY_CLIENT_ID');
  const spotifyClientSecret = defineSecret('SPOTIFY_CLIENT_SECRET');
  const oauthStateSecret = defineSecret('KIOSK_OAUTH_STATE_SECRET');
  const region = 'europe-west2';

  async function requireMember(request, action) {
    const uid = request.auth && request.auth.uid;
    const hubId = request.data && request.data.hubId;
    try {
      await assertHubMember(uid, hubId, firestore(), action);
    } catch (error) {
      throw new HttpsError(error.code || 'permission-denied', error.message);
    }
    return { uid, hubId };
  }

  function wrap(error) {
    if (error instanceof HttpsError) return error;
    if (error instanceof KioskProxyError) return new HttpsError(error.code, error.message);
    return new HttpsError('internal', 'Kiosk proxy error.');
  }

  async function spotifyTokens(hubId) {
    const snap = await firestore().doc(`kioskPrivate/${hubId}`).get();
    const spotify = snap.get('spotify');
    if (!spotify || !spotify.refreshToken) {
      throw new KioskProxyError('failed-precondition', 'Spotify is not linked yet.');
    }
    return spotify;
  }

  async function spotifyAccessToken(hubId) {
    const tokens = await spotifyTokens(hubId);
    if (tokens.expiresAt && tokens.expiresAt > Date.now() + 60_000) {
      return tokens.accessToken;
    }
    const basic = Buffer.from(
      `${spotifyClientId.value()}:${spotifyClientSecret.value()}`,
    ).toString('base64');
    const res = await fetch(SPOTIFY_TOKEN_URL, {
      method: 'POST',
      headers: {
        Authorization: `Basic ${basic}`,
        'Content-Type': 'application/x-www-form-urlencoded',
      },
      body: new URLSearchParams({
        grant_type: 'refresh_token',
        refresh_token: tokens.refreshToken,
      }),
    });
    if (!res.ok) {
      throw new KioskProxyError('unauthenticated', 'Spotify needs reconnecting.');
    }
    const json = await res.json();
    const next = {
      ...tokens,
      accessToken: json.access_token,
      refreshToken: json.refresh_token || tokens.refreshToken,
      expiresAt: Date.now() + (json.expires_in || 3600) * 1000,
    };
    await firestore().doc(`kioskPrivate/${hubId}`).set({ spotify: next }, { merge: true });
    return next.accessToken;
  }

  async function spotifyFetch(hubId, method, path, body) {
    const token = await spotifyAccessToken(hubId);
    return fetch(`${SPOTIFY_API}${path}`, {
      method,
      headers: {
        Authorization: `Bearer ${token}`,
        ...(body ? { 'Content-Type': 'application/json' } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
    });
  }

  const spotifySecrets = [spotifyClientId, spotifyClientSecret, oauthStateSecret];

  return {
    // Returns the Spotify authorize URL for a hub member to open once.
    kioskSpotifyAuthStart: onCall({ region, secrets: spotifySecrets }, async (request) => {
      const { uid, hubId } = await requireMember(request, 'connect Spotify');
      const nonce = `${Date.now()}-${crypto.randomBytes(8).toString('hex')}`;
      const state = signOAuthState({ hubId, uid, nonce }, oauthStateSecret.value());
      return {
        url: buildSpotifyAuthorizeUrl({
          clientId: spotifyClientId.value(),
          redirectUri: request.data.redirectUri,
          state,
        }),
      };
    }),

    // Spotify redirects the browser here with ?code&state.
    kioskSpotifyAuthCallback: onRequest({ region, secrets: spotifySecrets }, async (req, res) => {
      const verified = verifyOAuthState(req.query.state, oauthStateSecret.value());
      if (!verified || typeof req.query.code !== 'string') {
        res.status(400).send('Spotify link expired or invalid. Start again from LoveHub.');
        return;
      }
      const redirectUri = `https://${req.hostname}${req.path}`;
      const basic = Buffer.from(
        `${spotifyClientId.value()}:${spotifyClientSecret.value()}`,
      ).toString('base64');
      const tokenRes = await fetch(SPOTIFY_TOKEN_URL, {
        method: 'POST',
        headers: {
          Authorization: `Basic ${basic}`,
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: new URLSearchParams({
          grant_type: 'authorization_code',
          code: req.query.code,
          redirect_uri: redirectUri,
        }),
      });
      if (!tokenRes.ok) {
        res.status(502).send('Spotify did not accept the link. Start again from LoveHub.');
        return;
      }
      const json = await tokenRes.json();
      await firestore().doc(`kioskPrivate/${verified.hubId}`).set(
        {
          spotify: {
            refreshToken: json.refresh_token,
            accessToken: json.access_token,
            expiresAt: Date.now() + (json.expires_in || 3600) * 1000,
            linkedBy: verified.uid,
            linkedAt: Date.now(),
          },
        },
        { merge: true },
      );
      res.status(200).send('Spotify connected. You can close this tab and return to the kiosk.');
    }),

    kioskSpotifyState: onCall({ region, secrets: spotifySecrets }, async (request) => {
      const { hubId } = await requireMember(request, 'control Spotify');
      try {
        const [player, devices] = await Promise.all([
          spotifyFetch(hubId, 'GET', '/me/player'),
          spotifyFetch(hubId, 'GET', '/me/player/devices'),
        ]);
        const playerJson = player.status === 200 ? await player.json() : null;
        const devicesJson = devices.ok ? await devices.json() : null;
        return normalizeSpotifyState(playerJson, devicesJson);
      } catch (error) {
        throw wrap(error);
      }
    }),

    kioskSpotifyControl: onCall({ region, secrets: spotifySecrets }, async (request) => {
      const { hubId } = await requireMember(request, 'control Spotify');
      try {
        const control = parseSpotifyControl(request.data);
        const call = spotifyControlRequest(control);
        const res = await spotifyFetch(hubId, call.method, call.path, call.body);
        if (!res.ok && res.status !== 404) {
          throw new KioskProxyError('unavailable', 'Spotify did not accept that.');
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
        return await hiveAdapter.applyControl(parseHiveControl(request.data));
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
};
