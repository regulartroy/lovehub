/// Decides whether the browser landed on the home-kiosk route.
///
/// LoveHub uses Flutter's default hash URL strategy, so the kiosk lives at
/// `/#/kiosk`. Hosting rewrites every path to `index.html`, so a plain
/// `/kiosk` also loads the app; there the route is in the path instead.
bool isKioskLocation(Uri uri) {
  bool matches(String raw) {
    var s = raw.trim();
    final q = s.indexOf('?');
    if (q >= 0) s = s.substring(0, q);
    while (s.endsWith('/') && s.length > 1) {
      s = s.substring(0, s.length - 1);
    }
    if (s.startsWith('/')) s = s.substring(1);
    return s.toLowerCase() == 'kiosk';
  }

  if (matches(uri.fragment)) return true;
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  return segments.isNotEmpty && segments.last.toLowerCase() == 'kiosk';
}

const String kKioskRouteName = '/kiosk';

/// Route argument marking a kiosk launched from inside the main app.
const String kKioskFromApp = 'lovehub.kiosk.fromApp';
