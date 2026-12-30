import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';

import 'kiosk_media_state.dart';

class SonosTrack {
  const SonosTrack({required this.title, required this.artist, this.artUrl});
  final String title;
  final String artist;
  final String? artUrl;
}

/// A Sonos group (one or more rooms playing together).
class SonosGroup {
  const SonosGroup({
    required this.id,
    required this.name,
    required this.rooms,
    required this.isPlaying,
    this.volume,
    this.track,
    this.supportsVolume = true,
  });

  final String id;
  final String name;
  final List<String> rooms;
  final bool isPlaying;
  final int? volume;
  final SonosTrack? track;
  final bool supportsVolume;

  SonosGroup withVolume(int? volume, {bool? supportsVolume}) => SonosGroup(
    id: id,
    name: name,
    rooms: rooms,
    isPlaying: isPlaying,
    volume: volume,
    track: track,
    supportsVolume: supportsVolume ?? this.supportsVolume,
  );
}

class SonosFavorite {
  const SonosFavorite({required this.id, required this.name, this.imageUrl});
  final String id;
  final String name;
  final String? imageUrl;
}

class SonosMemberLink {
  const SonosMemberLink({required this.uid, required this.name, required this.linked});
  final String uid;
  final String name;
  final bool linked;
}

class SonosLinkInfo {
  const SonosLinkInfo({
    required this.meUid,
    required this.meLinked,
    this.selectedUid,
    this.accountUid,
    this.accountName,
    this.accountLinked = false,
    this.members = const [],
  });

  final String meUid;
  final bool meLinked;
  final String? selectedUid;
  final String? accountUid;
  final String? accountName;
  final bool accountLinked;
  final List<SonosMemberLink> members;

  static SonosLinkInfo? fromMap(dynamic raw) {
    if (raw is! Map) return null;
    final me = raw['me'] is Map ? raw['me'] as Map : const {};
    final account = raw['account'] is Map ? raw['account'] as Map : null;
    final members = <SonosMemberLink>[];
    if (raw['members'] is List) {
      for (final m in raw['members'] as List) {
        if (m is! Map || m['uid'] is! String) continue;
        members.add(
          SonosMemberLink(
            uid: m['uid'] as String,
            name: (m['name'] as String?) ?? 'Member',
            linked: m['linked'] == true,
          ),
        );
      }
    }
    return SonosLinkInfo(
      meUid: (me['uid'] as String?) ?? '',
      meLinked: me['linked'] == true,
      selectedUid: raw['selectedUid'] as String?,
      accountUid: account?['uid'] as String?,
      accountName: account?['name'] as String?,
      accountLinked: account?['linked'] == true,
      members: members,
    );
  }
}

class SonosKioskState {
  const SonosKioskState({
    required this.configured,
    required this.connected,
    this.reason,
    this.message,
    this.groups = const [],
    this.favorites = const [],
    this.link,
  });

  final bool configured;
  final bool connected;

  /// `not_configured`, `not_linked`, `reconnect`, `error`, or null.
  final String? reason;
  final String? message;
  final List<SonosGroup> groups;
  final List<SonosFavorite> favorites;
  final SonosLinkInfo? link;

  static Map<String, dynamic> _map(dynamic v) =>
      v is Map ? v.map((k, val) => MapEntry(k.toString(), val)) : {};

  static SonosKioskState parse(dynamic raw) {
    final m = _map(raw);
    final groups = <SonosGroup>[];
    if (m['groups'] is List) {
      for (final g in m['groups'] as List) {
        if (g is! Map || g['id'] is! String) continue;
        final gm = _map(g);
        final t = gm['track'] is Map ? _map(gm['track']) : null;
        groups.add(
          SonosGroup(
            id: gm['id'] as String,
            name: (gm['name'] as String?) ?? 'Group',
            rooms: gm['rooms'] is List
                ? [for (final r in gm['rooms'] as List) r.toString()]
                : const [],
            isPlaying: gm['isPlaying'] == true,
            volume: (gm['volume'] as num?)?.toInt(),
            supportsVolume: gm['supportsVolume'] != false,
            track: t == null
                ? null
                : SonosTrack(
                    title: (t['title'] as String?) ?? '',
                    artist: (t['artist'] as String?) ?? '',
                    artUrl: t['artUrl'] as String?,
                  ),
          ),
        );
      }
    }
    final favorites = <SonosFavorite>[];
    if (m['favorites'] is List) {
      for (final f in m['favorites'] as List) {
        if (f is! Map || f['id'] is! String) continue;
        favorites.add(
          SonosFavorite(
            id: f['id'] as String,
            name: (f['name'] as String?) ?? 'Favourite',
            imageUrl: f['imageUrl'] as String?,
          ),
        );
      }
    }
    return SonosKioskState(
      configured: m['configured'] == true,
      connected: m['connected'] == true,
      reason: m['reason'] as String?,
      message: m['message'] as String?,
      groups: groups,
      favorites: favorites,
      link: SonosLinkInfo.fromMap(m['link']),
    );
  }
}

/// Talks to the `kioskSonos*` Cloud Functions (per-user Sonos linking).
class SonosKioskService {
  SonosKioskService({
    required this.hubId,
    Future<dynamic> Function(String name, Map<String, dynamic> data)? call,
    bool autoPoll = true,
  }) : _call = call ?? _firebaseCall,
       _autoPoll = autoPoll {
    if (autoPoll) {
      _poll = Timer.periodic(const Duration(seconds: 8), (_) => refresh());
    }
    unawaited(refresh());
  }

  final String hubId;
  final Future<dynamic> Function(String name, Map<String, dynamic> data) _call;
  final _controller = StreamController<SonosKioskState>.broadcast();
  final bool _autoPoll;
  Timer? _poll;
  bool _busy = false;
  bool _refreshQueued = false;
  bool _disposed = false;
  int _generation = 0;
  bool _lastRateLimited = false;
  final _backoff = KioskPollBackoff();
  final _errors = KioskControlErrors();
  final Map<String, KioskVolumeHold> _holds = {};
  final Map<String, int?> _confirmedVolumes = {};
  final Set<String> _volumeBlocked = {};
  final Map<String, ({int volume, int generation})> _queuedVolumes = {};
  final Map<String, Future<void>> _volumeWorkers = {};

  Stream<String> get controlErrors => _errors.stream;

  SonosKioskState _state = const SonosKioskState(
    configured: false,
    connected: false,
    message: 'Checking Sonos…',
  );

  SonosKioskState get state => _state;
  Stream<SonosKioskState> get changes => _controller.stream;

  static Future<dynamic> _firebaseCall(String name, Map<String, dynamic> data) async {
    final functions = FirebaseFunctions.instanceFor(region: 'europe-west2');
    final result = await functions
        .httpsCallable(
          name,
          options: HttpsCallableOptions(timeout: const Duration(seconds: 30)),
        )
        .call<dynamic>(data);
    return result.data;
  }

  void _emit(SonosKioskState next) {
    if (_disposed) return;
    _state = next;
    if (!_controller.isClosed) _controller.add(next);
  }

  void _showVolume(String groupId, int? volume, {bool? supportsVolume}) {
    final st = _state;
    _emit(
      SonosKioskState(
        configured: st.configured,
        connected: st.connected,
        reason: st.reason,
        message: st.message,
        groups: [
          for (final g in st.groups)
            if (g.id == groupId)
              g.withVolume(volume, supportsVolume: supportsVolume)
            else
              g,
        ],
        favorites: st.favorites,
        link: st.link,
      ),
    );
  }

  void _recordFailure(Object error) {
    _lastRateLimited =
        kioskErrorStatus(error) == 'rate_limited' ||
        (error is FirebaseFunctionsException &&
            error.code == 'resource-exhausted');
    _backoff.fail(
      error,
      base: const Duration(seconds: 8),
      onReady: _autoPoll && !_disposed ? () => unawaited(refresh()) : null,
    );
  }

  SonosGroup? _group(String id) {
    for (final g in _state.groups) {
      if (g.id == id) return g;
    }
    return null;
  }

  void startVolumeDrag(String groupId) {
    final g = _group(groupId);
    if (g == null || !g.supportsVolume) return;
    final hold = _holds.putIfAbsent(groupId, KioskVolumeHold.new);
    if (!hold.active) _confirmedVolumes[groupId] = g.volume;
    hold.start(g.volume ?? 0);
  }

  void previewVolume(String groupId, int volume) {
    final g = _group(groupId);
    if (g == null || !g.supportsVolume) return;
    final existing = _holds[groupId];
    if (existing == null || !existing.dragging) startVolumeDrag(groupId);
    final value = volume.clamp(0, 100);
    _holds[groupId]!.preview(value);
    _showVolume(groupId, value);
  }

  void _clearVolumeHolds() {
    for (final hold in _holds.values) {
      hold.clear();
    }
    _confirmedVolumes.clear();
    _queuedVolumes.clear();
  }

  Future<void> refresh() async {
    if (_disposed || _busy || _backoff.blocked) return;
    _busy = true;
    final generation = _generation;
    final revisions = {for (final e in _holds.entries) e.key: e.value.revision};
    final heldAtStart = {
      for (final e in _holds.entries)
        if (e.value.active) e.key,
    };
    try {
      final data = await _call('kioskSonosState', {'hubId': hubId});
      if (_disposed || generation != _generation) return;
      if (data is! Map) throw const FormatException('Invalid Sonos state');
      final parsed = SonosKioskState.parse(data);
      _backoff.succeed();
      final sameAccount = _state.link?.accountUid == parsed.link?.accountUid;
      if (!parsed.connected || !sameAccount) {
        _clearVolumeHolds();
        _volumeBlocked.clear();
      }
      final groups = <SonosGroup>[];
      for (final g in parsed.groups) {
        var volume = g.volume;
        final hold = _holds[g.id];
        if (sameAccount && parsed.connected && hold != null) {
          if (hold.value != null) {
            volume = hold.value;
          } else if (heldAtStart.contains(g.id) ||
              hold.revision != (revisions[g.id] ?? 0)) {
            volume = _group(g.id)?.volume ?? volume;
          }
        }
        groups.add(
          g.withVolume(
            volume,
            supportsVolume: g.supportsVolume && !_volumeBlocked.contains(g.id),
          ),
        );
      }
      _emit(
        SonosKioskState(
          configured: parsed.configured,
          connected: parsed.connected,
          reason: parsed.reason,
          message: parsed.message,
          groups: groups,
          favorites: parsed.favorites,
          link: parsed.link,
        ),
      );
    } catch (error) {
      if (_disposed || generation != _generation) return;
      final details = error is FirebaseFunctionsException
          ? error.details
          : null;
      final notConfigured =
          (details is Map && details['status'] == 'not_configured') ||
          (error is FirebaseFunctionsException &&
              (error.message ?? '').contains('not configured'));
      final transient = kioskTransientError(error);
      if (transient) _recordFailure(error);
      if (transient && _state.connected) return;
      _clearVolumeHolds();
      _emit(
        SonosKioskState(
          configured: error is FirebaseFunctionsException
              ? !notConfigured
              : _state.configured,
          connected: false,
          reason: notConfigured ? 'not_configured' : 'error',
          message: notConfigured
              ? 'Sonos is not set up yet.'
              : error is FirebaseFunctionsException
              ? (error.message ?? 'Sonos did not respond.')
              : 'Sonos did not respond.',
          link: _state.link,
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

  bool _isRateLimited(Object error) =>
      kioskErrorStatus(error) == 'rate_limited' ||
      (error is FirebaseFunctionsException &&
          error.code == 'resource-exhausted');

  Future<void> _control(Map<String, dynamic> payload) async {
    if (_disposed) return;
    final action = payload['action'];
    final changesAccount = action == 'unlink' || action == 'selectAccount';
    if (!changesAccount && _backoff.blocked && _lastRateLimited) {
      _errors.add(
        'Sonos is receiving too many requests. Please wait a moment.',
      );
      return;
    }
    try {
      await _call('kioskSonosControl', {'hubId': hubId, ...payload});
    } catch (error) {
      if (_disposed) return;
      if (_isRateLimited(error)) _recordFailure(error);
      _errors.add(kioskControlErrorMessage(error, 'Sonos'));
      return;
    }
    if (_disposed) return;
    if (changesAccount) {
      _generation++;
      _clearVolumeHolds();
      _volumeBlocked.clear();
      _emit(
        SonosKioskState(
          configured: _state.configured,
          connected: false,
          message: 'Checking Sonos…',
          link: _state.link,
        ),
      );
      if (_lastRateLimited) _backoff.dispose();
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
    if (_disposed || _backoff.blocked) return;
    if (_busy) {
      _refreshQueued = true;
      return;
    }
    await refresh();
  }

  Future<void> play(String groupId) => _control({'action': 'play', 'groupId': groupId});
  Future<void> pause(String groupId) => _control({'action': 'pause', 'groupId': groupId});
  Future<void> next(String groupId) => _control({'action': 'next', 'groupId': groupId});
  Future<void> previous(String groupId) =>
      _control({'action': 'previous', 'groupId': groupId});
  Future<void> setVolume(String groupId, int volume) {
    if (_disposed) return Future<void>.value();
    final g = _group(groupId);
    if (g != null && (!g.supportsVolume || _volumeBlocked.contains(groupId))) {
      _holds[groupId]?.clear();
      return Future<void>.value();
    }
    final hold = _holds.putIfAbsent(groupId, KioskVolumeHold.new);
    if (!hold.active) _confirmedVolumes[groupId] = g?.volume;
    final value = volume.clamp(0, 100);
    hold.release(value);
    _showVolume(groupId, value);
    _queuedVolumes[groupId] = (volume: value, generation: _generation);
    final existing = _volumeWorkers[groupId];
    if (existing != null) return existing;
    hold.beginRequest();
    final done = Completer<void>();
    _volumeWorkers[groupId] = done.future;
    unawaited(() async {
      try {
        while (_queuedVolumes.containsKey(groupId) && !_disposed) {
          final request = _queuedVolumes.remove(groupId)!;
          if (request.generation != _generation) continue;
          if (_volumeBlocked.contains(groupId)) continue;
          try {
            if (_backoff.blocked && _lastRateLimited) {
              throw _SonosLocalRateLimit();
            }
            await _call('kioskSonosControl', {
              'hubId': hubId,
              'action': 'volume',
              'groupId': groupId,
              'volume': request.volume,
            });
            if (_disposed || request.generation != _generation) continue;
            _confirmedVolumes[groupId] = request.volume;
          } catch (error) {
            if (_disposed || request.generation != _generation) continue;
            if (_isRateLimited(error)) _recordFailure(error);
            final disabled = kioskErrorStatus(error) == 'volume_disallowed';
            if (disabled) _volumeBlocked.add(groupId);
            var volume = _group(groupId)?.volume;
            if (!_queuedVolumes.containsKey(groupId) && !hold.dragging) {
              volume = _confirmedVolumes[groupId];
              hold.value = volume;
            }
            _showVolume(
              groupId,
              volume,
              supportsVolume: disabled ? false : null,
            );
            _errors.add(
              error is _SonosLocalRateLimit
                  ? 'Sonos is receiving too many requests. Please wait a moment.'
                  : kioskControlErrorMessage(error, 'Sonos'),
            );
          }
        }
      } finally {
        hold.endRequest();
        _volumeWorkers.remove(groupId);
        done.complete();
      }
    }());
    return done.future;
  }

  Future<void> playFavorite(String groupId, String favoriteId) => _control({
    'action': 'favorite',
    'groupId': groupId,
    'favoriteId': favoriteId,
  });
  Future<void> unlinkMine() => _control({'action': 'unlink'});
  Future<void> selectAccount(String? uid) =>
      _control({'action': 'selectAccount', 'accountUid': uid});

  Future<String?> startLink() async {
    try {
      final data = await _call('kioskSonosAuthStart', {'hubId': hubId});
      return data is Map ? data['url'] as String? : null;
    } catch (_) {
      return null;
    }
  }

  void dispose() {
    _disposed = true;
    _poll?.cancel();
    _clearVolumeHolds();
    _backoff.dispose();
    _errors.dispose();
    _controller.close();
  }
}

class _SonosLocalRateLimit implements Exception {}
