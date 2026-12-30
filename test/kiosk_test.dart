import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lovehub/kiosk/hive_kiosk_service.dart';
import 'package:lovehub/kiosk/kiosk_events.dart';
import 'package:lovehub/kiosk/kiosk_route.dart';
import 'package:lovehub/kiosk/spotify_kiosk_service.dart';
import 'package:lovehub/screens/kiosk/kiosk_screen.dart';
import 'package:lovehub/services/home_feed_logic.dart';
import 'package:shared_preferences/shared_preferences.dart';

KioskEvent _event(
  String id,
  String title,
  DateTime start, {
  Duration length = const Duration(hours: 2),
  bool tentative = false,
  bool shift = false,
}) => KioskEvent(
  id: id,
  title: title,
  start: start,
  end: start.add(length),
  allDay: false,
  tentative: tentative,
  isShift: shift,
  category: 'general',
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('kiosk route', () {
    test('matches hash and path forms', () {
      expect(isKioskLocation(Uri.parse('https://x.web.app/#/kiosk')), isTrue);
      expect(isKioskLocation(Uri.parse('https://x.web.app/#/kiosk/')), isTrue);
      expect(isKioskLocation(Uri.parse('https://x.web.app/kiosk')), isTrue);
      expect(isKioskLocation(Uri.parse('https://x.web.app/kiosk?x=1')), isTrue);
    });

    test('ignores the normal app', () {
      expect(isKioskLocation(Uri.parse('https://x.web.app/')), isFalse);
      expect(isKioskLocation(Uri.parse('https://x.web.app/#/')), isFalse);
      expect(isKioskLocation(Uri.parse('https://x.web.app/#/calendar')), isFalse);
      expect(isKioskLocation(Uri.parse('https://x.web.app/kioskfoo')), isFalse);
    });
  });

  group('agenda', () {
    final now = DateTime(2026, 12, 25, 21);
    test('splits today, overnight and upcoming', () {
      final agenda = KioskAgenda.build([
        _event('a', 'Brunch', DateTime(2026, 12, 25, 11)),
        _event(
          'b',
          'C2 — Moody Disco',
          DateTime(2026, 12, 25, 22),
          length: const Duration(hours: 6, minutes: 30),
          shift: true,
        ),
        _event('c', 'Yesterday',
            DateTime(2026, 12, 24, 23),
            length: const Duration(minutes: 30)),
        _event('d', 'Walk', DateTime(2026, 12, 27, 10)),
        _event('e', 'Far away', DateTime(2027, 1, 20, 10)),
      ], now);
      expect(agenda.today.map((e) => e.id), ['a', 'b']);
      expect(agenda.today.last.isShift, isTrue);
      expect(agenda.upcoming.map((e) => e.id), ['d']);
    });

    test('shift detection', () {
      expect(isShiftEvent(source: 'c2-rota'), isTrue);
      expect(isShiftEvent(title: 'C2 — TBA'), isTrue);
      expect(isShiftEvent(category: 'general', title: 'Date day'), isFalse);
    });

    test('active hub follows the saved hub, else first by name', () {
      expect(
        pickActiveHub({
          'activeHubId': 'b',
          'joinedHubs': {
            'a': {'name': 'Zed'},
            'b': {'name': 'Burroni'},
          },
        }),
        (id: 'b', name: 'Burroni'),
      );
      expect(
        pickActiveHub({
          'activeHubId': 'gone',
          'joinedHubs': {
            'a': {'name': 'Zed'},
            'b': {'name': 'Burroni'},
          },
        })?.id,
        'b',
      );
      expect(pickActiveHub({'joinedHubs': {}}), isNull);
    });
  });

  group('spotify demo', () {
    test('starts in demo and controls respond', () async {
      final s = DemoSpotifyKioskService(autoTick: false);
      expect(s.isDemo, isTrue);
      expect(s.state.connected, isFalse);
      expect(s.state.isPlaying, isTrue);

      await s.pause();
      expect(s.state.isPlaying, isFalse);
      await s.play();
      expect(s.state.isPlaying, isTrue);

      final first = s.state.track!.title;
      await s.next();
      expect(s.state.track!.title, isNot(first));
      await s.previous();
      expect(s.state.track!.title, first);

      await s.setVolume(140);
      expect(s.state.volumePercent, 100);

      await s.transferTo('demo-living');
      expect(s.state.activeDevice?.name, 'Living room');

      await s.applyPreset(SpotifyPreset.party);
      expect(s.state.activeDevice?.name, 'Whole house');
      expect(s.state.volumePercent, 60);
      s.dispose();
    });

    test('progress advances and rolls to the next track', () async {
      final s = DemoSpotifyKioskService(autoTick: false);
      final before = s.state.position;
      s.tick();
      expect(s.state.position, before + const Duration(seconds: 1));
      final title = s.state.track!.title;
      while (s.state.track!.title == title) {
        s.tick();
      }
      expect(s.state.position, Duration.zero);
      s.dispose();
    });
  });

  group('hive demo', () {
    test('target moves by half degrees and clamps', () async {
      final h = DemoHiveKioskService();
      expect(h.isDemo, isTrue);
      final start = h.state.targetTemp;
      await h.adjustTarget(0.5);
      expect(h.state.targetTemp, start + 0.5);
      expect(h.state.mode, HiveHeatingMode.manual);
      await h.setTargetTemp(40);
      expect(h.state.targetTemp, HiveHomeState.maxTarget);
      await h.setTargetTemp(1);
      expect(h.state.targetTemp, HiveHomeState.minTarget);
      expect(normalizeHiveTarget(20.3), 20.5);
      h.dispose();
    });

    test('modes, boost and hot water', () async {
      final clock = DateTime(2026, 12, 25, 20);
      final h = DemoHiveKioskService(clock: () => clock);
      await h.setMode(HiveHeatingMode.boost);
      expect(h.state.mode, HiveHeatingMode.boost);
      expect(h.state.targetTemp, greaterThanOrEqualTo(22));
      expect(h.state.boostEndsAt, clock.add(const Duration(hours: 1)));
      expect(h.state.heatingOn, isTrue);

      await h.setMode(HiveHeatingMode.off);
      expect(h.state.heatingOn, isFalse);
      expect(h.state.boostEndsAt, isNull);

      await h.setMode(HiveHeatingMode.schedule);
      expect(h.state.mode, HiveHeatingMode.schedule);
      expect(h.state.targetTemp, greaterThan(5));

      await h.setHotWater(boost: true);
      expect(h.state.hotWaterBoost, isTrue);
      expect(h.state.hotWaterOn, isTrue);
      await h.setHotWater(on: false);
      expect(h.state.hotWaterOn, isFalse);

      await h.setDevice('demo-plug', true);
      expect(h.state.devices.firstWhere((d) => d.id == 'demo-plug').isOn, isTrue);
      await h.setDevice('demo-door', true);
      expect(
        h.state.devices.firstWhere((d) => d.id == 'demo-door').isOn,
        isFalse,
        reason: 'sensors are read-only',
      );
      h.dispose();
    });
  });

  group('kiosk screen', () {
    Future<void> pump(
      WidgetTester tester, {
      Size size = const Size(915, 412),
      List<KioskEvent>? events,
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final now = DateTime(2026, 12, 25, 21, 5);
      await tester.pumpWidget(
        MaterialApp(
          home: KioskScreen(
            hubId: 'hub',
            hubName: 'Burroni',
            clock: () => now,
            initialNightMode: false,
            spotify: DemoSpotifyKioskService(autoTick: false),
            hive: DemoHiveKioskService(),
            loadWeather: () async => const FeedWeather(
              city: 'Brighton',
              tempNow: 6.2,
              todayMax: 8,
              todayMin: 3,
              rainChance: 20,
            ),
            events: Stream.value(
              events ??
                  [
                    _event('a', 'Christmas lunch', DateTime(2026, 12, 25, 13)),
                    _event(
                      'b',
                      'C2 — Moody Disco',
                      DateTime(2026, 12, 25, 22),
                      tentative: true,
                      shift: true,
                    ),
                    _event('c', 'Walk', DateTime(2026, 12, 27, 10)),
                  ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    testWidgets('Pixel 7 landscape shows all three panels without overflow',
        (tester) async {
      await pump(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('21:05'), findsOneWidget);
      expect(find.text('Friday 25 December'), findsOneWidget);
      expect(find.textContaining('Brighton 6°'), findsOneWidget);
      expect(find.text('Christmas lunch'), findsOneWidget);
      expect(find.text('C2 — Moody Disco'), findsOneWidget);
      expect(find.byKey(const Key('kiosk-tentative')), findsOneWidget);
      expect(find.text('Walk'), findsOneWidget);
      expect(find.text('SPOTIFY HOUSE'), findsOneWidget);
      expect(find.text('HIVE HEATING'), findsOneWidget);
      expect(find.text('PREVIEW / DEMO'), findsNWidgets(2));
      expect(find.text('Sunday Morning'), findsOneWidget);
    });

    testWidgets('tablet landscape and phone portrait lay out cleanly',
        (tester) async {
      await pump(tester, size: const Size(1280, 800));
      expect(tester.takeException(), isNull);
      await pump(tester, size: const Size(412, 915));
      expect(tester.takeException(), isNull);
      expect(find.text('HIVE HEATING'), findsOneWidget);
    });

    testWidgets('spotify controls work in demo', (tester) async {
      await pump(tester);
      await tester.tap(find.byKey(const Key('kiosk-spotify-play')));
      await tester.pump();
      expect(find.byTooltip('Play'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kiosk-spotify-next')));
      await tester.pump();
      expect(find.text('Dreams'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kiosk-preset-party')));
      await tester.pump();
      expect(find.text('Playing on Whole house'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kiosk-spotify-devices')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('kiosk-device-demo-bedroom')));
      await tester.pumpAndSettle();
      expect(find.text('Playing on Bedroom'), findsOneWidget);
    });

    testWidgets('hive controls work in demo', (tester) async {
      await pump(tester);
      expect(find.text('20.5°'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kiosk-hive-plus')));
      await tester.pump();
      expect(find.text('21.0°'), findsOneWidget);
      await tester.tap(find.byKey(const Key('kiosk-hive-minus')));
      await tester.tap(find.byKey(const Key('kiosk-hive-minus')));
      await tester.pump();
      expect(find.text('20.0°'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kiosk-hive-mode-off')));
      await tester.pump();
      expect(find.text('Heating off'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kiosk-hive-hw-boost')));
      await tester.pump();
      expect(find.text('Hot water boost on'), findsOneWidget);

      await tester.tap(find.byKey(const Key('kiosk-hive-device-demo-plug')));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('night mode dims the deck', (tester) async {
      await pump(tester);
      expect(find.byKey(const Key('kiosk-night-overlay')), findsNothing);
      await tester.tap(find.byKey(const Key('kiosk-night-toggle')));
      await tester.pump();
      expect(find.byKey(const Key('kiosk-night-overlay')), findsOneWidget);
    });
  });
}
