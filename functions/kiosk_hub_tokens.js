'use strict';

// Shared server-side token storage for one music account per hub.
const crypto = require('node:crypto');

function oauthNonce(provider) {
  return `${Date.now()}-${crypto.randomBytes(8).toString('hex')}-hub-${provider}`;
}

/** Also rejects in-flight links started by the old per-user flow. */
function isHubState(state, provider) {
  if (typeof state !== 'string') return false;
  const parts = state.split('.');
  if (parts.length !== 4) return false;
  try {
    const hubId = decodeURIComponent(parts[0]);
    const uid = decodeURIComponent(parts[1]);
    const nonce = decodeURIComponent(parts[2]);
    return Boolean(hubId && uid && nonce.split('-').slice(2).join('-') === `hub-${provider}`);
  } catch (_) {
    return false;
  }
}

function hubTokens(firestore, provider) {
  const ref = (hubId) => firestore().doc(`kioskPrivate/${provider}/hubs/${hubId}`);

  async function read(hubId) {
    const snap = await ref(hubId).get();
    const data = snap.exists ? snap.data() || {} : null;
    return data && data.refreshToken ? data : null;
  }

  async function saveLink(hubId, record) {
    const target = ref(hubId);
    return firestore().runTransaction(async (tx) => {
      const snap = await tx.get(target);
      const prev = snap.exists ? snap.data() || {} : null;
      const next = { ...record, linkId: crypto.randomBytes(12).toString('hex') };
      if (!next.refreshToken && prev && prev.refreshToken) {
        const idField = provider === 'spotify' ? 'spotifyUserId' : 'sonosUserId';
        // Only reuse a refresh token when it belongs to the same account.
        if (record[idField] && record[idField] === prev[idField]) {
          next.refreshToken = prev.refreshToken;
        }
      }
      if (!next.refreshToken) return false;
      tx.set(target, next);
      return true;
    });
  }

  /** Do not recreate an unlinked account or overwrite a replacement account. */
  async function saveRefresh(hubId, previous, update) {
    const target = ref(hubId);
    return firestore().runTransaction(async (tx) => {
      const snap = await tx.get(target);
      const current = snap.exists ? snap.data() || {} : null;
      if (!current || !current.refreshToken || current.linkId !== previous.linkId) return false;
      if (current.refreshToken !== previous.refreshToken) return false;
      tx.set(target, { ...current, ...update });
      return true;
    });
  }

  function summary(hubId, tokens) {
    const idField = provider === 'spotify' ? 'spotifyUserId' : 'sonosUserId';
    return {
      hubId,
      account: tokens
        ? {
            linked: true,
            linkId: tokens.linkId || null,
            displayName: tokens.displayName || null,
            [idField]: tokens[idField] || null,
            linkedBy: tokens.linkedBy || null,
            linkedAt: tokens.linkedAt || null,
          }
        : { linked: false },
    };
  }

  return { ref, read, saveLink, saveRefresh, summary, remove: (hubId) => ref(hubId).delete() };
}

module.exports = { hubTokens, oauthNonce, isHubState };
