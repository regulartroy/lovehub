import 'dart:async';

// ignore_for_file: invalid_use_of_protected_member
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lovehub/kiosk/hive_kiosk_service.dart';
import 'package:lovehub/kiosk/kiosk_media_state.dart';
import 'package:lovehub/kiosk/sonos_kiosk_service.dart';
import 'package:lovehub/kiosk/spotify_kiosk_service.dart';
import 'package:lovehub/screens/kiosk/kiosk_screen.dart';
import 'package:lovehub/services/home_feed_logic.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Error extends FirebaseFunctionsException {
  _Error(String code, String message, {super.details})
    : super(code: code, message: message);
}

class _Backend {
  final calls = <Map<String, dynamic>>[];
  int spotifyPolls = 0;
  int sonosPolls = 0;
  Object? spotifyStateError;
  Object? controlError;
  Object? sonosStateError;
  bool empty = false;
  bool supportsVolume = true;
  String deviceId = 'nest';
  int volume = 30;
  Completer<void>? holdControl;

  Map<String, dynamic> spotify() => {
    'connected': true,
    'isPlaying': !empty,
    'volumePercent': volume,
    'activeDeviceId': deviceId,
    'supportsVolume': supportsVolume,
    'track': empty
        ? null
        : {'title': 'Dreams', 'artist': 'Fleetwood Mac', 'album': 'Rumours'},
    'devices': [
      {
        'id': deviceId,
        'name': 'Nest speaker',
        'type': 'Speaker',
        'isActive': true,
        'volumePercent': volume,
      },
    ],
    'link': {
      'me': {'uid': 'u1', 'linked': true},
      'account': {'uid': 'u1', 'linked': true},
      'members': [],
    },
  };

  Future<dynamic> call(String name, Map<String, dynamic> data) async {
    switch (name) {
      case 'kioskSpotifyState':
        spotifyPolls++;
        if (spotifyStateError != null) throw spotifyStateError!;
        return spotify();
      case 'kioskSonosState':
        sonosPolls++;
        if (sonosStateError != null) throw sonosStateError!;
        return {
          'configured': true,
          'connected': true,
          'groups': [
            {
              'id': 'g1',
              'name': 'Kitchen',
              'rooms': ['Kitchen'],
              'isPlaying': true,
              'volume': volume,
              'supportsVolume': supportsVolume,
              'track': {'title': 'Sonos song', 'artist': 'Band'},
            },
          ],
          'favorites': [],
        };
      default:
        calls.add({'name': name, ...data});
        if (holdControl != null) await holdControl!.future;
        if (controlError != null) throw controlError!;
        return {'ok': true};
    }
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> mount(
    WidgetTester tester,
    ProxySpotifyKioskService spotify,
    SonosKioskService sonos,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: KioskScreen(
          hubId: 'hub',
          hubName: 'Burroni',
          clock: () => DateTime(2026, 12, 30, 12),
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
          events: const Stream.empty(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<void> unmount(
    WidgetTester tester,
    ProxySpotifyKioskService spotify,
    SonosKioskService sonos,
  ) async {
    await tester.pumpWidget(const SizedBox.shrink());
    spotify.dispose();
    sonos.dispose();
    await tester.pump();
  }

  testWidgets('Spotify sends one volume change on release and holds it', (
    tester,
  ) async {
    final b = _Backend();
    final s = ProxySpotifyKioskService(
      hubId: 'hub',
      call: b.call,
      autoPoll: false,
    );
    final n = SonosKioskService(hubId: 'hub', call: b.call, autoPoll: false);
    await mount(tester, s, n);
    final finder = find.byKey(const Key('kiosk-spotify-volume'));
    var slider = tester.widget<Slider>(finder);
    slider.onChangeStart!(30);
    for (final v in [35.0, 40.0, 50.0, 65.0]) {
      slider = tester.widget<Slider>(finder);
      slider.onChanged!(v);
      await tester.pump();
    }
    expect(b.calls, isEmpty);
    expect(tester.widget<Slider>(finder).value, 65);

    await s.refresh();
    await tester.pump(const Duration(seconds: 3));
    expect(s.state.volumePercent, 65);

    slider = tester.widget<Slider>(finder);
    slider.onChangeEnd!(65);
    await tester.pump();
    expect(b.calls.length, 1);
    expect(b.calls.single['action'], 'volume');
    expect(b.calls.single['volumePercent'], 65);
    expect(b.calls.single['deviceId'], 'nest');

    await tester.pump(const Duration(milliseconds: 1900));
    await s.refresh();
    expect(s.state.volumePercent, 65);
    await tester.pump(const Duration(milliseconds: 200));
    b.volume = 64;
    await s.refresh();
    expect(s.state.volumePercent, 64);

    await unmount(tester, s, n);
  });

  testWidgets(
    'Spotify retains playback through errors and respects retry delay',
    (tester) async {
      final b = _Backend();
      final s = ProxySpotifyKioskService(
        hubId: 'hub',
        call: b.call,
        autoPoll: false,
      );
      final n = SonosKioskService(hubId: 'hub', call: b.call, autoPoll: false);
      await mount(tester, s, n);

      b.spotifyStateError = _Error(
        'resource-exhausted',
        'Too many requests',
        details: {'status': 'rate_limited', 'retryAfter': 15},
      );
      await s.refresh();
      await tester.pump();
      expect(find.text('Dreams'), findsOneWidget);
      final polls = b.spotifyPolls;
      await tester.pump(const Duration(seconds: 14));
      await s.refresh();
      expect(b.spotifyPolls, polls);
      await tester.pump(const Duration(seconds: 2));

      b.spotifyStateError = _Error('unavailable', 'Server error');
      await s.refresh();
      expect(s.state.track?.title, 'Dreams');
      await tester.pump(const Duration(seconds: 60));

      b.spotifyStateError = Exception('offline');
      await s.refresh();
      expect(s.state.connected, true);
      expect(s.state.track?.title, 'Dreams');
      await tester.pump(const Duration(seconds: 60));

      b.spotifyStateError = null;
      b.empty = true;
      await s.refresh();
      await tester.pump();
      expect(s.state.track, isNull);
      await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('Nothing playing'), findsOneWidget);
      await unmount(tester, s, n);
    },
  );

  testWidgets('volume rejection disables that speaker and shows a snackbar', (
    tester,
  ) async {
    final b = _Backend();
    final s = ProxySpotifyKioskService(
      hubId: 'hub',
      call: b.call,
      autoPoll: false,
    );
    final n = SonosKioskService(hubId: 'hub', call: b.call, autoPoll: false);
    await mount(tester, s, n);
    b.controlError = _Error(
      'failed-precondition',
      spotifyVolumeDisabledMessage,
      details: {'status': 'volume_disallowed'},
    );
    final finder = find.byKey(const Key('kiosk-spotify-volume'));
    var slider = tester.widget<Slider>(finder);
    slider.onChangeStart!(30);
    slider.onChanged!(70);
    slider.onChangeEnd!(70);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(tester.widget<Slider>(finder).onChanged, isNull);
    expect(find.text(spotifyVolumeDisabledMessage), findsWidgets);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('Dreams'), findsOneWidget);
    expect(s.state.volumePercent, 30);

    await tester.pump(const Duration(seconds: 3));
    await s.refresh();
    await tester.pump();
    expect(s.state.supportsVolume, false);

    b.deviceId = 'computer';
    await s.refresh();
    await tester.pump();
    slider = tester.widget<Slider>(finder);
    expect(slider.onChanged, isNotNull);

    b.supportsVolume = false;
    await s.refresh();
    await tester.pump();
    expect(tester.widget<Slider>(finder).onChanged, isNull);
    await unmount(tester, s, n);
  });

  testWidgets('rapid volume changes are serialized to the latest value', (
    tester,
  ) async {
    final b = _Backend();
    final s = ProxySpotifyKioskService(
      hubId: 'hub',
      call: b.call,
      autoPoll: false,
    );
    await tester.pump();
    b.holdControl = Completer<void>();
    final first = s.setVolume(40);
    final second = s.setVolume(50);
    final third = s.setVolume(60);
    expect(b.calls.length, 1);
    b.holdControl!.complete();
    await Future.wait([first, second, third]);
    expect(b.calls.map((c) => c['volumePercent']).toList(), [40, 60]);
    s.dispose();
  });

  testWidgets('Sonos volume, polling errors and control errors are handled', (
    tester,
  ) async {
    final b = _Backend();
    final s = ProxySpotifyKioskService(
      hubId: 'hub',
      call: b.call,
      autoPoll: false,
    );
    final n = SonosKioskService(hubId: 'hub', call: b.call, autoPoll: false);
    await mount(tester, s, n);
    await tester.tap(find.byKey(const Key('kiosk-toggle-hive')));
    await tester.pump();
    final finder = find.byKey(const Key('kiosk-sonos-volume'));
    expect(finder, findsOneWidget);
    final slider = tester.widget<Slider>(finder);
    slider.onChangeStart!(30);
    slider.onChanged!(45);
    slider.onChanged!(55);
    await tester.pump();
    expect(b.calls, isEmpty);
    await n.refresh();
    expect(n.state.groups.single.volume, 55);
    tester.widget<Slider>(finder).onChangeEnd!(55);
    await tester.pump();
    expect(b.calls.length, 1);
    expect(b.calls.single['volume'], 55);

    b.sonosStateError = Exception('offline');
    await n.refresh();
    expect(n.state.connected, true);
    expect(n.state.groups.single.volume, 55);
    await tester.pump(const Duration(seconds: 10));
    b.sonosStateError = null;
    b.volume = 55;
    await n.refresh();

    b.controlError = _Error('unavailable', 'Sonos did not accept that.');
    await n.play('g1');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(SnackBar), findsOneWidget);
    expect(n.state.groups.single.track?.title, 'Sonos song');
    await unmount(tester, s, n);
  });
}
