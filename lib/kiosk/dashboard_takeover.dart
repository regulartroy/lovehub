/// Timing logic for the dashboard's full-screen takeovers (Spotify
/// now-playing and Hive temperature). Pure Dart with an injected clock so it
/// can be tested with a fake clock.
library;

enum TakeoverPhase {
  /// Nothing shown.
  hidden,

  /// Full-screen overlay that minimises by itself after [autoDuration].
  fullAuto,

  /// Full-screen overlay opened by the user; stays until closed.
  fullManual,

  /// Minimised indicator (mini bar or chip).
  mini,
}

/// Decides when a new Spotify track takes over the dashboard.
///
/// - The first state ever seen never takes over: a track already mid-play
///   only shows the mini bar.
/// - A takeover happens when playback starts, or when the playing track
///   changes to a different one.
/// - The mini bar stays while music plays and hides [hideGrace] after
///   playback stops or disappears, so brief blips do not flicker.
class SpotifyTakeoverLogic {
  SpotifyTakeoverLogic({
    this.autoDuration = const Duration(seconds: 30),
    this.hideGrace = const Duration(seconds: 10),
  });

  final Duration autoDuration;
  final Duration hideGrace;

  bool _seen = false;
  bool _wasPlaying = false;
  String? _lastTrack;
  bool _hasTrack = false;
  DateTime? _notPlayingSince;
  DateTime? _autoStartedAt;
  bool _manual = false;

  bool get seenFirstState => _seen;

  /// Feed every Spotify state. [trackKey] identifies the track (null when
  /// there is no track).
  void update({
    required bool playing,
    required String? trackKey,
    required DateTime now,
  }) {
    tick(now);
    final hasTrack = trackKey != null;
    if (!_seen) {
      _seen = true;
    } else if (playing && hasTrack) {
      final stopped = _notPlayingSince;
      final blip =
          stopped != null &&
          now.difference(stopped) < hideGrace &&
          trackKey == _lastTrack;
      final started = !_wasPlaying && !blip;
      final changed = _lastTrack != null && trackKey != _lastTrack;
      if (started || changed) {
        _manual = false;
        _autoStartedAt = now;
      }
    }
    if (hasTrack) {
      _lastTrack = trackKey;
      _hasTrack = true;
    }
    final audible = playing && hasTrack;
    if (audible) {
      _notPlayingSince = null;
    } else {
      _notPlayingSince ??= now;
    }
    _wasPlaying = audible;
    tick(now);
  }

  /// Advances timers. Call regularly.
  void tick(DateTime now) {
    final started = _autoStartedAt;
    if (started != null && now.difference(started) >= autoDuration) {
      _autoStartedAt = null;
    }
    final stopped = _notPlayingSince;
    if (stopped != null && now.difference(stopped) >= hideGrace) {
      _hasTrack = false;
      _manual = false;
      _autoStartedAt = null;
    }
  }

  /// User tapped the mini bar (or the overlay's controls area).
  void openManually(DateTime now) {
    tick(now);
    if (!_hasTrack) return;
    _autoStartedAt = null;
    _manual = true;
  }

  /// User closed the full overlay; minimises it.
  void minimise(DateTime now) {
    _manual = false;
    _autoStartedAt = null;
    tick(now);
  }

  TakeoverPhase phase(DateTime now) {
    tick(now);
    if (!_hasTrack) return TakeoverPhase.hidden;
    if (_manual) return TakeoverPhase.fullManual;
    if (_autoStartedAt != null) return TakeoverPhase.fullAuto;
    return TakeoverPhase.mini;
  }

  /// When the next timer fires, so the UI can schedule a rebuild.
  DateTime? nextDeadline() {
    final candidates = <DateTime>[];
    final started = _autoStartedAt;
    if (started != null) candidates.add(started.add(autoDuration));
    final stopped = _notPlayingSince;
    if (stopped != null && _hasTrack) candidates.add(stopped.add(hideGrace));
    if (candidates.isEmpty) return null;
    candidates.sort();
    return candidates.first;
  }
}

/// Decides when a heating change takes over the dashboard.
///
/// A change is a different target temperature, mode or boost state. Current
/// temperature drift and the boiler switching on or off by itself do not
/// count. The first state seen never takes over.
class HeatingTakeoverLogic {
  HeatingTakeoverLogic({this.autoDuration = const Duration(seconds: 30)});

  final Duration autoDuration;

  bool _seen = false;
  String? _signature;
  bool _connected = false;
  DateTime? _autoStartedAt;
  bool _manual = false;
  bool _everChanged = false;

  /// [signature] summarises target, mode and boost. Pass connected=false
  /// when Hive is not linked.
  void update({
    required bool connected,
    required String? signature,
    required DateTime now,
  }) {
    tick(now);
    _connected = connected;
    if (!connected || signature == null) return;
    if (!_seen) {
      _seen = true;
      _signature = signature;
      return;
    }
    if (_signature != null && signature != _signature) {
      _manual = false;
      _autoStartedAt = now;
      _everChanged = true;
    }
    _signature = signature;
  }

  void tick(DateTime now) {
    final started = _autoStartedAt;
    if (started != null && now.difference(started) >= autoDuration) {
      _autoStartedAt = null;
    }
  }

  void openManually(DateTime now) {
    tick(now);
    if (!_connected) return;
    _autoStartedAt = null;
    _manual = true;
    _everChanged = true;
  }

  void minimise(DateTime now) {
    _manual = false;
    _autoStartedAt = null;
    tick(now);
  }

  TakeoverPhase phase(DateTime now) {
    tick(now);
    if (!_connected || !_seen) return TakeoverPhase.hidden;
    if (_manual) return TakeoverPhase.fullManual;
    if (_autoStartedAt != null) return TakeoverPhase.fullAuto;
    // Chip stays once a change has been shown, or once the user opened it.
    return _everChanged ? TakeoverPhase.mini : TakeoverPhase.hidden;
  }

  DateTime? nextDeadline() {
    final started = _autoStartedAt;
    return started?.add(autoDuration);
  }
}
