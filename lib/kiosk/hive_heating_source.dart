import 'dart:async';

import '../screens/dashboard/dashboard_home_overlays.dart';
import 'hive_kiosk_service.dart';

/// Adapts the live per-hub Hive service to the dashboard's heating hook.
class HiveHeatingSource implements DashboardHeatingSource {
  HiveHeatingSource({required String hubId, HiveKioskService? service})
    : _service = service ?? ProxyHiveKioskService.sharedForHub(hubId),
      _ownsService = service == null {
    _sub = _service.changes.listen((_) {
      if (!_controller.isClosed) _controller.add(snapshot);
    });
  }

  final HiveKioskService _service;
  final bool _ownsService;
  final _controller = StreamController<DashboardHeatingSnapshot>.broadcast();
  StreamSubscription<HiveHomeState>? _sub;

  HiveKioskService get service => _service;

  static DashboardHeatingSnapshot convert(HiveHomeState s) =>
      DashboardHeatingSnapshot(
        connected: s.connected,
        currentTemp: s.currentTemp,
        targetTemp: s.targetTemp,
        mode: s.mode.label,
        heatingOn: s.heatingOn,
        boostActive:
            s.mode == HiveHeatingMode.boost ||
            s.boostEndsAt != null ||
            s.hotWaterBoost,
      );

  @override
  DashboardHeatingSnapshot get snapshot => convert(_service.state);

  @override
  Stream<DashboardHeatingSnapshot> get changes => _controller.stream;

  @override
  Future<void> adjustTarget(double delta) => _service.adjustTarget(delta);

  @override
  void dispose() {
    _sub?.cancel();
    _controller.close();
    if (_ownsService) _service.dispose();
  }
}
