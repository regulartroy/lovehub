import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';

import 'kiosk_media_state.dart';

/// One Spotify Connect device (speaker, phone, TV…).
class SpotifyDevice {
  const SpotifyDevice({
    required this.id,
    required this.name,
    required this.type,
    this.isActive = false,
    this.volumePercent,
    this.supportsVolume = true,
  });

  final String id;
  final String name;

  /// `Speaker`, `Computer`, `Smartphone`, `TV`, …
  final String type;
  final bool isActive;
  final int? volumePercent;
  final bool supportsVolume;

  SpotifyDevice copyWith({bool? isActive, int? volumePercent}) => SpotifyDevice(
    id: id,
    name: name,
    type: type,
    isActive: isActive ?? this.isActive,
    volumePercent: volumePercent ?? this.volumePercent,
    supportsVolume: supportsVolume,
  );
}

class SpotifyTrack {
  const SpotifyTrack({
    required this.title,
    required this.artist,
    required this.album,
    required this.duration,
    this.artUrl,
    this.artColor = 0xFF7C4DFF,
  });

  final String title;
  final String artist;
  final String album;
  final Duration duration;
  final String? artUrl;

  /// Placeholder tint used when there is no album art (demo mode).
  final int artColor;
}

class SpotifyPlaybackState {
  const SpotifyPlaybackState({
    required this.connected,
    required this.isPlaying,
    required this.track,
    required this.position,
    required this.volumePercent,
    required this.devices,
    this.shuffle = false,
    this.message,
    this.link,
    this.reason,
    this.activeDeviceId,
    this.activeDeviceName,
    this.supportsVolume = true,
  });

  /// False while the Spotify account the kiosk uses is not linked.
  final bool connected;
  final bool isPlaying;
  final SpotifyTrack? track;
  final Duration position;
  final int volumePercent;
  final List<SpotifyDevice> devices;
  final bool shuffle;

  /// Short status line for the panel (errors, "nothing playing").
  final String? message;

  /// Which LoveHub users have linked Spotify (live proxy only).
  final SpotifyLinkInfo? link;

  /// `not_linked`, `not_allowlisted`, `reconnect`, `not_configured`, `error`.
  final String? reason;
  final String? activeDeviceId;
  final String? activeDeviceName;
  final bool supportsVolume;

  String get volumeDeviceKey {
    final account = link?.accountUid ?? '';
    final device =
        activeDeviceId ??
        activeDevice?.id ??
        activeDeviceName ??
        activeDevice?.name ??
        'unknown';
    return '$account|$device';
  }

  SpotifyDevice? get activeDevice {
    for (final d in devices) {
      if (d.isActive) return d;
    }
    return null;
  }

  SpotifyPlaybackState copyWith({
    bool? connected,
    bool? isPlaying,
    SpotifyTrack? track,
    Duration? position,
    int? volumePercent,
    List<SpotifyDevice>? devices,
    bool? shuffle,
    String? message,
    SpotifyLinkInfo? link,
    String? reason,
    bool? supportsVolume,
  }) => SpotifyPlaybackState(
    connected: connected ?? this.connected,
    isPlaying: isPlaying ?? this.isPlaying,
    track: track ?? this.track,
    position: position ?? this.position,
    volumePercent: volumePercent ?? this.volumePercent,
    devices: devices ?? this.devices,
    shuffle: shuffle ?? this.shuffle,
    message: message ?? this.message,
    link: link ?? this.link,
    reason: reason ?? this.reason,
    activeDeviceId: activeDeviceId,
    activeDeviceName: activeDeviceName,
    supportsVolume: supportsVolume ?? this.supportsVolume,
  );
}

/// A one-tap house preset: which speaker, what to play, how loud.
enum SpotifyPreset {
  kitchenRadio('Kitchen radio', 'Kitchen speaker', 35),
  dinner('Dinner jazz', 'Living room', 25),
  party('Party mix', 'Whole house', 60),
  windDown('Wind down', 'Bedroom', 15);

  const SpotifyPreset(this.label, this.deviceName, this.volumePercent);

  final String label;
  final String deviceName;
  final int volumePercent;
}

/// House playback control for the kiosk.
///
/// The live implementation talks to the LoveHub backend proxy
/// (`kioskSpotify*` Cloud Functions), which holds the Spotify tokens.
/// Until that proxy is deployed and the house account is linked, the kiosk
/// uses [DemoSpotifyKioskService].
abstract class SpotifyKioskService {
  /// True for the interactive preview/demo implementation.
  bool get isDemo;

  SpotifyPlaybackState get state;

  Stream<SpotifyPlaybackState> get changes;

  Future<void> refresh();
  Future<void> play();
  Future<void> pause();
  Future<void> next();
  Future<void> previous();
  Future<void> setVolume(int percent);
  Future<void> transferTo(String deviceId);
  Future<void> applyPreset(SpotifyPreset preset);

  void dispose();
}

/// Interactive preview: every control works, nothing leaves the device.
class DemoSpotifyKioskService implements SpotifyKioskService {
  DemoSpotifyKioskService({bool autoTick = true}) {
    if (autoTick) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) => tick());
    }
  }

  static const List<SpotifyTrack> _queue = [
    SpotifyTrack(
      title: 'Sunday Morning',
      artist: 'Maroon 5',
      album: 'Songs About Jane',
      duration: Duration(minutes: 4, seconds: 4),
      artColor: 0xFFFF80AB,
    ),
    SpotifyTrack(
      title: 'Dreams',
      artist: 'Fleetwood Mac',
      album: 'Rumours',
      duration: Duration(minutes: 4, seconds: 17),
      artColor: 0xFFB388FF,
    ),
    SpotifyTrack(
      title: 'Lovely Day',
      artist: 'Bill Withers',
      album: 'Menagerie',
      duration: Duration(minutes: 4, seconds: 15),
      artColor: 0xFFFFD54F,
    ),
    SpotifyTrack(
      title: 'Here Comes the Sun',
      artist: 'The Beatles',
      album: 'Abbey Road',
      duration: Duration(minutes: 3, seconds: 5),
      artColor: 0xFF69F0AE,
    ),
  ];

  static const Map<SpotifyPreset, int> _presetTrack = {
    SpotifyPreset.kitchenRadio: 2,
    SpotifyPreset.dinner: 0,
    SpotifyPreset.party: 3,
    SpotifyPreset.windDown: 1,
  };

  final _controller = StreamController<SpotifyPlaybackState>.broadcast();
  Timer? _ticker;
  int _index = 0;

  SpotifyPlaybackState _state = SpotifyPlaybackState(
    connected: false,
    isPlaying: true,
    track: _queue[0],
    position: const Duration(seconds: 62),
    volumePercent: 35,
    devices: const [
      SpotifyDevice(
        id: 'demo-kitchen',
        name: 'Kitchen speaker',
        type: 'Speaker',
        isActive: true,
        volumePercent: 35,
      ),
      SpotifyDevice(
        id: 'demo-living',
        name: 'Living room',
        type: 'Speaker',
        volumePercent: 30,
      ),
      SpotifyDevice(
        id: 'demo-bedroom',
        name: 'Bedroom',
        type: 'Speaker',
        volumePercent: 20,
      ),
      SpotifyDevice(
        id: 'demo-group',
        name: 'Whole house',
        type: 'Speaker group',
        volumePercent: 45,
      ),
      SpotifyDevice(
        id: 'demo-phone',
        name: "Tom's Pixel",
        type: 'Smartphone',
        volumePercent: 50,
      ),
    ],
  );

  @override
  bool get isDemo => true;

  @override
  SpotifyPlaybackState get state => _state;

  @override
  Stream<SpotifyPlaybackState> get changes => _controller.stream;

  void _emit(SpotifyPlaybackState next) {
    _state = next;
    if (!_controller.isClosed) _controller.add(next);
  }

  /// Advances the demo progress by one second while playing.
  void tick() {
    if (!_state.isPlaying) return;
    final track = _state.track;
    if (track == null) return;
    final next = _state.position + const Duration(seconds: 1);
    if (next >= track.duration) {
      _step(1);
    } else {
      _emit(_state.copyWith(position: next));
    }
  }

  void _step(int delta) {
    _index = (_index + delta) % _queue.length;
    _emit(_state.copyWith(track: _queue[_index], position: Duration.zero));
  }

  @override
  Future<void> refresh() async {}

  @override
  Future<void> play() async => _emit(_state.copyWith(isPlaying: true));

  @override
  Future<void> pause() async => _emit(_state.copyWith(isPlaying: false));

  @override
  Future<void> next() async => _step(1);

  @override
  Future<void> previous() async {
    if (_state.position > const Duration(seconds: 3)) {
      _emit(_state.copyWith(position: Duration.zero));
      return;
    }
    _step(-1);
  }

  @override
  Future<void> setVolume(int percent) async {
    _emit(_state.copyWith(volumePercent: percent.clamp(0, 100)));
  }

  @override
  Future<void> transferTo(String deviceId) async {
    _emit(
      _state.copyWith(
        devices: [
          for (final d in _state.devices) d.copyWith(isActive: d.id == deviceId),
        ],
      ),
    );
  }

  @override
  Future<void> applyPreset(SpotifyPreset preset) async {
    final target = _state.devices.where((d) => d.name == preset.deviceName);
    if (target.isNotEmpty) await transferTo(target.first.id);
    _index = _presetTrack[preset] ?? 0;
    _emit(
      _state.copyWith(
        track: _queue[_index],
        position: Duration.zero,
        isPlaying: true,
        volumePercent: preset.volumePercent,
      ),
    );
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _controller.close();
  }
}

/// One hub member and whether they have linked their own Spotify.
class SpotifyMemberLink {
  const SpotifyMemberLink({
    required this.uid,
    required this.name,
    required this.linked,
    this.spotifyDisplayName,
  });

  final String uid;
  final String name;
  final bool linked;
  final String? spotifyDisplayName;
}

/// Per-user Spotify linking summary returned by `kioskSpotifyState`.
class SpotifyLinkInfo {
  const SpotifyLinkInfo({
    required this.meUid,
    required this.meLinked,
    this.meDisplayName,
    this.selectedUid,
    this.accountUid,
    this.accountName,
    this.accountDisplayName,
    this.accountLinked = false,
    this.members = const [],
  });

  final String meUid;
  final bool meLinked;
  final String? meDisplayName;

  /// Hub pointer (`sharedHubs/{hubId}.kioskSpotifyUid`), null = signed-in user.
  final String? selectedUid;
  final String? accountUid;
  final String? accountName;
  final String? accountDisplayName;
  final bool accountLinked;
  final List<SpotifyMemberLink> members;

  static SpotifyLinkInfo? fromMap(dynamic raw) {
    if (raw is! Map) return null;
    final me = raw['me'] is Map ? raw['me'] as Map : const {};
    final account = raw['account'] is Map ? raw['account'] as Map : null;
    final members = <SpotifyMemberLink>[];
    if (raw['members'] is List) {
      for (final m in raw['members'] as List) {
        if (m is! Map || m['uid'] is! String) continue;
        members.add(
          SpotifyMemberLink(
            uid: m['uid'] as String,
            name: (m['name'] as String?) ?? 'Member',
            linked: m['linked'] == true,
            spotifyDisplayName: m['spotifyDisplayName'] as String?,
          ),
        );
      }
    }
    return SpotifyLinkInfo(
      meUid: (me['uid'] as String?) ?? '',
      meLinked: me['linked'] == true,
      meDisplayName: me['displayName'] as String?,
      selectedUid: raw['selectedUid'] as String?,
      accountUid: account?['uid'] as String?,
      accountName: account?['name'] as String?,
      accountDisplayName: account?['displayName'] as String?,
      accountLinked: account?['linked'] == true,
      members: members,
    );
  }
}

/// Message shown when Spotify refuses an account that is not on the
/// developer app's allowlist.
const spotifyNotAllowlistedMessage =
    'Ask Tom to add your Spotify email to LoveHub.';

/// Calls the LoveHub backend proxy (`kioskSpotify*` Cloud Functions), which
/// holds each user's Spotify tokens server-side.
class ProxySpotifyKioskService implements SpotifyKioskService {
  ProxySpotifyKioskService({
    required this.hubId,
    Future<dynamic> Function(String name, Map<String, dynamic> data)? call,
    bool autoPoll = true,
  }) : _call = call ?? _firebaseCall,
       _autoPoll = autoPoll {
    if (autoPoll) {
      _poll = Timer.periodic(const Duration(seconds: 6), (_) => refresh());
    }
    unawaited(refresh());
  }

  final String hubId;
  final Future<dynamic> Function(String name, Map<String, dynamic> data) _call;
  final _controller = StreamController<SpotifyPlaybackState>.broadcast();
  final bool _autoPoll;
  Timer? _poll;
  bool _busy = false;
  bool _refreshQueued = false;
  bool _disposed = false;
  int _generation = 0;
  final _volumeHold = KioskVolumeHold();
  final _backoff = KioskPollBackoff();
  final _errors = KioskControlErrors();
  final Set<String> _volumeBlocked = {};
  int? _confirmedVolume;
  String? _dragDeviceId;
  String? _dragDeviceKey;
  ({int percent, String? deviceId, String key, int generation})? _queuedVolume;
  Future<void>? _volumeWorker;

  Stream<String> get controlErrors => _errors.stream;

  SpotifyPlaybackState _state = const SpotifyPlaybackState(
    connected: false,
    isPlaying: false,
    track: null,
    position: Duration.zero,
    volumePercent: 0,
    devices: [],
    message: 'Checking Spotify…',
  );

  static Future<dynamic> _firebaseCall(
    String name,
    Map<String, dynamic> data,
  ) async {
    final functions = FirebaseFunctions.instanceFor(region: 'europe-west2');
    final result = await functions
        .httpsCallable(
          name,
          options: HttpsCallableOptions(timeout: const Duration(seconds: 25)),
        )
        .call<dynamic>(data);
    return result.data;
  }

  @override
  bool get isDemo => false;

  @override
  SpotifyPlaybackState get state => _state;

  @override
  Stream<SpotifyPlaybackState> get changes => _controller.stream;

  void _emit(SpotifyPlaybackState next) {
    if (_disposed) return;
    _state = next;
    if (!_controller.isClosed) _controller.add(next);
  }

  static Map<String, dynamic> _map(dynamic v) =>
      v is Map ? v.map((k, val) => MapEntry(k.toString(), val)) : {};

  static SpotifyPlaybackState parseState(dynamic raw) {
    final m = _map(raw);
    final t = m['track'] is Map ? _map(m['track']) : null;
    final devices = <SpotifyDevice>[];
    if (m['devices'] is List) {
      for (final d in m['devices'] as List) {
        if (d is! Map || d['id'] is! String) continue;
        final dm = _map(d);
        devices.add(
          SpotifyDevice(
            id: dm['id'] as String,
            name: (dm['name'] as String?) ?? 'Speaker',
            type: (dm['type'] as String?) ?? '',
            isActive: dm['isActive'] == true,
            volumePercent: (dm['volumePercent'] as num?)?.toInt(),
            supportsVolume: dm['supportsVolume'] != false,
          ),
        );
      }
    }
    return SpotifyPlaybackState(
      connected: m['connected'] == true,
      isPlaying: m['isPlaying'] == true,
      track: t == null
          ? null
          : SpotifyTrack(
              title: (t['title'] as String?) ?? '',
              artist: (t['artist'] as String?) ?? '',
              album: (t['album'] as String?) ?? '',
              duration: Duration(
                milliseconds: (t['durationMs'] as num?)?.toInt() ?? 0,
              ),
              artUrl: t['artUrl'] as String?,
            ),
      position: Duration(
        milliseconds: (m['positionMs'] as num?)?.toInt() ?? 0,
      ),
      volumePercent: (m['volumePercent'] as num?)?.toInt() ?? 0,
      devices: devices,
      message: m['message'] as String?,
      link: SpotifyLinkInfo.fromMap(m['link']),
      reason: m['reason'] as String?,
      activeDeviceId: m['activeDeviceId'] as String?,
      activeDeviceName: m['activeDeviceName'] as String?,
      supportsVolume: m['supportsVolume'] != false,
    );
  }

  String _describe(Object error) {
    if (error is FirebaseFunctionsException) {
      final details = error.details;
      final status = details is Map ? details['status'] : null;
      if (status == 'not_allowlisted') return spotifyNotAllowlistedMessage;
      if (status == 'not_configured' || error.code == 'unavailable' &&
          (error.message ?? '').contains('not configured')) {
        return 'Spotify is not set up on the server yet.';
      }
      if (error.code == 'unauthenticated' && status == 'reconnect') {
        return 'Spotify needs reconnecting. Link it again.';
      }
      if (error.code == 'failed-precondition') {
        return 'Spotify is not linked yet.';
      }
      return error.message ?? 'Spotify did not respond.';
    }
    return 'Spotify did not respond.';
  }

  void _recordFailure(Object error) {
    _lastRateLimited =
        kioskErrorStatus(error) == 'rate_limited' ||
        (error is FirebaseFunctionsException &&
            error.code == 'resource-exhausted');
    _backoff.fail(
      error,
      base: const Duration(seconds: 6),
      onReady: _autoPoll && !_disposed ? () => unawaited(refresh()) : null,
    );
  }

  String? get _currentDeviceId =>
      _state.activeDeviceId ?? _state.activeDevice?.id;

  void startVolumeDrag() {
    if (!_state.supportsVolume) return;
    _confirmedVolume ??= _state.volumePercent;
    _volumeHold.start(_state.volumePercent);
    _dragDeviceId = _currentDeviceId;
    _dragDeviceKey = _state.volumeDeviceKey;
  }

  void previewVolume(int percent) {
    if (!_state.supportsVolume) return;
    if (!_volumeHold.dragging) startVolumeDrag();
    final value = percent.clamp(0, 100);
    _volumeHold.preview(value);
    _emit(_state.copyWith(volumePercent: value));
  }

  @override
  Future<void> refresh() async {
    if (_disposed || _busy || _backoff.blocked) return;
    _busy = true;
    final generation = _generation;
    final volumeRevision = _volumeHold.revision;
    final heldAtStart = _volumeHold.active;
    try {
      final data = await _call('kioskSpotifyState', {'hubId': hubId});
      if (_disposed || generation != _generation) return;
      if (data is! Map || data['connected'] is! bool) {
        throw const FormatException('Invalid Spotify state');
      }
      var next = parseState(data);
      _backoff.succeed();
      final sameAccount = _state.link?.accountUid == next.link?.accountUid;
      if (data['preservePlayback'] == true &&
          sameAccount &&
          _state.connected &&
          _state.track != null) {
        next = _state.copyWith(
          isPlaying: next.isPlaying,
          volumePercent: next.volumePercent,
          link: next.link,
        );
      }
      if (!next.connected || !sameAccount) {
        _volumeHold.clear();
        _confirmedVolume = null;
      }
      if (next.connected) {
        if (!_volumeHold.active &&
            !heldAtStart &&
            volumeRevision == _volumeHold.revision) {
          _confirmedVolume =
              (data['volumePercent'] as num?)?.toInt() ?? next.volumePercent;
        }
        final hold = _volumeHold.value;
        if (sameAccount && hold != null) {
          next = next.copyWith(volumePercent: hold);
        } else if (sameAccount &&
            (heldAtStart || volumeRevision != _volumeHold.revision)) {
          // This poll started before the latest volume change settled.
          next = next.copyWith(volumePercent: _state.volumePercent);
        }
        if (_volumeBlocked.contains(next.volumeDeviceKey)) {
          next = next.copyWith(supportsVolume: false);
        }
      }
      _emit(next);
    } catch (error) {
      if (_disposed || generation != _generation) return;
      final transient = kioskTransientError(error);
      if (transient) {
        _recordFailure(error);
      }
      if (transient && _state.connected) return;
      final msg = _describe(error);
      _emit(
        SpotifyPlaybackState(
          connected: false,
          isPlaying: false,
          track: null,
          position: Duration.zero,
          volumePercent: _state.volumePercent,
          devices: const [],
          message: msg,
          link: _state.link,
          reason: msg == spotifyNotAllowlistedMessage
              ? 'not_allowlisted'
              : 'error',
        ),
      );
    } finally {
      _busy = false;
      if (_refreshQueued && !_disposed) {
        _refreshQueued = false;
        unawaited(refresh());
      }
    }
  }

  Future<void> _refreshAfterControl() async {
    if (_disposed || _backoff.blocked) return;
    if (_busy) {
      _refreshQueued = true;
      return;
    }
    await refresh();
  }

  Future<void> _control(Map<String, dynamic> payload) async {
    if (_disposed) return;
    final action = payload['action'];
    final changesAccount = action == 'unlink' || action == 'selectAccount';
    if (!changesAccount && _backoff.blocked && _lastRateLimited) {
      _errors.add(
        'Spotify is receiving too many requests. Please wait a moment.',
      );
      return;
    }
    try {
      await _call('kioskSpotifyControl', {'hubId': hubId, ...payload});
    } catch (error) {
      if (_disposed) return;
      if (kioskErrorStatus(error) == 'rate_limited' ||
          (error is FirebaseFunctionsException &&
              error.code == 'resource-exhausted')) {
        _recordFailure(error);
      }
      _errors.add(_controlMessage(error));
      return;
    }
    if (_disposed) return;
    if (changesAccount || action == 'transfer') {
      _generation++;
      _volumeHold.clear();
      _queuedVolume = null;
      _confirmedVolume = null;
      _dragDeviceId = null;
      _dragDeviceKey = null;
    }
    if (changesAccount) {
      _emit(
        SpotifyPlaybackState(
          connected: false,
          isPlaying: false,
          track: null,
          position: Duration.zero,
          volumePercent: 0,
          devices: const [],
          message: 'Checking Spotify…',
          link: _state.link,
        ),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 400));
    if (changesAccount && _backoff.blocked) {
      // The previous account's cooldown must not prevent loading the new one.
      if (_lastRateLimited) _backoff.dispose();
    }
    await _refreshAfterControl();
  }

  bool _lastRateLimited = false;

  String _controlMessage(Object error) {
    final status = kioskErrorStatus(error);
    if (status == 'volume_disallowed') return spotifyVolumeDisabledMessage;
    if (status == 'not_allowlisted' ||
        status == 'not_configured' ||
        status == 'reconnect') {
      return _describe(error);
    }
    return kioskControlErrorMessage(error, 'Spotify');
  }

  @override
  Future<void> play() => _control({'action': 'play'});
  @override
  Future<void> pause() => _control({'action': 'pause'});
  @override
  Future<void> next() => _control({'action': 'next'});
  @override
  Future<void> previous() => _control({'action': 'previous'});

  @override
  Future<void> setVolume(int percent) {
    if (_disposed) return Future<void>.value();
    final key = _volumeHold.dragging && _dragDeviceKey != null
        ? _dragDeviceKey!
        : _state.volumeDeviceKey;
    if (!_state.supportsVolume || _volumeBlocked.contains(key)) {
      _volumeHold.clear();
      return Future<void>.value();
    }
    final deviceId = _volumeHold.dragging ? _dragDeviceId : _currentDeviceId;
    final value = percent.clamp(0, 100);
    _confirmedVolume ??= _state.volumePercent;
    _volumeHold.release(value);
    _emit(_state.copyWith(volumePercent: value));
    _queuedVolume = (
      percent: value,
      deviceId: deviceId,
      key: key,
      generation: _generation,
    );
    if (_volumeWorker != null) return _volumeWorker!;
    _volumeHold.beginRequest();
    final done = Completer<void>();
    _volumeWorker = done.future;
    unawaited(() async {
      try {
        await _sendQueuedVolumes();
      } finally {
        _volumeHold.endRequest();
        _volumeWorker = null;
        done.complete();
      }
    }());
    return done.future;
  }

  Future<void> _sendQueuedVolumes() async {
    while (_queuedVolume != null && !_disposed) {
      final request = _queuedVolume!;
      _queuedVolume = null;
      if (request.generation != _generation) continue;
      try {
        if (_volumeBlocked.contains(request.key)) continue;
        if (_backoff.blocked && _lastRateLimited) {
          throw _LocalRateLimit();
        }
        await _call('kioskSpotifyControl', {
          'hubId': hubId,
          'action': 'volume',
          'volumePercent': request.percent,
          if (request.deviceId != null && request.deviceId!.isNotEmpty)
            'deviceId': request.deviceId,
        });
        if (_disposed || request.generation != _generation) continue;
        _confirmedVolume = request.percent;
      } catch (error) {
        if (_disposed || request.generation != _generation) continue;
        final status = kioskErrorStatus(error);
        if (error is! _LocalRateLimit &&
            (status == 'rate_limited' ||
                (error is FirebaseFunctionsException &&
                    error.code == 'resource-exhausted'))) {
          _recordFailure(error);
        }
        if (status == 'volume_disallowed') {
          _volumeBlocked.add(request.key);
        }
        if (_queuedVolume == null && !_volumeHold.dragging) {
          final previous = _confirmedVolume ?? _state.volumePercent;
          _volumeHold.value = previous;
          _emit(_state.copyWith(volumePercent: previous));
        }
        if (status == 'volume_disallowed' &&
            _state.volumeDeviceKey == request.key) {
          _emit(_state.copyWith(supportsVolume: false));
        }
        _errors.add(
          error is _LocalRateLimit
              ? 'Spotify is receiving too many requests. Please wait a moment.'
              : _controlMessage(error),
        );
      }
    }
  }

  @override
  Future<void> transferTo(String deviceId) =>
      _control({'action': 'transfer', 'deviceId': deviceId});

  @override
  Future<void> applyPreset(SpotifyPreset preset) async {
    final target = _state.devices.where(
      (d) => d.name.toLowerCase() == preset.deviceName.toLowerCase(),
    );
    if (target.isNotEmpty) {
      await transferTo(target.first.id);
    }
    await setVolume(preset.volumePercent);
  }

  /// Starts linking the signed-in user's own Spotify. Returns the URL.
  Future<String?> startLink() async {
    try {
      final data = _map(await _call('kioskSpotifyAuthStart', {'hubId': hubId}));
      return data['url'] as String?;
    } catch (error) {
      if (!_disposed) _errors.add(_controlMessage(error));
      return null;
    }
  }

  /// Removes the signed-in user's own Spotify link.
  Future<void> unlinkMine() => _control({'action': 'unlink'});

  /// Chooses which member's linked account this hub's kiosk controls.
  /// Null means "whoever is signed in on the kiosk".
  Future<void> selectAccount(String? uid) =>
      _control({'action': 'selectAccount', 'accountUid': uid});

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    _volumeHold.clear();
    _backoff.dispose();
    _errors.dispose();
    _controller.close();
  }
}

class _LocalRateLimit implements Exception {}
