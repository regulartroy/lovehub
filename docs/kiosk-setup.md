# LoveHub home kiosk (Pixel 7)

The kiosk is a landscape, always-on command deck at **`/#/kiosk`** (a plain
`/kiosk` path also opens it, because Hosting rewrites every path to the app).

Preview build: Firebase Hosting preview channel `kiosk-preview` (see the PR).
Live `love-hub.web.app` is not changed by the preview.

## What is on the deck

- **Top bar:** clock, date, hub name, Brighton weather (LoveHub's existing
  weather service), Night / dim mode, Keep screen awake, open dashboard,
  open LoveHub.
- **Today & shifts:** today's events and work shifts from the active hub,
  with confirmed (tick) and tentative (?) markers, then the next 7 days.
- **Spotify House:** now playing, play/pause, previous/next, volume,
  Spotify Connect speaker picker, house presets.
- **Hive Heating:** indoor and target temperature (±0.5 °C), Schedule /
  Manual / Boost 1h / Off, hot water and boost, quick home tiles.

Spotify and Hive are **interactive preview / demo** until their backend
proxy is deployed and the accounts are linked. Every control works on the
demo data so the layout can be tested on the Pixel 7 now.

You can also open it from LoveHub: Settings (cog) → **Home kiosk**.

## Pixel 7 setup

1. Factory-reset or clean up the Pixel 7, sign in, connect to home Wi‑Fi.
2. Open Chrome and sign in to LoveHub once with the household Google account.
3. Open the kiosk URL, e.g. `https://<kiosk-preview-host>/#/kiosk`.
4. Turn the phone to landscape. Turn off auto-rotate lock if it stays portrait.
5. Keep the screen on, pick one:
   - **Chrome + Screen Pinning (free):** Settings → Security → More security
     settings → App pinning → on. Open Chrome, open the app switcher, tap the
     Chrome icon → Pin. Also set Settings → Display → Screen timeout to the
     longest value, and Developer options → Stay awake while charging, with
     the phone plugged in. The kiosk's **Keep screen awake** button asks
     Chrome for a Screen Wake Lock.
   - **Fully Kiosk Browser (paid licence, best for always-on):** set the
     start URL to the kiosk URL, enable Kiosk Mode, Keep Screen On, launch on
     boot, landscape orientation, and optionally a screensaver / screen-off
     schedule overnight.
6. Use a charger that supports limiting charge (or a smart plug schedule) so
   the battery is not held at 100% all day.

Night / dim mode is remembered on the device.

## Connecting Spotify (one-time)

Needs Tom:

1. Create a Spotify Developer app at https://developer.spotify.com/dashboard
   with the household Spotify account (Premium is required for playback
   control).
2. Add the redirect URI
   `https://europe-west2-lovehub-26107.cloudfunctions.net/kioskSpotifyAuthCallback`.
3. Store the client id and secret as Firebase secrets (never in git):

   ```bash
   firebase functions:secrets:set SPOTIFY_CLIENT_ID --project lovehub-26107
   firebase functions:secrets:set SPOTIFY_CLIENT_SECRET --project lovehub-26107
   firebase functions:secrets:set KIOSK_OAUTH_STATE_SECRET --project lovehub-26107
   ```

4. Deploy the proxy (below), then call `kioskSpotifyAuthStart` for the hub
   and open the returned URL once to approve access. The refresh token is
   stored server-side in `kioskPrivate/spotify/hubs/{hubId}`. Each hub has one shared Spotify account; any hub member can link, change or unlink it. Sonos works the same way, storing tokens in `kioskPrivate/sonos/hubs/{hubId}`.

## Connecting Hive (one-time)

Needs Tom:

1. Hive account email and password, plus the 2FA code Hive sends.
2. The proxy keeps the Hive session server-side; the kiosk never sees the
   password. Hive has no public API, so the adapter in
   `functions/kiosk_proxy.js` (`hiveAdapter`) is a placeholder until the
   login is done and the Cognito / Beekeeper calls are wired and checked.

## Deploying the backend proxy

The scaffold lives in `functions/kiosk_proxy.js` and is **not exported** from
`functions/index.js`, so normal function deploys are unchanged. To enable:

1. Add deny-all client rules for the private token store before deploying:

   ```
   match /kioskPrivate/{hubId} {
     allow read, write: if false;
   }
   ```

2. Export the kiosk functions from `functions/index.js`:

   ```js
   Object.assign(exports, require('./kiosk_proxy').createKioskFunctions({
     assertHubMember,
     firestore,
   }));
   ```

3. `firebase deploy --only functions --project lovehub-26107` (only after Tom
   agrees; Cloud Functions v2 is already enabled on the project).
4. Point `ProxySpotifyKioskService` / the Hive service at the callables and
   drop the demo badge once state comes back connected.
