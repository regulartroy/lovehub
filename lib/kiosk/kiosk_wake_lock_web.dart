import 'dart:js_interop';
import 'dart:js_interop_unsafe';

/// Keeps the Pixel 7 screen on while the kiosk tab is visible (Chrome's
/// Screen Wake Lock API). The browser drops the lock when the tab is hidden,
/// so the request is repeated on `visibilitychange` while it is wanted.
class KioskWakeLock {
  static JSObject? _sentinel;
  static bool _wanted = false;
  static JSFunction? _visibilityListener;

  static JSObject get _navigator =>
      globalContext.getProperty<JSObject>('navigator'.toJS);

  static bool get supported {
    try {
      return _navigator.has('wakeLock');
    } catch (_) {
      return false;
    }
  }

  static Future<bool> enable() async {
    _wanted = true;
    _listenForVisibility();
    return _request();
  }

  static Future<bool> _request() async {
    if (!supported) return false;
    try {
      final wakeLock = _navigator.getProperty<JSObject>('wakeLock'.toJS);
      final promise = wakeLock.callMethod<JSPromise<JSObject>>(
        'request'.toJS,
        'screen'.toJS,
      );
      _sentinel = await promise.toDart;
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> disable() async {
    _wanted = false;
    final sentinel = _sentinel;
    _sentinel = null;
    if (sentinel == null) return;
    try {
      final promise = sentinel.callMethod<JSPromise<JSAny?>?>('release'.toJS);
      if (promise != null) await promise.toDart;
    } catch (_) {}
  }

  static void _listenForVisibility() {
    if (_visibilityListener != null) return;
    final listener = ((JSAny? _) {
      if (!_wanted) return;
      final doc = globalContext.getProperty<JSObject>('document'.toJS);
      final state = doc.getProperty<JSString?>('visibilityState'.toJS)?.toDart;
      if (state == 'visible') _request();
    }).toJS;
    _visibilityListener = listener;
    globalContext
        .getProperty<JSObject>('document'.toJS)
        .callMethod<JSAny?>(
          'addEventListener'.toJS,
          'visibilitychange'.toJS,
          listener,
        );
  }
}
