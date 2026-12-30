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
