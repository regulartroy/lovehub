import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';

import 'kiosk_media_state.dart';

/// Heating modes the kiosk offers.
enum HiveHeatingMode {
  schedule('Schedule'),
  manual('Manual'),
  boost('Boost 1h'),
  off('Off');

  const HiveHeatingMode(this.label);
  final String label;

  static HiveHeatingMode fromWire(dynamic raw) {
    final s = (raw ?? '').toString().toLowerCase();
    for (final m in HiveHeatingMode.values) {
      if (m.name == s) return m;
    }
    return HiveHeatingMode.schedule;
  }
}

/// A quick smart-home tile (plug, light, door sensor…).
class HiveDevice {
  const HiveDevice({
    required this.id,
    required this.name,
    required this.kind,
    required this.isOn,
    this.readOnly = false,
    this.detail,
  });

  final String id;
  final String name;

  /// `plug`, `light`, `sensor`.
  final String kind;
  final bool isOn;

  /// Sensors show state but cannot be switched.
  final bool readOnly;
  final String? detail;

  HiveDevice copyWith({bool? isOn, String? detail}) => HiveDevice(
    id: id,
    name: name,
    kind: kind,
    isOn: isOn ?? this.isOn,
    readOnly: readOnly,
    detail: detail ?? this.detail,
  );
}

/// One Hive heating zone (main thermostat or TRV).
class HiveZone {
  const HiveZone({
    required this.id,
    required this.name,
    required this.currentTemp,
    required this.targetTemp,
    required this.mode,
    required this.heatingOn,
    this.boostEndsAt,
    this.boostMinutesRemaining,
    this.online = true,
  });

  final String id;
  final String name;
  final double currentTemp;
  final double targetTemp;
  final HiveHeatingMode mode;
  final bool heatingOn;
  final DateTime? boostEndsAt;
  final int? boostMinutesRemaining;
  final bool online;

  HiveZone copyWith({
    double? currentTemp,
    double? targetTemp,
    HiveHeatingMode? mode,
    bool? heatingOn,
    DateTime? boostEndsAt,
    int? boostMinutesRemaining,
    bool clearBoostEnd = false,
    bool? online,
  }) => HiveZone(
    id: id,
    name: name,
    currentTemp: currentTemp ?? this.currentTemp,
    targetTemp: targetTemp ?? this.targetTemp,
    mode: mode ?? this.mode,
    heatingOn: heatingOn ?? this.heatingOn,
    boostEndsAt: clearBoostEnd ? null : (boostEndsAt ?? this.boostEndsAt),
    boostMinutesRemaining: clearBoostEnd
        ? null
        : (boostMinutesRemaining ?? this.boostMinutesRemaining),
    online: online ?? this.online,
  );

  static HiveZone? fromMap(dynamic raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    if (id is! String || id.isEmpty) return null;
    final boostEndsRaw = raw['boostEndsAt'];
    return HiveZone(
      id: id,
      name: (raw['name'] as String?) ?? 'Heating',
      currentTemp: (raw['currentTemp'] as num?)?.toDouble() ?? 0,
      targetTemp: (raw['targetTemp'] as num?)?.toDouble() ?? 20,
      mode: HiveHeatingMode.fromWire(raw['mode']),
      heatingOn: raw['heatingOn'] == true,
      boostEndsAt: boostEndsRaw is String
          ? DateTime.tryParse(boostEndsRaw)
          : null,
      boostMinutesRemaining: (raw['boostMinutesRemaining'] as num?)?.toInt(),
      online: raw['online'] != false,
    );
  }
}

class HiveLinkInfo {
  const HiveLinkInfo({
    this.linked = false,
    this.email,
    this.linkId,
    this.linkedAt,
  });

  final bool linked;
  final String? email;
  final String? linkId;
  final String? linkedAt;

  static HiveLinkInfo? fromMap(dynamic raw) {
    if (raw is! Map) return null;
    return HiveLinkInfo(
      linked: raw['linked'] == true,
      email: raw['email'] as String?,
      linkId: raw['linkId'] as String?,
      linkedAt: raw['linkedAt'] as String?,
    );
  }
}

/// Result of starting a Hive link flow.
class HiveLinkResult {
  const HiveLinkResult({
    required this.linked,
    this.challenge,
    this.session,
    this.destination,
    this.link,
  });

  final bool linked;

  /// `SMS_MFA` when Hive requires a text verification code.
  final String? challenge;
  final String? session;
  final String? destination;
  final HiveLinkInfo? link;

  bool get needsSmsCode => !linked && challenge == 'SMS_MFA' && session != null;

  static HiveLinkResult parse(dynamic raw) {
    if (raw is! Map) return const HiveLinkResult(linked: false);
    return HiveLinkResult(
      linked: raw['status'] == 'linked',
      challenge: raw['challenge'] as String?,
      session: raw['session'] as String?,
      destination: raw['destination'] as String?,
      link: HiveLinkInfo.fromMap(raw['link']),
    );
  }
}

class HiveHomeState {
  const HiveHomeState({
    required this.connected,
    required this.currentTemp,
    required this.targetTemp,
    required this.mode,
    required this.heatingOn,
    required this.hotWaterOn,
    required this.hotWaterBoost,
    required this.devices,
    this.boostEndsAt,
    this.boostMinutesRemaining,
    this.hotWaterBoostMinutes,
    this.hasHotWater = true,
    this.online = true,
    this.reason,
    this.message,
    this.zones = const [],
    this.selectedZoneId,
    this.link,
  });

  /// False while the Hive account is not linked or expired.
  final bool connected;
  final double currentTemp;
  final double targetTemp;
  final HiveHeatingMode mode;

  /// Whether the boiler is currently calling for heat.
  final bool heatingOn;
  final bool hotWaterOn;
  final bool hotWaterBoost;
  final List<HiveDevice> devices;
  final DateTime? boostEndsAt;
  final int? boostMinutesRemaining;
  final int? hotWaterBoostMinutes;
  final bool hasHotWater;
  final bool online;

  /// `not_linked`, `auth_expired`, `error`, or null.
  final String? reason;
  final String? message;
  final List<HiveZone> zones;
  final String? selectedZoneId;
  final HiveLinkInfo? link;

  static const double minTarget = 5;
  static const double maxTarget = 32;

  HiveZone? get activeZone {
    if (zones.isEmpty) return null;
    if (selectedZoneId != null) {
      for (final z in zones) {
        if (z.id == selectedZoneId) return z;
      }
    }
    return zones.first;
  }

  HiveHomeState copyWith({
    bool? connected,
    double? currentTemp,
    double? targetTemp,
    HiveHeatingMode? mode,
    bool? heatingOn,
    bool? hotWaterOn,
    bool? hotWaterBoost,
    List<HiveDevice>? devices,
    DateTime? boostEndsAt,
    int? boostMinutesRemaining,
    int? hotWaterBoostMinutes,
    bool? hasHotWater,
    bool? online,
    String? reason,
    String? message,
    List<HiveZone>? zones,
    String? selectedZoneId,
    HiveLinkInfo? link,
    bool clearBoostEnd = false,
    bool clearReason = false,
    bool clearMessage = false,
  }) => HiveHomeState(
    connected: connected ?? this.connected,
    currentTemp: currentTemp ?? this.currentTemp,
    targetTemp: targetTemp ?? this.targetTemp,
    mode: mode ?? this.mode,
    heatingOn: heatingOn ?? this.heatingOn,
    hotWaterOn: hotWaterOn ?? this.hotWaterOn,
    hotWaterBoost: hotWaterBoost ?? this.hotWaterBoost,
    devices: devices ?? this.devices,
    boostEndsAt: clearBoostEnd ? null : (boostEndsAt ?? this.boostEndsAt),
    boostMinutesRemaining: clearBoostEnd
        ? null
        : (boostMinutesRemaining ?? this.boostMinutesRemaining),
    hotWaterBoostMinutes: hotWaterBoostMinutes ?? this.hotWaterBoostMinutes,
    hasHotWater: hasHotWater ?? this.hasHotWater,
    online: online ?? this.online,
    reason: clearReason ? null : (reason ?? this.reason),
    message: clearMessage ? null : (message ?? this.message),
    zones: zones ?? this.zones,
    selectedZoneId: selectedZoneId ?? this.selectedZoneId,
    link: link ?? this.link,
  );

  static HiveHomeState parse(dynamic raw, {String? preferredZoneId}) {
    if (raw is! Map) {
      return const HiveHomeState(
        connected: false,
        currentTemp: 0,
        targetTemp: 20,
        mode: HiveHeatingMode.off,
        heatingOn: false,
        hotWaterOn: false,
        hotWaterBoost: false,
        devices: [],
        hasHotWater: false,
        reason: 'error',
        message: 'Unexpected response from Hive.',
      );
    }
    final zones = <HiveZone>[];
    if (raw['zones'] is List) {
      for (final item in raw['zones'] as List) {
        final z = HiveZone.fromMap(item);
        if (z != null) zones.add(z);
      }
    }
    HiveZone? active;
    if (zones.isNotEmpty) {
      active = zones.first;
      if (preferredZoneId != null) {
        for (final z in zones) {
          if (z.id == preferredZoneId) {
            active = z;
            break;
          }
        }
      }
    }
    final boostEndsRaw = raw['boostEndsAt'];
    return HiveHomeState(
      connected: raw['connected'] == true,
      currentTemp:
          active?.currentTemp ?? (raw['currentTemp'] as num?)?.toDouble() ?? 0,
      targetTemp:
          active?.targetTemp ?? (raw['targetTemp'] as num?)?.toDouble() ?? 20,
      mode: active?.mode ?? HiveHeatingMode.fromWire(raw['mode']),
      heatingOn: active?.heatingOn ?? (raw['heatingOn'] == true),
      boostEndsAt:
          active?.boostEndsAt ??
          (boostEndsRaw is String ? DateTime.tryParse(boostEndsRaw) : null),
      boostMinutesRemaining:
          active?.boostMinutesRemaining ??
          (raw['boostMinutesRemaining'] as num?)?.toInt(),
      online: active?.online ?? (raw['online'] != false),
      hasHotWater: raw['hasHotWater'] == true,
      hotWaterOn: raw['hotWaterOn'] == true,
      hotWaterBoost: raw['hotWaterBoost'] == true,
      hotWaterBoostMinutes: (raw['hotWaterBoostMinutes'] as num?)?.toInt(),
      devices: const [],
      reason: raw['reason'] as String?,
      message: raw['message'] as String?,
      zones: zones,
      selectedZoneId: active?.id,
      link: HiveLinkInfo.fromMap(raw['link']),
    );
  }
}

/// Rounds to the nearest half degree and clamps to Hive's 5–32 °C range.
double normalizeHiveTarget(double value) {
  final rounded = (value * 2).round() / 2;
  return rounded.clamp(HiveHomeState.minTarget, HiveHomeState.maxTarget);
}

/// Hive heating and home control for the kiosk.
abstract class HiveKioskService {
  bool get isDemo;

  HiveHomeState get state;

  Stream<HiveHomeState> get changes;

  Stream<String> get controlErrors;

  Future<void> refresh({bool force = false});
  Future<void> setTargetTemp(double celsius);
  Future<void> adjustTarget(double delta);
  Future<void> setMode(HiveHeatingMode mode);
  Future<void> boostHeating(int minutes, {double? targetTemp});
  Future<void> cancelBoost();
  Future<void> setHotWater({bool? on, bool? boost, int? minutes});
  Future<void> setDevice(String deviceId, bool on);
  void selectZone(String zoneId);

  Future<HiveLinkResult> linkStart(String email, String password);
  Future<HiveLinkResult> linkVerify(String session, String code);
  Future<void> unlink();

  void dispose();
}

/// Live Hive service backed by LoveHub's `kioskHive*` Cloud Functions.
///
/// - Debounces rapid `+` / `-` target taps so only one request fires.
/// - Preserves the last good state across transient network/API errors.
class ProxyHiveKioskService implements HiveKioskService {
  ProxyHiveKioskService({
    required this.hubId,
    Future<dynamic> Function(String name, Map<String, dynamic> data)? call,
    bool autoPoll = true,
    Duration pollInterval = const Duration(seconds: 10),
    Duration targetDebounce = const Duration(milliseconds: 550),
    Duration postControlRefreshDelay = const Duration(seconds: 5),
  }) : _call = call ?? _firebaseCall,
       _autoPoll = autoPoll,
       _pollInterval = pollInterval,
       _postControlRefreshDelay = postControlRefreshDelay,
       _targetDebounce = targetDebounce {
    if (autoPoll) {
      unawaited(refresh());
      _schedulePoll();
    }
  }

  static final Map<String, ProxyHiveKioskService> _shared = {};

  /// One live poller per hub per client, shared by the dashboard and kiosk.
  static ProxyHiveKioskService sharedForHub(String hubId) {
    final existing = _shared[hubId];
    if (existing != null && !existing._disposed) {
      existing._refs++;
      return existing;
    }
    final svc = ProxyHiveKioskService(hubId: hubId);
    svc._sharedHub = true;
    svc._refs = 1;
    _shared[hubId] = svc;
    return svc;
  }

  final String hubId;
  final Future<dynamic> Function(String name, Map<String, dynamic> data) _call;
  final bool _autoPoll;
  final Duration _targetDebounce;
  final Duration _pollInterval;
  final Duration _postControlRefreshDelay;
  bool _sharedHub = false;
  int _refs = 1;
  Timer? _postControlRefresh;

  final _controller = StreamController<HiveHomeState>.broadcast();
  final _errors = KioskControlErrors();
  final _backoff = KioskPollBackoff();

  Timer? _poll;
  Timer? _targetTimer;
  bool _busy = false;
  bool _disposed = false;
  String? _selectedZoneId;
  double? _pendingTarget;
  String? _pendingZoneId;

  HiveHomeState _state = const HiveHomeState(
    connected: false,
    currentTemp: 0,
    targetTemp: 20,
    mode: HiveHeatingMode.schedule,
    heatingOn: false,
    hotWaterOn: false,
    hotWaterBoost: false,
    devices: [],
    hasHotWater: false,
    message: 'Checking Hive…',
  );

  @override
  bool get isDemo => false;

  @override
  HiveHomeState get state => _state;

  @override
  Stream<HiveHomeState> get changes => _controller.stream;

  @override
  Stream<String> get controlErrors => _errors.stream;

  static Future<dynamic> _firebaseCall(
    String name,
    Map<String, dynamic> data,
  ) async {
    final functions = FirebaseFunctions.instanceFor(region: 'europe-west2');
    final result = await functions
        .httpsCallable(
          name,
          options: HttpsCallableOptions(timeout: const Duration(seconds: 30)),
        )
        .call<dynamic>(data);
    return result.data;
  }

  void _emit(HiveHomeState next) {
    if (_disposed) return;
    _state = next;
    if (!_controller.isClosed) _controller.add(next);
  }

  String _friendlyError(Object err, String fallback) {
    if (err is FirebaseFunctionsException) {
      final msg = err.message?.trim();
      if (msg != null && msg.isNotEmpty) return msg;
    }
    return fallback;
  }

  void _schedulePoll() {
    _poll?.cancel();
    if (!_autoPoll || _disposed) return;
    _poll = Timer(_pollInterval, () async {
      if (!_backoff.blocked) await refresh();
      _schedulePoll();
    });
  }

  /// At most one forced refresh shortly after a LoveHub control action.
  void _schedulePostControlRefresh() {
    if (_disposed) return;
    _postControlRefresh?.cancel();
    _postControlRefresh = Timer(_postControlRefreshDelay, () {
      _postControlRefresh = null;
      if (_disposed || _backoff.blocked) return;
      unawaited(refresh(force: true));
    });
  }

  HiveHomeState _mapActiveZone(
    HiveHomeState base,
    HiveZone Function(HiveZone z) update,
  ) {
    final activeId = base.selectedZoneId;
    final zones = [
      for (final z in base.zones)
        if (activeId == null || z.id == activeId) update(z) else z,
    ];
    final active = zones.isEmpty
        ? null
        : zones.firstWhere(
            (z) => activeId == null || z.id == activeId,
            orElse: () => zones.first,
          );
    if (active == null) return base;
    return base.copyWith(
      zones: zones,
      currentTemp: active.currentTemp,
      targetTemp: active.targetTemp,
      mode: active.mode,
      heatingOn: active.heatingOn,
      boostEndsAt: active.boostEndsAt,
      boostMinutesRemaining: active.boostMinutesRemaining,
      clearBoostEnd: active.boostEndsAt == null,
    );
  }

  @override
  Future<void> refresh({bool force = false}) async {
    if (_disposed || _busy) return;
    if (!force && _backoff.blocked) return;
    _busy = true;
    try {
      final raw = await _call('kioskHiveState', {
        'hubId': hubId,
        if (force) 'forceRefresh': true,
      });
      if (_disposed) return;
      _backoff.succeed();
      var next = HiveHomeState.parse(raw, preferredZoneId: _selectedZoneId);
      _selectedZoneId = next.selectedZoneId;
      // Preserve an in-flight debounced target while the user is still tapping.
      if (_pendingTarget != null &&
          next.connected &&
          (_pendingZoneId == null || _pendingZoneId == next.selectedZoneId)) {
        next = _applyLocalTarget(next, _pendingTarget!);
      }
      _emit(next);
    } catch (err) {
      if (_disposed) return;
      final status = kioskErrorStatus(err);
      if (status == 'auth_expired') {
        _emit(
          _state.copyWith(
            connected: false,
            reason: 'auth_expired',
            message: 'Hive session expired. Link Hive again.',
          ),
        );
      } else {
        _backoff.fail(
          err,
          base: const Duration(seconds: 15),
          onReady: _autoPoll && !_disposed ? () => unawaited(refresh()) : null,
        );
        // Keep the last good connected state across transient errors.
        if (!_state.connected && _state.reason == null) {
          _emit(
            _state.copyWith(
              reason: 'error',
              message: _friendlyError(err, 'Could not reach Hive right now.'),
            ),
          );
        }
      }
    } finally {
      _busy = false;
    }
  }

  HiveHomeState _applyLocalTarget(HiveHomeState base, double target) {
    final activeId = base.selectedZoneId;
    final updatedZones = [
      for (final z in base.zones)
        if (activeId == null || z.id == activeId)
          z.copyWith(targetTemp: target)
        else
          z,
    ];
    return base.copyWith(targetTemp: target, zones: updatedZones);
  }

  @override
  Future<void> adjustTarget(double delta) =>
      setTargetTemp((_pendingTarget ?? _state.targetTemp) + delta);

  @override
  Future<void> setTargetTemp(double celsius) async {
    if (_disposed || !_state.connected) return;
    final target = normalizeHiveTarget(celsius);
    _pendingTarget = target;
    _pendingZoneId = _state.selectedZoneId;
    _emit(_applyLocalTarget(_state, target));

    _targetTimer?.cancel();
    _targetTimer = Timer(_targetDebounce, () {
      final toSend = _pendingTarget;
      final zoneId = _pendingZoneId;
      _pendingTarget = null;
      _pendingZoneId = null;
      if (toSend != null) {
        unawaited(
          _sendControl({
            'action': 'setTarget',
            'targetTemp': toSend,
            if (zoneId != null) 'zoneId': zoneId,
          }, fallbackError: 'Could not update target temperature.'),
        );
      }
    });
  }

  @override
  Future<void> setMode(HiveHeatingMode mode) async {
    if (_disposed || !_state.connected) return;
    _targetTimer?.cancel();
    _pendingTarget = null;
    final zoneId = _state.selectedZoneId;
    _emit(
      _mapActiveZone(
        _state.copyWith(
          mode: mode,
          clearBoostEnd: mode != HiveHeatingMode.boost,
        ),
        (z) => z.copyWith(
          mode: mode,
          clearBoostEnd: mode != HiveHeatingMode.boost,
        ),
      ),
    );
    await _sendControl({
      'action': 'setMode',
      'mode': mode.name,
      if (zoneId != null) 'zoneId': zoneId,
    }, fallbackError: 'Could not change heating mode.');
  }

  @override
  Future<void> boostHeating(int minutes, {double? targetTemp}) async {
    if (_disposed || !_state.connected) return;
    _targetTimer?.cancel();
    _pendingTarget = null;
    final zoneId = _state.selectedZoneId;
    final boosted =
        targetTemp ?? (_state.targetTemp < 22 ? 22.0 : _state.targetTemp);
    _emit(
      _mapActiveZone(
        _state.copyWith(
          mode: HiveHeatingMode.boost,
          targetTemp: normalizeHiveTarget(boosted),
          heatingOn: true,
          boostMinutesRemaining: minutes,
        ),
        (z) => z.copyWith(
          mode: HiveHeatingMode.boost,
          targetTemp: normalizeHiveTarget(boosted),
          heatingOn: true,
          boostMinutesRemaining: minutes,
        ),
      ),
    );
    await _sendControl({
      'action': 'boostHeating',
      'minutes': minutes,
      if (targetTemp != null) 'targetTemp': normalizeHiveTarget(targetTemp),
      if (zoneId != null) 'zoneId': zoneId,
    }, fallbackError: 'Could not start heating boost.');
  }

  @override
  Future<void> cancelBoost() async {
    if (_disposed || !_state.connected) return;
    _emit(
      _mapActiveZone(
        _state.copyWith(mode: HiveHeatingMode.schedule, clearBoostEnd: true),
        (z) => z.copyWith(mode: HiveHeatingMode.schedule, clearBoostEnd: true),
      ),
    );
    final zoneId = _state.selectedZoneId;
    await _sendControl({
      'action': 'cancelBoost',
      if (zoneId != null) 'zoneId': zoneId,
    }, fallbackError: 'Could not cancel heating boost.');
  }

  @override
  Future<void> setHotWater({bool? on, bool? boost, int? minutes}) async {
    if (_disposed || !_state.connected) return;
    _emit(
      _state.copyWith(
        hotWaterOn: boost == true ? true : (on ?? _state.hotWaterOn),
        hotWaterBoost: boost ?? _state.hotWaterBoost,
        hotWaterBoostMinutes: boost == true ? (minutes ?? 60) : null,
      ),
    );
    await _sendControl({
      'action': 'setHotWater',
      if (on != null) 'on': on,
      if (boost != null) 'boost': boost,
      if (minutes != null) 'minutes': minutes,
    }, fallbackError: 'Could not update hot water.');
  }

  @override
  Future<void> setDevice(String deviceId, bool on) async {
    if (_disposed || !_state.connected) return;
    await _sendControl({
      'action': 'setDevice',
      'deviceId': deviceId,
      'on': on,
    }, fallbackError: 'Could not switch Hive device.');
  }

  @override
  void selectZone(String zoneId) {
    if (_disposed) return;
    _selectedZoneId = zoneId;
    for (final z in _state.zones) {
      if (z.id == zoneId) {
        _emit(
          _state.copyWith(
            selectedZoneId: z.id,
            currentTemp: z.currentTemp,
            targetTemp: z.targetTemp,
            mode: z.mode,
            heatingOn: z.heatingOn,
            boostEndsAt: z.boostEndsAt,
            boostMinutesRemaining: z.boostMinutesRemaining,
            clearBoostEnd: z.boostEndsAt == null,
            online: z.online,
          ),
        );
        return;
      }
    }
  }

  Future<void> _sendControl(
    Map<String, dynamic> payload, {
    required String fallbackError,
  }) async {
    try {
      final raw = await _call('kioskHiveControl', {'hubId': hubId, ...payload});
      if (_disposed) return;
      _backoff.succeed();
      _schedulePostControlRefresh();
      if (raw is Map && raw['state'] is Map) {
        final next = HiveHomeState.parse(
          raw['state'],
          preferredZoneId: _selectedZoneId,
        );
        _selectedZoneId = next.selectedZoneId;
        _emit(next);
      } else {
        await refresh(force: true);
      }
    } catch (err) {
      if (_disposed) return;
      if (kioskErrorStatus(err) == 'auth_expired') {
        _emit(
          _state.copyWith(
            connected: false,
            reason: 'auth_expired',
            message: 'Hive session expired. Link Hive again.',
          ),
        );
      } else {
        _errors.add(_friendlyError(err, fallbackError));
        unawaited(refresh(force: true));
      }
    }
  }

  @override
  Future<HiveLinkResult> linkStart(String email, String password) async {
    final raw = await _call('kioskHiveLinkStart', {
      'hubId': hubId,
      'email': email.trim(),
      'password': password,
    });
    final res = HiveLinkResult.parse(raw);
    if (res.linked) {
      _backoff.succeed();
      await refresh(force: true);
    }
    return res;
  }

  @override
  Future<HiveLinkResult> linkVerify(String session, String code) async {
    final raw = await _call('kioskHiveLinkVerify', {
      'hubId': hubId,
      'session': session,
      'code': code.trim(),
    });
    final res = HiveLinkResult.parse(raw);
    if (res.linked) {
      _backoff.succeed();
      await refresh(force: true);
    }
    return res;
  }

  @override
  Future<void> unlink() async {
    _targetTimer?.cancel();
    _pendingTarget = null;
    await _call('kioskHiveUnlink', {'hubId': hubId});
    if (_disposed) return;
    _emit(
      const HiveHomeState(
        connected: false,
        currentTemp: 0,
        targetTemp: 20,
        mode: HiveHeatingMode.off,
        heatingOn: false,
        hotWaterOn: false,
        hotWaterBoost: false,
        devices: [],
        hasHotWater: false,
        reason: 'not_linked',
        message: 'Link your Hive account to control heating from the kiosk.',
      ),
    );
  }

  @override
  void dispose() {
    if (_sharedHub) {
      _refs--;
      if (_refs > 0) return;
      _shared.remove(hubId);
    }
    _disposed = true;
    _poll?.cancel();
    _postControlRefresh?.cancel();
    _targetTimer?.cancel();
    _backoff.dispose();
    _errors.dispose();
    _controller.close();
  }
}

/// Interactive preview used in tests: every control works, nothing leaves the device.
class DemoHiveKioskService implements HiveKioskService {
  DemoHiveKioskService({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final _controller = StreamController<HiveHomeState>.broadcast();
  final _errors = StreamController<String>.broadcast();

  HiveHomeState _state = const HiveHomeState(
    connected: true,
    currentTemp: 19.5,
    targetTemp: 20.5,
    mode: HiveHeatingMode.schedule,
    heatingOn: true,
    hotWaterOn: true,
    hotWaterBoost: false,
    devices: [
      HiveDevice(
        id: 'demo-lamp',
        name: 'Living room lamp',
        kind: 'light',
        isOn: true,
      ),
      HiveDevice(
        id: 'demo-plug',
        name: 'Kitchen plug',
        kind: 'plug',
        isOn: false,
      ),
      HiveDevice(
        id: 'demo-porch',
        name: 'Porch light',
        kind: 'light',
        isOn: false,
      ),
      HiveDevice(
        id: 'demo-door',
        name: 'Front door',
        kind: 'sensor',
        isOn: false,
        readOnly: true,
        detail: 'Closed',
      ),
    ],
  );

  @override
  bool get isDemo => true;

  @override
  HiveHomeState get state => _state;

  @override
  Stream<HiveHomeState> get changes => _controller.stream;

  @override
  Stream<String> get controlErrors => _errors.stream;

  void _emit(HiveHomeState next) {
    _state = _withHeating(next);
    if (!_controller.isClosed) _controller.add(_state);
  }

  /// Demo thermostat: heating calls when the target is above the room.
  HiveHomeState _withHeating(HiveHomeState s) {
    final on = s.mode != HiveHeatingMode.off && s.targetTemp > s.currentTemp;
    return s.copyWith(heatingOn: on);
  }

  @override
  Future<void> refresh({bool force = false}) async {}

  @override
  Future<void> setTargetTemp(double celsius) async {
    final target = normalizeHiveTarget(celsius);
    final mode = _state.mode == HiveHeatingMode.boost
        ? HiveHeatingMode.boost
        : HiveHeatingMode.manual;
    _emit(_state.copyWith(targetTemp: target, mode: mode));
  }

  @override
  Future<void> adjustTarget(double delta) =>
      setTargetTemp(_state.targetTemp + delta);

  @override
  Future<void> setMode(HiveHeatingMode mode) async {
    switch (mode) {
      case HiveHeatingMode.boost:
        final boosted = _state.targetTemp < 22 ? 22.0 : _state.targetTemp;
        _emit(
          _state.copyWith(
            mode: mode,
            targetTemp: boosted,
            boostEndsAt: _clock().add(const Duration(hours: 1)),
            boostMinutesRemaining: 60,
          ),
        );
      case HiveHeatingMode.off:
        _emit(_state.copyWith(mode: mode, targetTemp: 5, clearBoostEnd: true));
      case HiveHeatingMode.schedule:
      case HiveHeatingMode.manual:
        final target =
            _state.mode == HiveHeatingMode.off && _state.targetTemp <= 5
            ? 20.5
            : _state.targetTemp;
        _emit(
          _state.copyWith(mode: mode, targetTemp: target, clearBoostEnd: true),
        );
    }
  }

  @override
  Future<void> boostHeating(int minutes, {double? targetTemp}) async {
    final boosted =
        targetTemp ?? (_state.targetTemp < 22 ? 22.0 : _state.targetTemp);
    _emit(
      _state.copyWith(
        mode: HiveHeatingMode.boost,
        targetTemp: normalizeHiveTarget(boosted),
        boostEndsAt: _clock().add(Duration(minutes: minutes)),
        boostMinutesRemaining: minutes,
      ),
    );
  }

  @override
  Future<void> cancelBoost() => setMode(HiveHeatingMode.schedule);

  @override
  Future<void> setHotWater({bool? on, bool? boost, int? minutes}) async {
    _emit(
      _state.copyWith(
        hotWaterOn: boost == true ? true : (on ?? _state.hotWaterOn),
        hotWaterBoost: boost ?? _state.hotWaterBoost,
        hotWaterBoostMinutes: boost == true ? minutes : null,
      ),
    );
  }

  @override
  Future<void> setDevice(String deviceId, bool on) async {
    _emit(
      _state.copyWith(
        devices: [
          for (final d in _state.devices)
            if (d.id == deviceId && !d.readOnly) d.copyWith(isOn: on) else d,
        ],
      ),
    );
  }

  @override
  void selectZone(String zoneId) {}

  @override
  Future<HiveLinkResult> linkStart(String email, String password) async =>
      const HiveLinkResult(linked: true);

  @override
  Future<HiveLinkResult> linkVerify(String session, String code) async =>
      const HiveLinkResult(linked: true);

  @override
  Future<void> unlink() async {}

  @override
  void dispose() {
    _controller.close();
    _errors.close();
  }
}
