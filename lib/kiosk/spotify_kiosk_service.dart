import 'dart:async';

/// One Spotify Connect device (speaker, phone, TV…).
class SpotifyDevice {
  const SpotifyDevice({
    required this.id,
    required this.name,
    required this.type,
    this.isActive = false,
    this.volumePercent,
  });

  final String id;
  final String name;

  /// `Speaker`, `Computer`, `Smartphone`, `TV`, …
  final String type;
  final bool isActive;
  final int? volumePercent;

  SpotifyDevice copyWith({bool? isActive, int? volumePercent}) => SpotifyDevice(
    id: id,
    name: name,
    type: type,
    isActive: isActive ?? this.isActive,
    volumePercent: volumePercent ?? this.volumePercent,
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
  });

  /// False while the house Spotify account is not linked through the proxy.
  final bool connected;
  final bool isPlaying;
  final SpotifyTrack? track;
  final Duration position;
  final int volumePercent;
  final List<SpotifyDevice> devices;
  final bool shuffle;

  /// Short status line for the panel (errors, "nothing playing").
  final String? message;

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
  }) => SpotifyPlaybackState(
    connected: connected ?? this.connected,
    isPlaying: isPlaying ?? this.isPlaying,
    track: track ?? this.track,
    position: position ?? this.position,
    volumePercent: volumePercent ?? this.volumePercent,
    devices: devices ?? this.devices,
    shuffle: shuffle ?? this.shuffle,
    message: message ?? this.message,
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

/// Calls the LoveHub backend proxy. Not wired on the preview yet: the
/// proxy functions are in the branch but not deployed, so [connect] reports
/// "not connected" and the kiosk stays in demo mode.
class ProxySpotifyKioskService implements SpotifyKioskService {
  ProxySpotifyKioskService({required this.hubId, DemoSpotifyKioskService? fallback})
    : _fallback = fallback ?? DemoSpotifyKioskService(autoTick: false);

  final String hubId;
  final DemoSpotifyKioskService _fallback;

  /// Callable names the proxy will expose (see docs/kiosk-setup.md).
  static const stateCallable = 'kioskSpotifyState';
  static const controlCallable = 'kioskSpotifyControl';

  @override
  bool get isDemo => true;

  @override
  SpotifyPlaybackState get state => _fallback.state;

  @override
  Stream<SpotifyPlaybackState> get changes => _fallback.changes;

  @override
  Future<void> refresh() => _fallback.refresh();
  @override
  Future<void> play() => _fallback.play();
  @override
  Future<void> pause() => _fallback.pause();
  @override
  Future<void> next() => _fallback.next();
  @override
  Future<void> previous() => _fallback.previous();
  @override
  Future<void> setVolume(int percent) => _fallback.setVolume(percent);
  @override
  Future<void> transferTo(String deviceId) => _fallback.transferTo(deviceId);
  @override
  Future<void> applyPreset(SpotifyPreset preset) =>
      _fallback.applyPreset(preset);

  @override
  void dispose() => _fallback.dispose();
}
