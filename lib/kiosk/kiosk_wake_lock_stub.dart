/// Screen Wake Lock is a browser feature; native builds report unsupported.
class KioskWakeLock {
  static bool get supported => false;

  static Future<bool> enable() async => false;

  static Future<void> disable() async {}
}
