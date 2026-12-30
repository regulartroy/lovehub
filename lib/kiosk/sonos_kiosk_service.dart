import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';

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
  });

  final String id;
  final String name;
  final List<String> rooms;
  final bool isPlaying;
  final int? volume;
  final SonosTrack? track;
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
  }) : _call = call ?? _firebaseCall {
    if (autoPoll) {
      _poll = Timer.periodic(const Duration(seconds: 8), (_) => refresh());
    }
    unawaited(refresh());
  }

  final String hubId;
  final Future<dynamic> Function(String name, Map<String, dynamic> data) _call;
  final _controller = StreamController<SonosKioskState>.broadcast();
  Timer? _poll;
  bool _busy = false;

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
    _state = next;
    if (!_controller.isClosed) _controller.add(next);
  }

  Future<void> refresh() async {
    if (_busy) return;
    _busy = true;
    try {
      final data = await _call('kioskSonosState', {'hubId': hubId});
      _emit(SonosKioskState.parse(data));
    } on FirebaseFunctionsException catch (error) {
      final details = error.details;
      final notConfigured =
          (details is Map && details['status'] == 'not_configured') ||
          (error.message ?? '').contains('not configured');
      _emit(
        SonosKioskState(
          configured: !notConfigured,
          connected: false,
          reason: notConfigured ? 'not_configured' : 'error',
          message: notConfigured
              ? 'Sonos is not set up yet.'
              : (error.message ?? 'Sonos did not respond.'),
          link: _state.link,
        ),
      );
    } catch (_) {
      _emit(
        SonosKioskState(
          configured: _state.configured,
          connected: false,
          reason: 'error',
          message: 'Sonos did not respond.',
          link: _state.link,
        ),
      );
    } finally {
      _busy = false;
    }
  }

  Future<void> _control(Map<String, dynamic> payload) async {
    try {
      await _call('kioskSonosControl', {'hubId': hubId, ...payload});
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await refresh();
  }

  Future<void> play(String groupId) => _control({'action': 'play', 'groupId': groupId});
  Future<void> pause(String groupId) => _control({'action': 'pause', 'groupId': groupId});
  Future<void> next(String groupId) => _control({'action': 'next', 'groupId': groupId});
  Future<void> previous(String groupId) =>
      _control({'action': 'previous', 'groupId': groupId});
  Future<void> setVolume(String groupId, int volume) =>
      _control({'action': 'volume', 'groupId': groupId, 'volume': volume.clamp(0, 100)});
  Future<void> playFavorite(String groupId, String favoriteId) =>
      _control({'action': 'favorite', 'groupId': groupId, 'favoriteId': favoriteId});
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
    _poll?.cancel();
    _controller.close();
  }
}
