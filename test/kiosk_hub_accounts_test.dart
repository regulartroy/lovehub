import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lovehub/kiosk/hive_kiosk_service.dart';
import 'package:lovehub/kiosk/sonos_kiosk_service.dart';
import 'package:lovehub/kiosk/spotify_kiosk_service.dart';
import 'package:lovehub/screens/kiosk/kiosk_screen.dart';
import 'package:lovehub/services/home_feed_logic.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('kiosk manages one Spotify and one Sonos account for the hub', (
    tester,
  ) async {
    final calls = <Map<String, dynamic>>[];
    var spotifyLinked = false;
    var sonosLinked = true;

    Future<dynamic> call(String name, Map<String, dynamic> data) async {
      Map<String, dynamic> link(bool linked) => {
        'hubId': 'hub',
        'account': linked
            ? {'linked': true, 'linkId': 'l1', 'displayName': 'Burroni House'}
            : {'linked': false},
      };
      if (name == 'kioskSpotifyState') {
        return {
          'connected': false,
          'reason': spotifyLinked ? 'reconnect' : 'not_linked',
          'link': link(spotifyLinked),
        };
      }
      if (name == 'kioskSonosState') {
        return {
          'configured': true,
          'connected': sonosLinked,
          'groups': [],
          'favorites': [],
          'link': link(sonosLinked),
        };
      }
      calls.add({'name': name, ...data});
      if (data['action'] == 'unlink') {
        if (name == 'kioskSpotifyControl') spotifyLinked = false;
        if (name == 'kioskSonosControl') sonosLinked = false;
      }
      return {'ok': true};
    }

    final spotify = ProxySpotifyKioskService(
      hubId: 'hub',
      call: call,
      autoPoll: false,
    );
    final sonos = SonosKioskService(hubId: 'hub', call: call, autoPoll: false);
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: KioskScreen(
          hubId: 'hub',
          hubName: 'Burroni',
          clock: () => DateTime(2026, 12, 31, 12),
          initialNightMode: false,
          spotify: spotify,
          sonos: sonos,
          hive: DemoHiveKioskService(),
          loadWeather: () async => const FeedWeather(
            city: 'Brighton',
            tempNow: 6,
            todayMax: 8,
            todayMin: 3,
            rainChance: 20,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byKey(const Key('kiosk-spotify-link')), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Link Spotify'), findsOneWidget);
    expect(find.text('Burroni House'), findsWidgets);
    expect(find.byKey(const Key('kiosk-spotify-account-picker')), findsNothing);
    expect(find.byKey(const Key('kiosk-sonos-account-picker')), findsNothing);

    spotifyLinked = true;
    await spotify.refresh();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Burroni House'), findsWidgets);
        await tester.tap(find.byKey(const Key('kiosk-spotify-menu')));
    await tester.pumpAndSettle();
    expect(find.text('Change account'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('kiosk-spotify-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('kiosk-spotify-unlink')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(TextButton, 'Unlink'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(calls, [
      {'name': 'kioskSpotifyControl', 'hubId': 'hub', 'action': 'unlink'},
    ]);
    expect(find.widgetWithText(TextButton, 'Link Spotify'), findsOneWidget);

    await tester.tap(find.byKey(const Key('kiosk-sonos-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('kiosk-sonos-unlink')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(TextButton, 'Unlink'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.widgetWithText(TextButton, 'Link Sonos'), findsOneWidget);
    expect(calls.last, {
      'name': 'kioskSonosControl',
      'hubId': 'hub',
      'action': 'unlink',
    });
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    spotify.dispose();
    sonos.dispose();
    await tester.pump();
  });
}
