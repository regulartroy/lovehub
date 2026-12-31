import 'spotify_kiosk_service.dart';

/// One live Spotify service per hub, shared by the dashboard and the kiosk so
/// both screens use a single poller and see the same playback state.
class SpotifyHubSessions {
  SpotifyHubSessions._();

  static final Map<String, _SharedSpotify> _shared = {};

  /// Returns the shared service for [hubId], creating it on first use.
  static SpotifyKioskService acquire(String hubId) {
    final entry = _shared.putIfAbsent(
      hubId,
      () => _SharedSpotify(ProxySpotifyKioskService(hubId: hubId)),
    );
    entry.refs++;
    return entry.service;
  }

  /// Releases a service returned by [acquire]. The underlying service is
  /// disposed once nothing uses it any more.
  static void release(String hubId, SpotifyKioskService service) {
    final entry = _shared[hubId];
    if (entry == null || !identical(entry.service, service)) return;
    entry.refs--;
    if (entry.refs <= 0) {
      _shared.remove(hubId);
      entry.service.dispose();
    }
  }

  /// Test helper.
  static int refCount(String hubId) => _shared[hubId]?.refs ?? 0;
}

class _SharedSpotify {
  _SharedSpotify(this.service);
  final ProxySpotifyKioskService service;
  int refs = 0;
}
