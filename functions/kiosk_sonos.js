'use strict';

// LoveHub home-kiosk Sonos proxy (official Sonos Control API, cloud OAuth).
//
// Mirrors the per-user Spotify pattern:
// - Every signed-in LoveHub user can link their OWN Sonos account.
// - Tokens live server-side only in `kioskPrivate/sonos/users/{uid}`
//   (covered by the deny-all `kioskPrivate/{document=**}` rule).
// - A hub chooses which member's linked Sonos account its kiosk controls via
//   `sharedHubs/{hubId}.kioskSonosUid`; with no pointer the kiosk uses the
//   signed-in user's own account.
// - Reads SONOS_CLIENT_ID / SONOS_CLIENT_SECRET (and KIOSK_OAUTH_STATE_SECRET)
//   from env. Until they exist every Sonos endpoint answers not_configured
//   (HTTP 503 for the callback; callables report status 'not_configured').

const crypto = require('node:crypto');
const { KioskProxyError, signOAuthState, verifyOAuthState } = require('./kiosk_proxy');
const { createCooldowns, logProviderFailure, providerError } = require('./kiosk_media_errors');

const SONOS_AUTH_URL = 'https://api.sonos.com/login/v3/oauth';
const SONOS_TOKEN_URL = 'https://api.sonos.com/login/v3/oauth/access';
const SONOS_API = 'https://api.ws.sonos.com/control/api/v1';
const SONOS_SCOPE = 'playback-control-all';
const KIOSK_SONOS_CALLBACK_URL =
  'https://europe-west2-lovehub-26107.cloudfunctions.net/kioskSonosAuthCallback';

const SONOS_ACTIONS = new Set([
  'play',
  'pause',
  'next',
  'previous',
  'volume',
  'favorite',
  'unlink',
  'selectAccount',
]);

function readSonosConfig(env = process.env) {
  const pick = (k) => (typeof env[k] === 'string' && env[k].trim() ? env[k].trim() : '');
  return {
    sonosClientId: pick('SONOS_CLIENT_ID'),
    sonosClientSecret: pick('SONOS_CLIENT_SECRET'),
    oauthStateSecret: pick('KIOSK_OAUTH_STATE_SECRET'),
  };
}

function sonosConfigured(cfg) {
  return Boolean(cfg.sonosClientId && cfg.sonosClientSecret && cfg.oauthStateSecret);
}

function buildSonosAuthorizeUrl({ clientId, redirectUri, state }) {
  const url = new URL(SONOS_AUTH_URL);
  url.searchParams.set('client_id', clientId);
  url.searchParams.set('response_type', 'code');
  url.searchParams.set('state', state);
  url.searchParams.set('scope', SONOS_SCOPE);
  url.searchParams.set('redirect_uri', redirectUri);
  return url.toString();
}

function parseSonosControl(data) {
  const action = data && data.action;
  if (!SONOS_ACTIONS.has(action)) {
    throw new KioskProxyError('invalid-argument', 'Unknown Sonos action.');
  }
  const out = { action };
  if (['play', 'pause', 'next', 'previous', 'volume', 'favorite'].includes(action)) {
    if (typeof data.groupId !== 'string' || !data.groupId || /[\/\s]/.test(data.groupId)) {
      throw new KioskProxyError('invalid-argument', 'Choose a Sonos room or group.');
    }
    out.groupId = data.groupId;
  }
  if (action === 'volume') {
    const v = Number(data.volume);
    if (!Number.isFinite(v) || v < 0 || v > 100) {
      throw new KioskProxyError('invalid-argument', 'Volume must be 0–100.');
    }
    out.volume = Math.round(v);
  }
  if (action === 'favorite') {
    if (typeof data.favoriteId !== 'string' || !data.favoriteId) {
      throw new KioskProxyError('invalid-argument', 'Choose a favourite.');
    }
    out.favoriteId = data.favoriteId;
  }
  return out;
}

function sonosControlRequest(control) {
  const g = `/groups/${encodeURIComponent(control.groupId || '')}`;
  switch (control.action) {
    case 'play':
      return { method: 'POST', path: `${g}/playback/play` };
    case 'pause':
      return { method: 'POST', path: `${g}/playback/pause` };
    case 'next':
      return { method: 'POST', path: `${g}/playback/skipToNextTrack` };
    case 'previous':
      return { method: 'POST', path: `${g}/playback/skipToPreviousTrack` };
    case 'volume':
      return { method: 'POST', path: `${g}/groupVolume`, body: { volume: control.volume } };
    case 'favorite':
      return {
        method: 'POST',
        path: `${g}/favorites`,
        body: { favoriteId: control.favoriteId, action: 'REPLACE', playOnCompletion: true },
      };
    default:
      throw new KioskProxyError('invalid-argument', 'Unknown Sonos action.');
  }
}

/** Normalises getGroups (+ per-group playback/volume) for the kiosk panel. */
function normalizeSonosGroups(groupsJson, details = {}) {
  const players = new Map();
  for (const p of (groupsJson && groupsJson.players) || []) {
    if (p && p.id) players.set(p.id, p.name || 'Speaker');
  }
  return ((groupsJson && groupsJson.groups) || []).map((g) => {
    const d = details[g.id] || {};
    const meta = d.metadata || {};
    const track = meta.currentItem && meta.currentItem.track;
    const container = meta.container;
    return {
      id: g.id,
      name: g.name || (g.playerIds || []).map((id) => players.get(id)).filter(Boolean).join(' + ') || 'Group',
      rooms: (g.playerIds || []).map((id) => players.get(id)).filter(Boolean),
      playbackState: (d.playback && d.playback.playbackState) || g.playbackState || 'PLAYBACK_STATE_IDLE',
      isPlaying: ((d.playback && d.playback.playbackState) || g.playbackState) === 'PLAYBACK_STATE_PLAYING',
      volume: d.volume && typeof d.volume.volume === 'number' ? d.volume.volume : null,
      muted: Boolean(d.volume && d.volume.muted),
      supportsVolume: !(d.volume && d.volume.fixed === true),
      track: track
        ? {
            title: track.name || '',
            artist: (track.artist && track.artist.name) || '',
            artUrl: track.imageUrl || null,
          }
        : container && container.name
          ? { title: container.name, artist: '', artUrl: container.imageUrl || null }
          : null,
    };
  });
}

function normalizeSonosFavorites(json) {
  const items = (json && (json.items || json.favorites)) || [];
  return items
    .filter((f) => f && f.id)
    .map((f) => ({
      id: f.id,
      name: f.name || 'Favourite',
      description: f.description || '',
      imageUrl: f.imageUrl || null,
    }));
}

function createSonosFunctions({ assertHubMember, firestore, env = process.env }) {
  const { onCall, onRequest, HttpsError } = require('firebase-functions/v2/https');
  const region = 'europe-west2';
  const config = () => readSonosConfig(env);
  const cooldowns = createCooldowns(KioskProxyError, 'Sonos');
  const db = () => firestore();
  const userTokenRef = (uid) => db().doc(`kioskPrivate/sonos/users/${uid}`);
  const hubRef = (hubId) => db().collection('sharedHubs').doc(hubId);

  function notConfigured() {
    return new HttpsError('unavailable', 'Sonos is not configured yet.', { status: 'not_configured' });
  }

  function requireAuth(request, action) {
    const uid = request.auth && request.auth.uid;
    if (!uid) throw new HttpsError('unauthenticated', `Sign in to ${action}.`);
    return uid;
  }

  async function optionalHub(request, uid, action) {
    const hubId = request.data && request.data.hubId;
    if (hubId === undefined || hubId === null || hubId === '') return null;
    try {
      await assertHubMember(uid, hubId, db(), action);
    } catch (error) {
      throw new HttpsError(error.code || 'permission-denied', error.message);
    }
    return hubId;
  }

  async function requireMember(request, action) {
    const uid = requireAuth(request, action);
    const hubId = request.data && request.data.hubId;
    try {
      await assertHubMember(uid, hubId, db(), action);
    } catch (error) {
      throw new HttpsError(error.code || 'permission-denied', error.message);
    }
    return { uid, hubId };
  }

  function wrap(error) {
    if (error instanceof HttpsError) return error;
    if (error instanceof KioskProxyError) return new HttpsError(error.code, error.message, error.details);
    return new HttpsError('internal', 'Sonos proxy error.');
  }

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
    const members = Array.isArray(data.members)
      ? data.members.filter((m) => typeof m === 'string')
      : Object.keys(profiles);
    const pointer = typeof data.kioskSonosUid === 'string' && data.kioskSonosUid ? data.kioskSonosUid : null;
    return { members, profiles, pointer };
  }

  function memberName(info, uid) {
    const p = info && info.profiles && info.profiles[uid];
    return (p && typeof p.displayName === 'string' && p.displayName) || null;
  }

  async function resolveAccount(callerUid, hubId) {
    if (!hubId) return { uid: callerUid, info: null };
    const info = await hubInfo(hubId);
    if (info.pointer && info.members.includes(info.pointer)) return { uid: info.pointer, info };
    return { uid: callerUid, info };
  }

  const basicAuth = (cfg) =>
    Buffer.from(`${cfg.sonosClientId}:${cfg.sonosClientSecret}`).toString('base64');

  async function accessToken(uid, cfg) {
    const tokens = await readUserTokens(uid);
    if (!tokens) {
      throw new KioskProxyError('failed-precondition', 'Sonos is not linked yet.', { status: 'not_linked' });
    }
    if (tokens.accessToken && tokens.expiresAt && tokens.expiresAt > Date.now() + 60_000) {
      return tokens.accessToken;
    }
    const res = await fetch(SONOS_TOKEN_URL, {
      method: 'POST',
      headers: {
        Authorization: `Basic ${basicAuth(cfg)}`,
        'Content-Type': 'application/x-www-form-urlencoded;charset=utf-8',
      },
      body: new URLSearchParams({ grant_type: 'refresh_token', refresh_token: tokens.refreshToken }),
    });
    if (res.status === 429) throw cooldowns.limit(uid, res);
    if (res.status >= 500 || res.status === 408) {
      logProviderFailure('Sonos', 'refresh', res.status);
      throw new KioskProxyError('unavailable', 'Sonos is temporarily unavailable.', { status: 'transient' });
    }
    if (!res.ok) {
      throw new KioskProxyError('unauthenticated', 'Sonos needs reconnecting.', { status: 'reconnect' });
    }
    const json = await res.json();
    await userTokenRef(uid).set(
      {
        accessToken: json.access_token,
        refreshToken: json.refresh_token || tokens.refreshToken,
        expiresAt: Date.now() + (json.expires_in || 86400) * 1000,
      },
      { merge: true },
    );
    return json.access_token;
  }

  async function sonosFetch(uid, cfg, method, path, body) {
    cooldowns.check(uid);
    const token = await accessToken(uid, cfg);
    cooldowns.check(uid);
    let res;
    try {
      res = await fetch(`${SONOS_API}${path}`, {
      method,
      headers: {
        Authorization: `Bearer ${token}`,
        ...(body ? { 'Content-Type': 'application/json' } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
    });
    } catch (_) {
      logProviderFailure('Sonos', method, 0, 'network');
      throw new KioskProxyError('unavailable', 'Could not reach Sonos. Please try again.', { status: 'transient' });
    }
    if (res.status === 429) throw cooldowns.limit(uid, res);
    return res;
  }

  async function jsonOrNull(res) {
    if (!res || !res.ok) return null;
    try {
      return await res.json();
    } catch (_) {
      return null;
    }
  }

  async function summary(callerUid, hubId) {
    const mine = await readUserTokens(callerUid);
    const out = {
      me: { uid: callerUid, linked: Boolean(mine) },
      hubId: hubId || null,
      selectedUid: null,
      members: [],
      account: null,
    };
    if (hubId) {
      const info = await hubInfo(hubId);
      out.selectedUid = info.pointer && info.members.includes(info.pointer) ? info.pointer : null;
      for (const uid of info.members) {
        const t = uid === callerUid ? mine : await readUserTokens(uid);
        out.members.push({ uid, name: memberName(info, uid), linked: Boolean(t) });
      }
    }
    const account = await resolveAccount(callerUid, hubId);
    const t = account.uid === callerUid ? mine : await readUserTokens(account.uid);
    const member = out.members.find((m) => m.uid === account.uid);
    out.account = { uid: account.uid, name: member ? member.name : null, linked: Boolean(t) };
    return { link: out, accountUid: account.uid };
  }

  function htmlPage(title, message) {
    const esc = (s) =>
      String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
    return `<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${esc(title)}</title></head>` +
      `<body style="font-family:system-ui,sans-serif;background:#111;color:#eee;display:flex;min-height:90vh;align-items:center;justify-content:center;text-align:center">` +
      `<div style="max-width:420px;padding:24px"><h2>${esc(title)}</h2><p>${esc(message)}</p></div></body></html>`;
  }

  return {
    kioskSonosAuthStart: onCall({ region }, async (request) => {
      const uid = requireAuth(request, 'link Sonos');
      await optionalHub(request, uid, 'link Sonos');
      const cfg = config();
      if (!sonosConfigured(cfg)) throw notConfigured();
      const nonce = `${Date.now()}-${crypto.randomBytes(8).toString('hex')}`;
      const state = signOAuthState({ hubId: 'sonos', uid, nonce }, cfg.oauthStateSecret);
      return {
        url: buildSonosAuthorizeUrl({ clientId: cfg.sonosClientId, redirectUri: KIOSK_SONOS_CALLBACK_URL, state }),
        redirectUri: KIOSK_SONOS_CALLBACK_URL,
      };
    }),

    kioskSonosAuthCallback: onRequest({ region }, async (req, res) => {
      const cfg = config();
      if (!sonosConfigured(cfg)) {
        res.status(503).json({ status: 'not_configured', message: 'Sonos is not configured yet.' });
        return;
      }
      res.set('Content-Type', 'text/html; charset=utf-8');
      if (typeof req.query.error === 'string') {
        res.status(403).send(htmlPage('Sonos was not linked', 'Sonos did not authorise LoveHub. Start again from the kiosk.'));
        return;
      }
      const verified = verifyOAuthState(req.query.state, cfg.oauthStateSecret);
      if (!verified || verified.hubId !== 'sonos' || typeof req.query.code !== 'string') {
        res.status(400).send(htmlPage('Sonos link expired', 'Sonos link expired or invalid. Start again from LoveHub.'));
        return;
      }
      const tokenRes = await fetch(SONOS_TOKEN_URL, {
        method: 'POST',
        headers: {
          Authorization: `Basic ${basicAuth(cfg)}`,
          'Content-Type': 'application/x-www-form-urlencoded;charset=utf-8',
        },
        body: new URLSearchParams({
          grant_type: 'authorization_code',
          code: req.query.code,
          redirect_uri: KIOSK_SONOS_CALLBACK_URL,
        }),
      });
      if (!tokenRes.ok) {
        res.status(502).send(htmlPage('Sonos did not accept the link', 'Start again from LoveHub.'));
        return;
      }
      const json = await tokenRes.json();
      const record = {
        refreshToken: json.refresh_token,
        accessToken: json.access_token,
        expiresAt: Date.now() + (json.expires_in || 86400) * 1000,
        linkedBy: verified.uid,
        linkedAt: Date.now(),
      };
      if (!record.refreshToken) {
        const prev = await readUserTokens(verified.uid);
        if (prev) record.refreshToken = prev.refreshToken;
      }
      await userTokenRef(verified.uid).set(record, { merge: true });
      res.status(200).send(htmlPage('Sonos connected', 'You can close this tab and return to the kiosk.'));
    }),

    // Groups/rooms with playback + volume, favourites, and link summary.
    kioskSonosState: onCall({ region }, async (request) => {
      const uid = requireAuth(request, 'use Sonos');
      const cfg = config();
      if (!sonosConfigured(cfg)) {
        // Still tell the panel it is waiting for credentials.
        return { configured: false, connected: false, reason: 'not_configured', groups: [], favorites: [] };
      }
      try {
        const hubId = await optionalHub(request, uid, 'use Sonos');
        const { link, accountUid } = await summary(uid, hubId);
        if (!link.account || !link.account.linked) {
          return { configured: true, connected: false, reason: 'not_linked', groups: [], favorites: [], link };
        }
        const hhRes = await sonosFetch(accountUid, cfg, 'GET', '/households');
        if (hhRes.status === 401) {
          return { configured: true, connected: false, reason: 'reconnect', groups: [], favorites: [], link };
        }
        if (!hhRes.ok && hhRes.status !== 401) {
          logProviderFailure('Sonos', 'state', hhRes.status);
          throw new KioskProxyError('unavailable', 'Sonos is temporarily unavailable.', { status: 'transient' });
        }
        const hh = await jsonOrNull(hhRes);
        if (!hh) {
          throw new KioskProxyError('unavailable', 'Sonos returned an incomplete response.', { status: 'transient' });
        }
        const households = ((hh && hh.households) || []).map((h) => h.id).filter(Boolean);
        const requested = request.data && request.data.householdId;
        const householdId = households.includes(requested) ? requested : households[0] || null;
        if (!householdId) {
          return { configured: true, connected: true, households, householdId: null, groups: [], favorites: [], link };
        }
        let transient = null;
        const transientDetail = async (promise) => {
          try {
            const res = await promise;
            if (!res.ok && (res.status >= 500 || res.status === 408)) {
              throw new KioskProxyError('unavailable', 'Sonos is temporarily unavailable.', { status: 'transient' });
            }
            return await jsonOrNull(res);
          } catch (error) {
            const status = error && error.details && error.details.status;
            if (status === 'rate_limited' || status === 'transient') {
              if (!transient || status === 'rate_limited') transient = error;
            }
            return null;
          }
        };
        const groupsRes = await sonosFetch(
          accountUid, cfg, 'GET', '/households/' + encodeURIComponent(householdId) + '/groups',
        );
        const groupsJson = await jsonOrNull(groupsRes);
        if (!groupsRes.ok || !groupsJson) {
          logProviderFailure('Sonos', 'groups', groupsRes.status);
          throw new KioskProxyError('unavailable', 'Sonos is temporarily unavailable.', { status: 'transient' });
        }
        const details = {};
        await Promise.all(
          ((groupsJson && groupsJson.groups) || []).map(async (g) => {
            const id = encodeURIComponent(g.id);
            const [playback, volume, metadata] = await Promise.all([
              transientDetail(sonosFetch(accountUid, cfg, 'GET', '/groups/' + id + '/playback')),
              transientDetail(sonosFetch(accountUid, cfg, 'GET', '/groups/' + id + '/groupVolume')),
              transientDetail(sonosFetch(accountUid, cfg, 'GET', '/groups/' + id + '/playbackMetadata')),
            ]);
            details[g.id] = { playback, volume, metadata };
          }),
        );
        if (transient) throw transient;
        const favorites = normalizeSonosFavorites(
          await transientDetail(
            sonosFetch(accountUid, cfg, 'GET', '/households/' + encodeURIComponent(householdId) + '/favorites'),
          ),
        );
        if (transient) throw transient;
        return {
          configured: true,
          connected: true,
          households,
          householdId,
          groups: normalizeSonosGroups(groupsJson, details),
          favorites,
          link,
        };
      } catch (error) {
        throw wrap(error);
      }
    }),

    kioskSonosControl: onCall({ region }, async (request) => {
      const data = request.data || {};
      try {
        if (data.action === 'unlink') {
          const uid = requireAuth(request, 'unlink Sonos');
          await userTokenRef(uid).delete();
          return { ok: true };
        }
        if (data.action === 'selectAccount') {
          const { hubId } = await requireMember(request, 'choose the kiosk Sonos account');
          const target = data.accountUid;
          if (target === null || target === undefined || target === '') {
            const { FieldValue } = require('firebase-admin/firestore');
            await hubRef(hubId).set({ kioskSonosUid: FieldValue.delete() }, { merge: true });
            return { ok: true, selectedUid: null };
          }
          if (typeof target !== 'string') throw new KioskProxyError('invalid-argument', 'Unknown account.');
          const info = await hubInfo(hubId);
          if (!info.members.includes(target)) {
            throw new KioskProxyError('permission-denied', 'That person is not a member of this hub.');
          }
          await hubRef(hubId).set({ kioskSonosUid: target }, { merge: true });
          return { ok: true, selectedUid: target };
        }
        const uid = requireAuth(request, 'control Sonos');
        const cfg = config();
        if (!sonosConfigured(cfg)) throw notConfigured();
        const hubId = await optionalHub(request, uid, 'control Sonos');
        const account = await resolveAccount(uid, hubId);
        const control = parseSonosControl(data);
        const call = sonosControlRequest(control);
        const res = await sonosFetch(account.uid, cfg, call.method, call.path, call.body);
        if (!res.ok) {
          const info = await providerError(res);
          logProviderFailure('Sonos', control.action, res.status, info.reason);
          if (control.action === 'volume' && res.status === 403) {
            throw new KioskProxyError('failed-precondition', "This speaker doesn't allow volume control from Sonos", {
              status: 'volume_disallowed',
              providerStatus: 403,
            });
          }
          throw new KioskProxyError('unavailable', 'Sonos did not accept that.', {
            status: res.status >= 500 ? 'transient' : 'control_rejected',
            providerStatus: res.status,
          });
        }
        return { ok: true };
      } catch (error) {
        throw wrap(error);
      }
    }),
  };
}

module.exports = {
  readSonosConfig,
  sonosConfigured,
  buildSonosAuthorizeUrl,
  parseSonosControl,
  sonosControlRequest,
  normalizeSonosGroups,
  normalizeSonosFavorites,
  createSonosFunctions,
  KIOSK_SONOS_CALLBACK_URL,
};
