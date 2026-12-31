'use strict';

const { onCall, HttpsError } = require('firebase-functions/v2/https');
const { getApps, initializeApp } = require('firebase-admin/app');
const { getFirestore } = require('firebase-admin/firestore');

const { fetchPublicImage, fetchPublicPage, RecipeFetchError } = require('./ssrf');
const { extractImageCandidate } = require('./image_candidate');
const {
  assertHubMember,
  createRateLimiter,
  MembershipError,
} = require('./membership');
const {
  generateSortIndexes,
  parseSortItems,
  SmartSortError,
} = require('./smart_sort');

const assertRate = createRateLimiter();
const assertImageRate = createRateLimiter({ max: 30 });
const assertSortRate = createRateLimiter({
  max: 20,
  message: 'Too many sorts. Wait a minute and try again.',
});

// firebase-functions initializes a named app ("__FIREBASE_FUNCTIONS_SDK__"),
// not the default. getFirestore() without an app always wants the default, so
// pick any already-initialized app (or create the default when none exists).
function firestore() {
  const apps = getApps();
  const app = apps.length > 0 ? apps[0] : initializeApp();
  return getFirestore(app);
}

function asHttpsError(error, fallbackMessage = "Couldn't fetch that recipe.") {
  if (error instanceof HttpsError) return error;
  if (
    error instanceof RecipeFetchError ||
    error instanceof MembershipError ||
    error instanceof SmartSortError
  ) {
    return new HttpsError(error.code, error.message);
  }
  return new HttpsError('internal', fallbackMessage);
}

function logUnexpected(error, label = 'importRecipePage') {
  const name = error && error.name ? String(error.name) : typeof error;
  const code = error && error.code != null ? String(error.code) : '';
  const message = error && error.message ? String(error.message) : '';
  // No request URLs, tokens, hub ids, or user data — reason only.
  console.error(
    `${label} failed`,
    JSON.stringify({ name, code, message: message.slice(0, 200) }),
  );
}

// App Check is not enforced on LoveHub. Leave enforceAppCheck off.
exports.importRecipePage = onCall(
  {
    region: 'europe-west2',
    timeoutSeconds: 30,
    memory: '256MiB',
    maxInstances: 5,
    cors: true,
    enforceAppCheck: false,
  },
  async (request) => {
    try {
      if (!request.auth?.uid) {
        throw new HttpsError('unauthenticated', 'Sign in to import a recipe.');
      }
      assertRate(request.auth.uid);
      await assertHubMember(request.auth.uid, request.data?.hubId, firestore());
      const page = await fetchPublicPage(request.data?.url);
      let imageUrl = null;
      try {
        imageUrl = extractImageCandidate(page.html, page.finalUrl);
      } catch (_) {
        imageUrl = null; // A picture is optional. Never fail the import for it.
      }
      return { finalUrl: page.finalUrl, html: page.html, imageUrl };
    } catch (error) {
      if (!(error instanceof HttpsError) &&
          !(error instanceof RecipeFetchError) &&
          !(error instanceof MembershipError)) {
        logUnexpected(error);
      }
      throw asHttpsError(error);
    }
  },
);

// Downloads one picture (a suggestion from importRecipePage) so the app can
// show and upload it. Browsers can't read most recipe-site images (CORS).
// Same SSRF limits as the page fetch, image types only, 5 MB cap. Returns
// base64; the app resizes it and saves it to Storage with the recipe.
exports.fetchRecipeImage = onCall(
  {
    region: 'europe-west2',
    timeoutSeconds: 30,
    memory: '256MiB',
    maxInstances: 5,
    cors: true,
    enforceAppCheck: false,
  },
  async (request) => {
    try {
      if (!request.auth?.uid) {
        throw new HttpsError('unauthenticated', 'Sign in to import a recipe.');
      }
      assertImageRate(request.auth.uid);
      await assertHubMember(request.auth.uid, request.data?.hubId, firestore());
      const image = await fetchPublicImage(request.data?.url);
      return {
        finalUrl: image.finalUrl,
        contentType: image.contentType,
        base64: image.bytes.toString('base64'),
      };
    } catch (error) {
      if (!(error instanceof HttpsError) &&
          !(error instanceof RecipeFetchError) &&
          !(error instanceof MembershipError)) {
        logUnexpected(error, 'fetchRecipeImage');
      }
      throw asHttpsError(error);
    }
  },
);

// Sorts shopping-list items by supermarket aisle using Gemini on Vertex AI.
// Runs on the function's service account so the app does not need Firebase
// AI Logic / App Check, which is blocked on this project for client calls.
// Returns sort indexes only; the app writes them. Offline fallback lives
// in the app if this function fails.
exports.smartSortShopping = onCall(
  {
    region: 'europe-west2',
    timeoutSeconds: 60,
    memory: '512MiB',
    maxInstances: 5,
    cors: true,
    enforceAppCheck: false,
  },
  async (request) => {
    try {
      if (!request.auth?.uid) {
        throw new HttpsError('unauthenticated', 'Sign in to sort the shopping list.');
      }
      assertSortRate(request.auth.uid);
      await assertHubMember(
        request.auth.uid,
        request.data?.hubId,
        firestore(),
        'sort the shopping list',
      );
      const items = parseSortItems(request.data);
      const sortIndexes = await generateSortIndexes(items);
      return { sortIndexes };
    } catch (error) {
      if (
        !(error instanceof HttpsError) &&
        !(error instanceof MembershipError) &&
        !(error instanceof SmartSortError)
      ) {
        logUnexpected(error, 'smartSortShopping');
      }
      throw asHttpsError(error, "Couldn't sort the shopping list.");
    }
  },
);

// LoveHub home-kiosk proxy (Spotify + Hive). Hub-member gated; answers
// 503 not_configured until the Spotify / Hive credentials are set up.
Object.assign(
  exports,
  require('./kiosk_proxy').createKioskFunctions({ assertHubMember, firestore }),
);

// LoveHub home-kiosk Sonos proxy (one Sonos account per hub). Answers
// not_configured until SONOS_CLIENT_ID / SONOS_CLIENT_SECRET are set.
Object.assign(
  exports,
  require('./kiosk_sonos').createSonosFunctions({ assertHubMember, firestore }),
);

// LoveHub home-kiosk Hive proxy (one Hive account per hub via AWS Cognito SRP).
Object.assign(
  exports,
  require('./kiosk_hive').createHiveFunctions({ assertHubMember, firestore }),
);
