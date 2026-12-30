import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lovehub/kiosk/hive_kiosk_service.dart';
import 'package:lovehub/kiosk/kiosk_route.dart';
import 'package:lovehub/kiosk/spotify_kiosk_service.dart';
import 'package:lovehub/screens/kiosk/kiosk_screen.dart';
import 'package:lovehub/widgets/dashboard_chooser.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget kiosk() => KioskScreen(
  hubId: 'hub',
  hubName: 'Burroni',
  clock: () => DateTime(2026, 12, 25, 21, 5),
  initialNightMode: false,
  spotify: DemoSpotifyKioskService(autoTick: false),
  hive: DemoHiveKioskService(),
  events: Stream.value(const []),
);

Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  void size(WidgetTester tester, Size value) {
    tester.view.physicalSize = value;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  for (final screen in [
    const Size(320, 640),
    const Size(390, 844),
    const Size(1280, 800),
  ]) {
    final name = '${screen.width.toInt()}x${screen.height.toInt()}';
    group('dashboard chooser at $name', () {
      final scaffoldKey = GlobalKey<ScaffoldState>();

      Widget app() => MaterialApp(
        home: Scaffold(
          key: scaffoldKey,
          body: const Center(child: Text('Home page')),
          floatingActionButton: DashboardChooserButton(
            visibleHubs: const [],
            dashboardBuilder: (_) =>
                const Scaffold(body: Text('Dashboard page')),
          ),
          endDrawer: Drawer(
            child: ListView(
              children: [
                const SizedBox(height: 120),
                Builder(
                  builder: (context) => ListTile(
                    title: const Text('Enter Dashboard Mode'),
                    onTap: () => showDashboardChooser(
                      context,
                      visibleHubs: const [],
                      closeDrawer: true,
                      dashboardBuilder: (_) =>
                          const Scaffold(body: Text('Drawer dashboard')),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        routes: {
          kKioskRouteName: (context) => Scaffold(
            body: Column(
              children: [
                const Text('Kiosk page'),
                TextButton(
                  onPressed: () => exitKiosk(context),
                  child: const Text('Leave kiosk'),
                ),
              ],
            ),
          ),
        },
      );

      testWidgets('shows both choices and dismisses without navigating', (
        tester,
      ) async {
        size(tester, screen);
        await tester.pumpWidget(app());
        await tester.tap(find.byTooltip('Open Dashboard'));
        await settle(tester);

        expect(find.text('Dashboard'), findsOneWidget);
        expect(find.text('Kiosk'), findsOneWidget);
        expect(
          find.byKey(const Key('dashboard-chooser-sheet')),
          screen.width < 700 ? findsOneWidget : findsNothing,
        );
        expect(
          find.byKey(const Key('dashboard-chooser-menu')),
          screen.width < 700 ? findsNothing : findsOneWidget,
        );
        if (screen.width >= 700) {
          final menu = tester.getRect(
            find.byKey(const ValueKey('dashboard-choice-kiosk')),
          );
          final button = tester.getRect(find.byType(FloatingActionButton));
          expect(menu.bottom, lessThanOrEqualTo(button.top));
          expect(menu.right, greaterThan(button.left));
        }
        await tester.tapAt(const Offset(5, 5));
        await settle(tester);
        expect(find.text('Kiosk'), findsNothing);
        expect(find.text('Home page'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('Dashboard opens the dashboard', (tester) async {
        size(tester, screen);
        await tester.pumpWidget(app());
        await tester.tap(find.byTooltip('Open Dashboard'));
        await settle(tester);
        await tester.tap(find.text('Dashboard'));
        await settle(tester);
        expect(find.text('Dashboard page'), findsOneWidget);
        expect(find.text('Kiosk page'), findsNothing);
      });

      testWidgets('Kiosk opens the kiosk route and returns home', (
        tester,
      ) async {
        size(tester, screen);
        await tester.pumpWidget(app());
        await tester.tap(find.byTooltip('Open Dashboard'));
        await settle(tester);
        await tester.tap(find.text('Kiosk'));
        await settle(tester);
        expect(find.text('Kiosk page'), findsOneWidget);
        await tester.tap(find.text('Leave kiosk'));
        await settle(tester);
        expect(find.text('Home page'), findsOneWidget);
        expect(find.text('Kiosk page'), findsNothing);
      });

      for (final choice in ['Dashboard', 'Kiosk']) {
        testWidgets('settings drawer closes and opens $choice', (tester) async {
          size(tester, screen);
          await tester.pumpWidget(app());
          scaffoldKey.currentState!.openEndDrawer();
          await settle(tester);
          await tester.tap(find.text('Enter Dashboard Mode'));
          await settle(tester);
          await tester.tap(find.text(choice));
          await settle(tester);
          expect(
            find.text(
              choice == 'Dashboard' ? 'Drawer dashboard' : 'Kiosk page',
            ),
            findsOneWidget,
          );
          expect(scaffoldKey.currentState!.isEndDrawerOpen, isFalse);
          tester.state<NavigatorState>(find.byType(Navigator)).pop();
          await settle(tester);
          expect(find.text('Home page'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      }
    });
  }

  testWidgets('wall kiosk started from a direct link stays open until Exit', (
    tester,
  ) async {
    size(tester, const Size(915, 412));
    final routes = <String?>[];
    await tester.pumpWidget(
      MaterialApp(
        initialRoute: '/kiosk',
        navigatorObservers: [_Observer(routes)],
        home: kiosk(),
        routes: {'/kiosk': (_) => kiosk()},
      ),
    );
    await settle(tester);
    expect(routes, ['/', '/kiosk']);
    await tester.pump(const Duration(minutes: 1));
    expect(find.byType(KioskScreen), findsOneWidget);
    expect(find.text('Exit'), findsOneWidget);
    expect(find.byTooltip('Back to LoveHub'), findsOneWidget);
    expect(tester.takeException(), isNull);

    final context = tester.element(find.byType(KioskScreen));
    exitKiosk(
      context,
      homeBuilder: (_) => const Scaffold(body: Text('Main LoveHub')),
    );
    await settle(tester);
    expect(find.text('Main LoveHub'), findsOneWidget);
    expect(find.byType(KioskScreen, skipOffstage: false), findsNothing);
    expect(
      tester.state<NavigatorState>(find.byType(Navigator)).canPop(),
      isFalse,
    );
  });

  testWidgets('kiosk Exit button returns to the previous screen', (
    tester,
  ) async {
    size(tester, const Size(390, 844));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(
                context,
              ).pushNamed(kKioskRouteName, arguments: kKioskFromApp),
              child: const Text('Home page'),
            ),
          ),
        ),
        routes: {kKioskRouteName: (_) => kiosk()},
      ),
    );
    await tester.tap(find.text('Home page'));
    await settle(tester);
    await tester.tap(find.byKey(const Key('kiosk-open-lovehub')));
    await settle(tester);
    expect(find.text('Home page'), findsOneWidget);
    expect(find.byType(KioskScreen), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

class _Observer extends NavigatorObserver {
  _Observer(this.routes);
  final List<String?> routes;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    routes.add(route.settings.name);
  }
}
