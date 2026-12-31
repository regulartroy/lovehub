import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lovehub/kiosk/hive_kiosk_service.dart';
import 'package:lovehub/kiosk/hive_panel.dart';
import 'package:lovehub/kiosk/thermostat_dial.dart';

Future<void> _loadFonts() async {
  Future<void> load(String family, List<String> paths) async {
    final loader = FontLoader(family);
    for (final path in paths) {
      final bytes = File(path).readAsBytesSync();
      loader.addFont(
        Future.value(ByteData.view(Uint8List.fromList(bytes).buffer)),
      );
    }
    await loader.load();
  }

  const dir = '/home/box/flutter/bin/cache/artifacts/material_fonts';
  await load('Roboto', [
    '$dir/Roboto-Regular.ttf',
    '$dir/Roboto-Light.ttf',
    '$dir/Roboto-Medium.ttf',
    '$dir/Roboto-Bold.ttf',
  ]);
  await load('MaterialIcons', ['$dir/MaterialIcons-Regular.otf']);
}

void main() {
  setUpAll(_loadFonts);

  test('value-to-angle mapping spans a 270 degree gauge', () {
    expect(ThermostatDialGeometry.fractionForTemp(5), 0);
    expect(ThermostatDialGeometry.fractionForTemp(32), 1);
    expect(ThermostatDialGeometry.fractionForTemp(18.5), closeTo(0.5, 1e-9));
    expect(ThermostatDialGeometry.fractionForTemp(0), 0);
    expect(ThermostatDialGeometry.fractionForTemp(40), 1);
    expect(
      ThermostatDialGeometry.angleForTemp(5),
      closeTo(math.pi * 0.75, 1e-9),
    );
    expect(
      ThermostatDialGeometry.angleForTemp(32),
      closeTo(math.pi * 0.75 + math.pi * 1.5, 1e-9),
    );
    expect(
      ThermostatDialGeometry.angleForTemp(18.5) -
          ThermostatDialGeometry.angleForTemp(5),
      closeTo(math.pi * 0.75, 1e-9),
    );
  });

  test('point-to-temperature inverts the angle mapping and snaps to 0.5', () {
    const center = Offset(200, 200);
    for (final temp in [5.0, 10.0, 18.5, 21.0, 27.5, 32.0]) {
      final p = ThermostatDialGeometry.pointForTemp(center, 150, temp);
      expect(ThermostatDialGeometry.tempForPoint(p, center), temp);
    }
    // Bottom gap snaps to the nearer end.
    expect(
      ThermostatDialGeometry.tempForPoint(const Offset(200, 390), center),
      anyOf(5.0, 32.0),
    );
    final lowGap = ThermostatDialGeometry.pointForTemp(center, 150, 5);
    final below = Offset(lowGap.dx - 8, lowGap.dy + 30);
    expect(ThermostatDialGeometry.tempForPoint(below, center), 5.0);
  });

  testWidgets('dragging the target knob sends the new target on release', (
    tester,
  ) async {
    double? sent;
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          backgroundColor: Colors.black,
          body: Center(
            child: SizedBox(
              width: 360,
              height: 360,
              child: ThermostatDial(
                currentTemp: 19.5,
                targetTemp: 20,
                heating: true,
                status: const Text('Heating'),
                onTargetChanged: (t) {
                  sent = t;
                  calls++;
                },
              ),
            ),
          ),
        ),
      ),
    );
    final dial = find.byKey(const Key('thermostat-dial'));
    final rect = tester.getRect(dial);
    final center = rect.center;
    final radius = ThermostatDialGeometry.radiusFor(rect.width);
    final start = ThermostatDialGeometry.pointForTemp(center, radius, 20);
    final end = ThermostatDialGeometry.pointForTemp(center, radius, 23);
    final gesture = await tester.startGesture(start);
    await gesture.moveTo(Offset.lerp(start, end, 0.5)!);
    await tester.pump();
    expect(calls, 0, reason: 'nothing is sent while dragging');
    await gesture.moveTo(end);
    await tester.pump();
    expect(calls, 0);
    await gesture.up();
    await tester.pump();
    expect(calls, 1);
    expect(sent, 23.0);
  });

  testWidgets('landscape dial and controls are centred and remain tappable', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    for (final size in const [
      Size(1280, 800),
      Size(1366, 768),
      Size(1920, 1080),
      Size(800, 450),
      Size(680, 300),
    ]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      final hive = DemoHiveKioskService();
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(fontFamily: 'Roboto', useMaterial3: true),
          home: Scaffold(
            body: HiveThermostatControls(service: hive, state: hive.state),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      final dial = tester.getRect(find.byKey(const Key('thermostat-dial')));
      final minus = tester.getRect(find.byKey(const Key('kiosk-hive-minus')));
      final plus = tester.getRect(find.byKey(const Key('kiosk-hive-plus')));
      final inset =
          ThermostatDialGeometry.insetFor(dial.width) -
          ThermostatDialGeometry.strokeFor(dial.width) / 2;
      final left = dial.left + inset;
      final right = size.width - plus.right;
      expect(left, closeTo(right, 1), reason: '$size');
      expect(left, greaterThanOrEqualTo(12), reason: '$size');
      expect(minus.left, greaterThan(dial.right - inset), reason: '$size');
      expect(dial.top, greaterThanOrEqualTo(0), reason: '$size');
      expect(dial.bottom, lessThanOrEqualTo(size.height), reason: '$size');
      final before = hive.state.targetTemp;
      await tester.tap(find.byKey(const Key('kiosk-hive-plus')));
      await tester.pump();
      expect(hive.state.targetTemp, before + 0.5);
      await tester.pumpWidget(const SizedBox());
      hive.dispose();
    }
  });

  testWidgets('renders fake thermostat screenshots', (tester) async {
    Future<void> shot(String name, Size size, {required bool panel}) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      final hive = DemoHiveKioskService();
      final key = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: 'Roboto', useMaterial3: true),
          home: RepaintBoundary(
            key: key,
            child: Scaffold(
              backgroundColor: const Color(0xFF07070C),
              body: panel
                  ? Padding(
                      padding: const EdgeInsets.all(12),
                      child: HivePanel(service: hive),
                    )
                  : HiveThermostatControls(service: hive, state: hive.state),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      final boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 1);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        File(
          '/workspace/lovehub-shots/$name.png',
        ).writeAsBytesSync(bytes!.buffer.asUint8List());
      });
      await tester.pumpWidget(const SizedBox());
      hive.dispose();
    }

    addTearDown(tester.view.reset);
    await shot(
      'thermostat-takeover-portrait-412x915',
      const Size(412, 915),
      panel: false,
    );
    await shot(
      'thermostat-takeover-landscape-1280x800',
      const Size(1280, 800),
      panel: false,
    );
    await shot(
      'thermostat-takeover-landscape-1366x768',
      const Size(1366, 768),
      panel: false,
    );
    await shot(
      'thermostat-takeover-landscape-1920x1080',
      const Size(1920, 1080),
      panel: false,
    );
    await shot(
      'thermostat-kiosk-panel-landscape-915x412',
      const Size(915, 412),
      panel: true,
    );
    await shot(
      'thermostat-kiosk-third-panel-290x340',
      const Size(290, 340),
      panel: false,
    );
  });
}
