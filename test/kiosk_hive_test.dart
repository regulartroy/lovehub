import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lovehub/kiosk/hive_kiosk_service.dart';
import 'package:lovehub/kiosk/hive_panel.dart';

Map<String, dynamic> _sampleLinkedPayload({
  double currentTemp = 19.4,
  double targetTemp = 21.0,
  String mode = 'schedule',
  bool heatingOn = true,
  int? boostMinutes,
  bool hotWaterOn = true,
  bool hotWaterBoost = false,
  String email = 'tom@example.com',
}) => {
  'connected': true,
  'reason': null,
  'message': null,
  'currentTemp': currentTemp,
  'targetTemp': targetTemp,
  'mode': mode,
  'heatingOn': heatingOn,
  'boostMinutesRemaining': boostMinutes,
  'online': true,
  'hasHotWater': true,
  'hotWaterOn': hotWaterOn,
  'hotWaterBoost': hotWaterBoost,
  'hotWaterBoostMinutes': hotWaterBoost ? 45 : null,
  'zones': [
    {
      'id': 'zone-downstairs',
      'name': 'Downstairs',
      'currentTemp': currentTemp,
      'targetTemp': targetTemp,
      'mode': mode,
      'heatingOn': heatingOn,
      'boostMinutesRemaining': boostMinutes,
      'online': true,
    },
    {
      'id': 'zone-bedroom',
      'name': 'Bedroom',
      'currentTemp': 17.5,
      'targetTemp': 18.0,
      'mode': 'schedule',
      'heatingOn': false,
      'online': true,
    },
  ],
  'link': {'linked': true, 'email': email, 'linkId': 'link-1'},
};

void main() {
  test('HiveHomeState.parse reads zones, boost, hot water and link info', () {
    final s = HiveHomeState.parse(
      _sampleLinkedPayload(
        mode: 'boost',
        boostMinutes: 40,
        hotWaterBoost: true,
      ),
    );
    expect(s.connected, isTrue);
    expect(s.currentTemp, 19.4);
    expect(s.targetTemp, 21.0);
    expect(s.mode, HiveHeatingMode.boost);
    expect(s.boostMinutesRemaining, 40);
    expect(s.hasHotWater, isTrue);
    expect(s.hotWaterBoost, isTrue);
    expect(s.hotWaterBoostMinutes, 45);
    expect(s.zones.length, 2);
    expect(s.selectedZoneId, 'zone-downstairs');
    expect(s.link?.email, 'tom@example.com');
  });

  test('ProxyHiveKioskService debounces rapid target taps into one call', () async {
    final calls = <(String, Map<String, dynamic>)>[];
    final svc = ProxyHiveKioskService(
      hubId: 'hub-1',
      autoPoll: false,
      targetDebounce: const Duration(milliseconds: 50),
      call: (name, data) async {
        calls.add((name, data));
        if (name == 'kioskHiveState') return _sampleLinkedPayload(targetTemp: 20.0);
        if (name == 'kioskHiveControl') {
          return {
            'ok': true,
            'state': _sampleLinkedPayload(
              targetTemp: (data['targetTemp'] as num).toDouble(),
            ),
          };
        }
        return {};
      },
    );
    addTearDown(svc.dispose);

    await svc.refresh();
    expect(svc.state.targetTemp, 20.0);

    // Three rapid taps: +0.5, +0.5, +0.5 -> should send ONE setTarget(21.5)
    await svc.adjustTarget(0.5);
    await svc.adjustTarget(0.5);
    await svc.adjustTarget(0.5);
    expect(svc.state.targetTemp, 21.5);

    await Future<void>.delayed(const Duration(milliseconds: 120));
    final controlCalls = calls.where((c) => c.$1 == 'kioskHiveControl').toList();
    expect(controlCalls.length, 1);
    expect(controlCalls.first.$2['action'], 'setTarget');
    expect(controlCalls.first.$2['targetTemp'], 21.5);
  });

  test('ProxyHiveKioskService keeps last good state across transient errors', () async {
    var shouldFail = false;
    final svc = ProxyHiveKioskService(
      hubId: 'hub-1',
      autoPoll: false,
      call: (name, data) async {
        if (shouldFail) {
          throw FirebaseFunctionsException(
            code: 'unavailable',
            message: 'Temporary Hive hiccup',
          );
        }
        return _sampleLinkedPayload(currentTemp: 19.8, targetTemp: 21.0);
      },
    );
    addTearDown(svc.dispose);

    await svc.refresh();
    expect(svc.state.connected, isTrue);
    expect(svc.state.currentTemp, 19.8);

    shouldFail = true;
    await svc.refresh(force: true);
    // Still connected with last known temperature!
    expect(svc.state.connected, isTrue);
    expect(svc.state.currentTemp, 19.8);
    expect(svc.state.targetTemp, 21.0);
  });

  testWidgets('HivePanel link -> SMS MFA -> live controls -> unlink flow', (tester) async {
    var linked = false;
    final calls = <String>[];

    final svc = ProxyHiveKioskService(
      hubId: 'hub-1',
      autoPoll: false,
      targetDebounce: const Duration(milliseconds: 20),
      call: (name, data) async {
        calls.add(name);
        if (name == 'kioskHiveState') {
          if (!linked) {
            return {
              'connected': false,
              'reason': 'not_linked',
              'message': 'Link your Hive account to control heating from the kiosk.',
              'zones': [],
              'hasHotWater': false,
              'link': {'linked': false},
            };
          }
          return _sampleLinkedPayload(currentTemp: 19.4, targetTemp: 21.0);
        }
        if (name == 'kioskHiveLinkStart') {
          return {
            'status': 'challenge',
            'challenge': 'SMS_MFA',
            'session': 'sess-abc',
            'destination': '+*******1234',
          };
        }
        if (name == 'kioskHiveLinkVerify') {
          linked = true;
          return {
            'status': 'linked',
            'link': {'linked': true, 'email': 'tom@example.com'},
          };
        }
        if (name == 'kioskHiveUnlink') {
          linked = false;
          return {'ok': true};
        }
        return {'ok': true};
      },
    );
    addTearDown(svc.dispose);
    await svc.refresh();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          backgroundColor: Colors.black,
          body: SizedBox(
            width: 420,
            height: 460,
            child: HivePanel(service: svc),
          ),
        ),
      ),
    );
    await tester.pump();

    // Unlinked state shows Link Hive button
    expect(find.byKey(const Key('kiosk-hive-link')), findsOneWidget);

    // Open Link Hive dialog and submit credentials
    await tester.tap(find.byKey(const Key('kiosk-hive-link')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('kiosk-hive-email-field')),
      'tom@example.com',
    );
    await tester.enterText(
      find.byKey(const Key('kiosk-hive-password-field')),
      'secret123',
    );
    await tester.tap(find.byKey(const Key('kiosk-hive-dialog-submit')));
    await tester.pumpAndSettle();

    // SMS step appears
    expect(find.byKey(const Key('kiosk-hive-sms-field')), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('kiosk-hive-sms-field')),
      '654321',
    );
    await tester.tap(find.byKey(const Key('kiosk-hive-dialog-submit')));
    await tester.pumpAndSettle();

    // Now linked and displaying live state!
    expect(find.byKey(const Key('kiosk-hive-email')), findsOneWidget);
    expect(find.text('19.4°'), findsOneWidget);
    expect(find.text('21.0°'), findsOneWidget);
    expect(find.byKey(const Key('kiosk-hive-boost-30')), findsOneWidget);
    expect(find.byKey(const Key('kiosk-hive-hw-boost')), findsOneWidget);

    // Unlink with confirmation
    await tester.tap(find.byKey(const Key('kiosk-hive-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('kiosk-hive-unlink')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Unlink'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('kiosk-hive-link')), findsOneWidget);
    expect(calls, containsAll(['kioskHiveLinkStart', 'kioskHiveLinkVerify', 'kioskHiveUnlink']));
  });
}
