import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lovehub/kiosk/spotify_kiosk_service.dart';
import 'package:lovehub/screens/dashboard/city_weather_card.dart';
import 'package:lovehub/screens/dashboard/dashboard_home_overlays.dart';

void main() {
  testWidgets('mini bar shows artwork title, artist and play/pause', (
    tester,
  ) async {
    final spotify = DemoSpotifyKioskService(autoTick: false);
    addTearDown(spotify.dispose);
    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SpotifyMiniBar(
            service: spotify,
            state: spotify.state,
            onOpen: () => opened = true,
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('dashboard-spotify-mini')), findsOneWidget);
    expect(find.text(spotify.state.track!.title), findsOneWidget);
    expect(find.text(spotify.state.track!.artist), findsOneWidget);
    expect(find.byKey(const Key('dashboard-spotify-mini-play')), findsOneWidget);
    await tester.tap(find.text(spotify.state.track!.title));
    expect(opened, isTrue);
  });

  testWidgets('portrait weather shows later hours and every day', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final now = DateTime.now();
    final start = DateTime(now.year, now.month, now.day, now.hour);
    final hours = List.generate(
      48,
      (i) => start.add(Duration(hours: i)).toIso8601String(),
    );
    final days = List.generate(
      7,
      (i) => DateTime(now.year, now.month, now.day + i)
          .toIso8601String()
          .substring(0, 10),
    );
    final data = {
      'hourly': {
        'time': hours,
        'temperature_2m': List.filled(48, 5.0),
        'weather_code': List.filled(48, 3),
        'precipitation_probability': List.filled(48, 10),
        'is_day': List.filled(48, 1),
      },
      'daily': {
        'time': days,
        'weather_code': List.filled(7, 3),
        'temperature_2m_max': List.filled(7, 8.0),
        'temperature_2m_min': List.filled(7, 2.0),
      },
    };
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            children: [
              CityWeatherCard(
                name: 'Brighton',
                isPrimary: true,
                data: data,
                onSetPrimary: () {},
                onDelete: () {},
              ),
            ],
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('weather-portrait-hours')), findsOneWidget);
    final later = start.add(const Duration(hours: 11));
    final label = '${later.hour.toString().padLeft(2, '0')}:00';
    final rect = tester.getRect(find.text(label).first);
    expect(rect.right, lessThanOrEqualTo(412));
    expect(rect.left, greaterThanOrEqualTo(0));
    expect(tester.takeException(), isNull);
  });
}
