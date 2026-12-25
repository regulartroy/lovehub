import 'dart:async';

/// Heating modes the kiosk offers.
enum HiveHeatingMode {
  schedule('Schedule'),
  manual('Manual'),
  boost('Boost 1h'),
  off('Off');

  const HiveHeatingMode(this.label);
  final String label;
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
  });

  /// False while the Hive account is not linked through the proxy.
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

  static const double minTarget = 5;
  static const double maxTarget = 32;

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
    bool clearBoostEnd = false,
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
  );
}

/// Rounds to the nearest half degree and clamps to Hive's 5–32 °C range.
double normalizeHiveTarget(double value) {
  final rounded = (value * 2).round() / 2;
  return rounded.clamp(HiveHomeState.minTarget, HiveHomeState.maxTarget);
}

/// Hive heating and home control for the kiosk.
///
/// The live implementation talks to the LoveHub backend proxy
/// (`kioskHive*` Cloud Functions), which holds the Hive session. Until that
/// proxy is deployed and Hive is linked, the kiosk uses
/// [DemoHiveKioskService].
abstract class HiveKioskService {
  bool get isDemo;

  HiveHomeState get state;

  Stream<HiveHomeState> get changes;

  Future<void> refresh();
  Future<void> setTargetTemp(double celsius);
  Future<void> adjustTarget(double delta);
  Future<void> setMode(HiveHeatingMode mode);
  Future<void> setHotWater({bool? on, bool? boost});
  Future<void> setDevice(String deviceId, bool on);

  void dispose();
}

/// Interactive preview: every control works, nothing leaves the device.
class DemoHiveKioskService implements HiveKioskService {
  DemoHiveKioskService({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final _controller = StreamController<HiveHomeState>.broadcast();

  HiveHomeState _state = const HiveHomeState(
    connected: false,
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
  Future<void> refresh() async {}

  @override
  Future<void> setTargetTemp(double celsius) async {
    final target = normalizeHiveTarget(celsius);
    // Changing the target by hand moves Hive out of schedule into manual,
    // except while a boost is running.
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
          ),
        );
      case HiveHeatingMode.off:
        _emit(
          _state.copyWith(mode: mode, targetTemp: 5, clearBoostEnd: true),
        );
      case HiveHeatingMode.schedule:
      case HiveHeatingMode.manual:
        final target = _state.mode == HiveHeatingMode.off && _state.targetTemp <= 5
            ? 20.5
            : _state.targetTemp;
        _emit(
          _state.copyWith(mode: mode, targetTemp: target, clearBoostEnd: true),
        );
    }
  }

  @override
  Future<void> setHotWater({bool? on, bool? boost}) async {
    _emit(
      _state.copyWith(
        hotWaterOn: boost == true ? true : (on ?? _state.hotWaterOn),
        hotWaterBoost: boost ?? _state.hotWaterBoost,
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
  void dispose() => _controller.close();
}
