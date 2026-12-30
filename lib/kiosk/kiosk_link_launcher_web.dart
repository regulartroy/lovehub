import 'dart:js_interop';
import 'dart:js_interop_unsafe';

/// Opens the provider sign-in page in a new tab so the kiosk stays put.
bool openKioskLinkPage(String url) {
  try {
    final opened = globalContext.callMethod<JSAny?>(
      'open'.toJS,
      url.toJS,
      '_blank'.toJS,
    );
    if (opened != null) return true;
  } catch (_) {}
  try {
    // Pop-up blocked: fall back to navigating this tab.
    globalContext
        .getProperty<JSObject>('location'.toJS)
        .setProperty('href'.toJS, url.toJS);
    return true;
  } catch (_) {
    return false;
  }
}

/// Clears a direct /kiosk path so reloading stays in the main app.
void clearKioskPath() {
  try {
    final segments = Uri.base.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty || segments.last.toLowerCase() != 'kiosk') return;
    final history = globalContext.getProperty<JSObject>('history'.toJS);
    history.callMethod<JSAny?>(
      'replaceState'.toJS,
      history.getProperty<JSAny?>('state'.toJS),
      ''.toJS,
      '/#/'.toJS,
    );
  } catch (_) {}
}
