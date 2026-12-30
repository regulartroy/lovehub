import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../kiosk/hive_kiosk_service.dart';
import '../../kiosk/kiosk_events.dart';
import '../../kiosk/kiosk_link_launcher.dart';
import '../../kiosk/kiosk_route.dart';
import '../../kiosk/kiosk_wake_lock.dart';
import '../../kiosk/sonos_kiosk_service.dart';
import '../../kiosk/spotify_kiosk_service.dart';
import 'sonos_panel.dart';
import '../../main.dart' show AuthGate;
import '../../services/home_feed_logic.dart';
import '../../services/home_feed_weather.dart';
import '../../widgets/dashboard/dashboard_theme.dart';
import '../dashboard_screen.dart';

const _spotifyGreen = Color(0xFF1ED760);
const _hiveOrange = Color(0xFFFFB74D);
const _nightKey = 'lovehub.kiosk.night';

/// Returns to LoveHub. A direct /#/kiosk link creates an initial kiosk route
/// below the named kiosk route, so exiting a direct link replaces the stack.
void exitKiosk(
  BuildContext context, {
  WidgetBuilder? dashboardBuilder,
  WidgetBuilder? homeBuilder,
}) {
  final nav = Navigator.of(context);
  final route = ModalRoute.of(context);
  final fromApp = route?.settings.arguments == kKioskFromApp;

  if (nav.canPop() && fromApp) {
    nav.pop();
    if (dashboardBuilder != null) {
      nav.push(MaterialPageRoute<void>(builder: dashboardBuilder));
    }
    return;
  }

  if (kIsWeb) clearKioskPath();
  nav.pushAndRemoveUntil(
    MaterialPageRoute<void>(
      settings: const RouteSettings(name: '/'),
      builder: homeBuilder ?? (_) => const AuthGate(),
    ),
    (_) => false,
  );
  if (dashboardBuilder != null) {
    nav.push(MaterialPageRoute<void>(builder: dashboardBuilder));
  }
}

/// Signs the kiosk in through the normal LoveHub gate, then shows the deck
/// for the user's active hub.
class KioskGate extends StatelessWidget {
  const KioskGate({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<User?>(
      stream: FirebaseAuth.instance.authStateChanges(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const _KioskMessage(
            text: 'Starting LoveHub kiosk…',
            spinner: true,
          );
        }
        final user = snapshot.data;
        if (user == null) return const _KioskSignIn();
        return _KioskHubLoader(user: user);
      },
    );
  }
}

class _KioskSignIn extends StatelessWidget {
  const _KioskSignIn();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: DashboardTheme.canvas,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.home_rounded,
              color: DashboardTheme.accent,
              size: 56,
            ),
            const SizedBox(height: 12),
            const Text(
              'LoveHub home kiosk',
              style: TextStyle(
                color: Colors.white,
                fontSize: 26,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              'Sign in once with the household Google account.',
              style: TextStyle(color: DashboardTheme.inkMuted, fontSize: 15),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: () async {
                try {
                  final provider = GoogleAuthProvider()
                    ..setCustomParameters({'prompt': 'select_account'});
                  await FirebaseAuth.instance.signInWithPopup(provider);
                } catch (_) {}
              },
              icon: const Icon(Icons.login),
              label: const Text('Sign in with Google'),
              style: FilledButton.styleFrom(
                minimumSize: const Size(220, 52),
                backgroundColor: DashboardTheme.accent,
                foregroundColor: Colors.black,
              ),
            ),
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: () => exitKiosk(context),
              icon: const Icon(Icons.arrow_back_rounded, size: 18),
              label: const Text('Back to LoveHub'),
              style: TextButton.styleFrom(foregroundColor: Colors.white70),
            ),
          ],
        ),
      ),
    );
  }
}

class _KioskMessage extends StatelessWidget {
  const _KioskMessage({required this.text, this.spinner = false});

  final String text;
  final bool spinner;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: DashboardTheme.canvas,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (spinner) ...[
              const CircularProgressIndicator(color: DashboardTheme.accent),
              const SizedBox(height: 16),
            ],
            Text(
              text,
              style: const TextStyle(
                color: DashboardTheme.inkMuted,
                fontSize: 16,
              ),
            ),
            if (!spinner) ...[
              const SizedBox(height: 12),
              TextButton.icon(
                onPressed: () => exitKiosk(context),
                icon: const Icon(Icons.arrow_back_rounded, size: 18),
                label: const Text('Back to LoveHub'),
                style: TextButton.styleFrom(foregroundColor: Colors.white70),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _KioskHubLoader extends StatelessWidget {
  const _KioskHubLoader({required this.user});

  final User user;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .snapshots(),
      builder: (context, snap) {
        if (snap.hasError) {
          return const _KioskMessage(text: 'Could not load your hubs.');
        }
        if (!snap.hasData) {
          return const _KioskMessage(text: 'Loading your hub…', spinner: true);
        }
        final hub = pickActiveHub(snap.data!.data());
        if (hub == null) {
          return const _KioskMessage(
            text: 'No hub yet. Open LoveHub once to set one up.',
          );
        }
        return KioskScreen(
          key: ValueKey('kiosk:${hub.id}'),
          hubId: hub.id,
          hubName: hub.name,
          events: watchHubKioskEvents(hub.id),
          loadWeather: () => fetchHomeFeedWeather(user.uid),
        );
      },
    );
  }
}

/// Always-on landscape home command deck.
class KioskScreen extends StatefulWidget {
  const KioskScreen({
    super.key,
    required this.hubId,
    required this.hubName,
    required this.events,
    this.loadWeather,
    this.spotify,
    this.hive,
    this.sonos,
    this.clock,
    this.initialNightMode,
  });

  final String hubId;
  final String hubName;
  final Stream<List<KioskEvent>> events;
  final Future<FeedWeather?> Function()? loadWeather;

  /// Overrides for tests. Spotify defaults to the live per-user proxy;
  /// Hive stays on the interactive demo until Hive is connected.
  final SpotifyKioskService? spotify;
  final HiveKioskService? hive;

  /// Override for tests. Defaults to the live per-user Sonos proxy.
  final SonosKioskService? sonos;
  final DateTime Function()? clock;
  final bool? initialNightMode;

  @override
  State<KioskScreen> createState() => _KioskScreenState();
}

class _KioskScreenState extends State<KioskScreen> {
  late final SpotifyKioskService _spotify =
      widget.spotify ?? ProxySpotifyKioskService(hubId: widget.hubId);
  late final HiveKioskService _hive = widget.hive ?? DemoHiveKioskService();
  late final SonosKioskService _sonos =
      widget.sonos ?? SonosKioskService(hubId: widget.hubId);
  late bool _showHive = widget.hive != null;
  late final DateTime Function() _clock = widget.clock ?? DateTime.now;

  Timer? _clockTimer;
  Timer? _weatherTimer;
  DateTime _now = DateTime.now();
  FeedWeather? _weather;
  bool _night = false;
  bool _awake = false;
  bool _wakeSupported = false;

  @override
  void initState() {
    super.initState();
    _now = _clock();
    _night = widget.initialNightMode ?? false;
    if (widget.initialNightMode == null) _restoreNight();
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _now = _clock());
    });
    _refreshWeather();
    _weatherTimer = Timer.periodic(
      const Duration(minutes: 20),
      (_) => _refreshWeather(),
    );
    _wakeSupported = KioskWakeLock.supported;
    if (_wakeSupported) {
      // Best effort: browsers only grant this after a user gesture, so the
      // Awake button retries if this first request is refused.
      KioskWakeLock.enable().then((ok) {
        if (mounted && ok) setState(() => _awake = true);
      });
    }
  }

  Future<void> _restoreNight() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool(_nightKey);
      if (saved != null && mounted) setState(() => _night = saved);
    } catch (_) {}
  }

  Future<void> _toggleNight() async {
    setState(() => _night = !_night);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_nightKey, _night);
    } catch (_) {}
  }

  Future<void> _toggleAwake() async {
    if (_awake) {
      await KioskWakeLock.disable();
      if (mounted) setState(() => _awake = false);
      return;
    }
    final ok = await KioskWakeLock.enable();
    if (!mounted) return;
    setState(() => _awake = ok);
    if (!ok) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text(
            'This browser did not allow keeping the screen awake. '
            'Fully Kiosk Browser can keep it on instead.',
          ),
        ),
      );
    }
  }

  Future<void> _refreshWeather() async {
    final loader = widget.loadWeather;
    if (loader == null) return;
    try {
      final w = await loader();
      if (mounted && w != null) setState(() => _weather = w);
    } catch (_) {}
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    _weatherTimer?.cancel();
    if (widget.spotify == null) _spotify.dispose();
    if (widget.hive == null) _hive.dispose();
    if (widget.sonos == null) _sonos.dispose();
    super.dispose();
  }

  void _openLoveHub({bool dashboard = false}) {
    exitKiosk(
      context,
      dashboardBuilder: dashboard
          ? (_) => DashboardScreen(
              visibleHubs: [
                MapEntry(widget.hubId, <String, dynamic>{
                  'name': widget.hubName,
                }),
              ],
            )
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final size = constraints.biggest;
          final landscapeDeck = size.width >= 760 && size.width > size.height;
          final deck = landscapeDeck ? _landscape(size) : _stacked(size);
          return Stack(
            children: [
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        DashboardTheme.fade(DashboardTheme.accent, 0.10),
                        DashboardTheme.canvas,
                        DashboardTheme.fade(DashboardTheme.schedule, 0.06),
                      ],
                    ),
                  ),
                ),
              ),
              Positioned.fill(child: SafeArea(child: deck)),
              if (_night)
                Positioned.fill(
                  child: IgnorePointer(
                    child: ColoredBox(
                      key: const Key('kiosk-night-overlay'),
                      color: Colors.black.withValues(alpha: 0.55),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _landscape(Size size) {
    final short = size.height < 480;
    return Padding(
      padding: EdgeInsets.all(short ? 8 : 14),
      child: Column(
        children: [
          _TopBar(
            now: _now,
            weather: _weather,
            hubName: widget.hubName,
            night: _night,
            awake: _awake,
            wakeSupported: _wakeSupported,
            compact: short,
            onNight: _toggleNight,
            onAwake: _toggleAwake,
            onOpenLoveHub: () => _openLoveHub(),
            onOpenDashboard: () => _openLoveHub(dashboard: true),
          ),
          SizedBox(height: short ? 8 : 12),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(flex: 10, child: _agendaPanel(compact: short)),
                SizedBox(width: short ? 8 : 12),
                Expanded(
                  flex: 11,
                  child: _SpotifyPanel(service: _spotify, compact: short),
                ),
                SizedBox(width: short ? 8 : 12),
                Expanded(flex: 11, child: _rightPanel(compact: short)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _stacked(Size size) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: Column(
        children: [
          _TopBar(
            now: _now,
            weather: _weather,
            hubName: widget.hubName,
            night: _night,
            awake: _awake,
            wakeSupported: _wakeSupported,
            compact: true,
            stacked: true,
            onNight: _toggleNight,
            onAwake: _toggleAwake,
            onOpenLoveHub: () => _openLoveHub(),
            onOpenDashboard: () => _openLoveHub(dashboard: true),
          ),
          const SizedBox(height: 10),
          SizedBox(height: 360, child: _agendaPanel(compact: true)),
          const SizedBox(height: 10),
          SizedBox(
            height: 420,
            child: _SpotifyPanel(service: _spotify, compact: true),
          ),
          const SizedBox(height: 10),
          SizedBox(height: 440, child: _rightPanel(compact: true)),
        ],
      ),
    );
  }

  /// Third panel: Sonos (live, per-user) with a small switch to the Hive
  /// demo while Hive is not connected.
  Widget _rightPanel({required bool compact}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: _showHive
              ? _HivePanel(service: _hive, compact: compact)
              : SonosPanel(service: _sonos, compact: compact),
        ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            key: const Key('kiosk-toggle-hive'),
            onPressed: () => setState(() => _showHive = !_showHive),
            style: TextButton.styleFrom(
              foregroundColor: DashboardTheme.inkMuted,
              visualDensity: VisualDensity.compact,
            ),
            child: Text(_showHive ? 'Show Sonos' : 'Show Hive demo'),
          ),
        ),
      ],
    );
  }

  Widget _agendaPanel({required bool compact}) {
    return StreamBuilder<List<KioskEvent>>(
      stream: widget.events,
      builder: (context, snap) {
        final agenda = KioskAgenda.build(snap.data ?? const [], _now);
        return _AgendaPanel(
          agenda: agenda,
          loading: snap.connectionState == ConnectionState.waiting,
          error: snap.hasError,
          now: _now,
          compact: compact,
        );
      },
    );
  }
}

class _GlassPanel extends StatelessWidget {
  const _GlassPanel({required this.tint, required this.child, this.padding});

  final Color tint;
  final Widget child;
  final EdgeInsets? padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding ?? const EdgeInsets.all(12),
      decoration: DashboardTheme.glassCard(tint: tint),
      child: child,
    );
  }
}

class _PanelHeader extends StatelessWidget {
  const _PanelHeader({
    required this.icon,
    required this.label,
    required this.tint,
    this.trailing,
  });

  final IconData icon;
  final String label;
  final Color tint;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, color: tint, size: 18),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: tint,
              fontSize: 13,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.4,
            ),
          ),
        ),
        if (trailing != null) trailing!,
      ],
    );
  }
}

class _DemoBadge extends StatelessWidget {
  const _DemoBadge({required this.tint});

  final Color tint;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: DashboardTheme.fade(tint, 0.16),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: DashboardTheme.fade(tint, 0.5)),
      ),
      child: Text(
        'PREVIEW / DEMO',
        style: TextStyle(
          color: tint,
          fontSize: 9.5,
          fontWeight: FontWeight.w800,
          letterSpacing: 0.8,
        ),
      ),
    );
  }
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({
    super.key,
    required this.icon,
    required this.onTap,
    required this.tooltip,
    this.size = 48,
    this.filled = false,
    this.color = Colors.white,
    this.active = false,
  });

  final IconData icon;
  final VoidCallback onTap;
  final String tooltip;
  final double size;
  final bool filled;
  final Color color;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: filled
            ? color
            : Colors.white.withValues(alpha: active ? 0.18 : 0.07),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: size,
            height: size,
            child: Icon(
              icon,
              size: size * 0.52,
              color: filled ? Colors.black : (active ? color : Colors.white),
            ),
          ),
        ),
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.now,
    required this.weather,
    required this.hubName,
    required this.night,
    required this.awake,
    required this.wakeSupported,
    required this.compact,
    required this.onNight,
    required this.onAwake,
    required this.onOpenLoveHub,
    required this.onOpenDashboard,
    this.stacked = false,
  });

  final DateTime now;
  final FeedWeather? weather;
  final String hubName;
  final bool night;
  final bool awake;
  final bool wakeSupported;
  final bool compact;
  final bool stacked;
  final VoidCallback onNight;
  final VoidCallback onAwake;
  final VoidCallback onOpenLoveHub;
  final VoidCallback onOpenDashboard;

  String _temp(double? v) => v == null ? '–' : '${v.round()}°';

  @override
  Widget build(BuildContext context) {
    final clock = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Text(
          DateFormat('HH:mm').format(now),
          key: const Key('kiosk-clock'),
          style: TextStyle(
            color: Colors.white,
            fontSize: compact ? 34 : 46,
            fontWeight: FontWeight.w300,
            height: 1,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(width: 10),
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              DateFormat('EEEE d MMMM').format(now),
              style: TextStyle(
                color: Colors.white,
                fontSize: compact ? 14 : 17,
                fontWeight: FontWeight.w600,
              ),
            ),
            Text(
              hubName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: DashboardTheme.accent,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ],
    );

    final w = weather;
    final weatherChip = w == null
        ? const SizedBox.shrink()
        : Container(
            key: const Key('kiosk-weather'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: DashboardTheme.fade(DashboardTheme.weather, 0.12),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: DashboardTheme.fade(DashboardTheme.weather, 0.3),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  w.rainChance >= 50
                      ? Icons.water_drop_rounded
                      : Icons.wb_cloudy_rounded,
                  color: DashboardTheme.weather,
                  size: 18,
                ),
                const SizedBox(width: 6),
                Text(
                  '${w.city} ${_temp(w.tempNow)}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '${_temp(w.todayMax)} / ${_temp(w.todayMin)}'
                  '${w.rainChance > 0 ? ' · ${w.rainChance}% rain' : ''}',
                  style: const TextStyle(
                    color: DashboardTheme.inkMuted,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          );

    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _RoundButton(
          key: const Key('kiosk-night-toggle'),
          icon: night ? Icons.dark_mode_rounded : Icons.dark_mode_outlined,
          tooltip: night ? 'Night mode on' : 'Night / dim mode',
          onTap: onNight,
          active: night,
          color: DashboardTheme.rota,
        ),
        const SizedBox(width: 6),
        _RoundButton(
          key: const Key('kiosk-awake-toggle'),
          icon: awake ? Icons.light_mode_rounded : Icons.light_mode_outlined,
          tooltip: awake ? 'Screen kept awake' : 'Keep screen awake',
          onTap: onAwake,
          active: awake,
          color: DashboardTheme.tasks,
        ),
        const SizedBox(width: 6),
        _RoundButton(
          key: const Key('kiosk-open-dashboard'),
          icon: Icons.dashboard_customize_rounded,
          tooltip: 'Open dashboard',
          onTap: onOpenDashboard,
          color: DashboardTheme.accent,
        ),
        const SizedBox(width: 6),
        Tooltip(
          message: 'Back to LoveHub',
          child: Material(
            key: const Key('kiosk-open-lovehub'),
            color: Colors.white.withValues(alpha: 0.07),
            borderRadius: BorderRadius.circular(24),
            child: InkWell(
              borderRadius: BorderRadius.circular(24),
              onTap: onOpenLoveHub,
              child: const SizedBox(
                height: 48,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.arrow_back_rounded,
                        size: 20,
                        color: Colors.white70,
                      ),
                      SizedBox(width: 4),
                      Text(
                        'Exit',
                        style: TextStyle(
                          color: Colors.white70,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );

    if (stacked) {
      return Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: FittedBox(fit: BoxFit.scaleDown, child: clock),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: FittedBox(fit: BoxFit.scaleDown, child: weatherChip),
                ),
              ),
              actions,
            ],
          ),
        ],
      );
    }
    return SizedBox(
      height: compact ? 52 : 64,
      child: Row(
        children: [
          clock,
          const SizedBox(width: 16),
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: FittedBox(fit: BoxFit.scaleDown, child: weatherChip),
            ),
          ),
          actions,
        ],
      ),
    );
  }
}

class _AgendaPanel extends StatelessWidget {
  const _AgendaPanel({
    required this.agenda,
    required this.loading,
    required this.error,
    required this.now,
    required this.compact,
  });

  final KioskAgenda agenda;
  final bool loading;
  final bool error;
  final DateTime now;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    if (error) {
      children.add(const _EmptyLine('Could not load events.'));
    } else if (loading) {
      children.add(const _EmptyLine('Loading events…'));
    } else if (agenda.today.isEmpty) {
      children.add(const _EmptyLine('Nothing on today'));
    } else {
      for (final e in agenda.today) {
        children.add(_EventRow(event: e, now: now, showDay: false));
      }
    }
    if (!loading && !error) {
      children.add(
        const Padding(
          padding: EdgeInsets.only(top: 8, bottom: 4),
          child: Text(
            'COMING UP',
            style: TextStyle(
              color: DashboardTheme.inkFaint,
              fontSize: 11,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.4,
            ),
          ),
        ),
      );
      if (agenda.upcoming.isEmpty) {
        children.add(const _EmptyLine('Nothing in the next week'));
      } else {
        for (final e in agenda.upcoming.take(8)) {
          children.add(_EventRow(event: e, now: now, showDay: true));
        }
      }
    }
    return _GlassPanel(
      tint: DashboardTheme.schedule,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _PanelHeader(
            icon: Icons.today_rounded,
            label: 'TODAY & SHIFTS',
            tint: DashboardTheme.schedule,
            trailing: Text(
              '${agenda.today.length}',
              style: const TextStyle(
                color: DashboardTheme.inkMuted,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: ListView(
              key: const Key('kiosk-agenda'),
              padding: EdgeInsets.zero,
              children: children,
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyLine extends StatelessWidget {
  const _EmptyLine(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Text(
        text,
        style: const TextStyle(color: DashboardTheme.inkFaint, fontSize: 14),
      ),
    );
  }
}

class _EventRow extends StatelessWidget {
  const _EventRow({
    required this.event,
    required this.now,
    required this.showDay,
  });

  final KioskEvent event;
  final DateTime now;
  final bool showDay;

  @override
  Widget build(BuildContext context) {
    final tint = event.isShift ? DashboardTheme.rota : DashboardTheme.schedule;
    final time = event.allDay
        ? 'All day'
        : DateFormat('HH:mm').format(event.start);
    final day = showDay ? DateFormat('EEE d').format(event.start) : null;
    final muted = event.tentative;
    return Opacity(
      opacity: muted ? 0.7 : 1,
      child: Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: DashboardTheme.fade(tint, 0.10),
          borderRadius: BorderRadius.circular(DashboardTheme.radiusSm),
          border: Border(left: BorderSide(color: tint, width: 3)),
        ),
        child: Row(
          children: [
            SizedBox(
              width: showDay ? 50 : 44,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (day != null)
                    Text(
                      day,
                      style: const TextStyle(
                        color: DashboardTheme.inkMuted,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  Text(
                    time,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                event.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  fontStyle: muted ? FontStyle.italic : FontStyle.normal,
                ),
              ),
            ),
            if (event.isShift)
              const Padding(
                padding: EdgeInsets.only(left: 4),
                child: Icon(
                  Icons.work_outline_rounded,
                  size: 15,
                  color: DashboardTheme.rota,
                ),
              ),
            const SizedBox(width: 4),
            Tooltip(
              message: muted ? 'Tentative' : 'Confirmed',
              child: Icon(
                muted ? Icons.help_outline_rounded : Icons.check_circle_rounded,
                key: Key(muted ? 'kiosk-tentative' : 'kiosk-confirmed'),
                size: 16,
                color: muted ? DashboardTheme.tasks : DashboardTheme.shopping,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _mmss(Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

class _SpotifyPanel extends StatelessWidget {
  const _SpotifyPanel({required this.service, required this.compact});

  final SpotifyKioskService service;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<SpotifyPlaybackState>(
      stream: service.changes,
      initialData: service.state,
      builder: (context, snap) {
        final s = snap.data ?? service.state;
        return _GlassPanel(
          tint: _spotifyGreen,
          padding: EdgeInsets.all(compact ? 10 : 14),
          child: LayoutBuilder(
            builder: (context, box) => FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: box.maxWidth,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _PanelHeader(
                      icon: Icons.music_note_rounded,
                      label: 'SPOTIFY HOUSE',
                      tint: _spotifyGreen,
                      trailing: service.isDemo
                          ? const _DemoBadge(tint: _spotifyGreen)
                          : null,
                    ),
                    if (!service.isDemo) ...[
                      const SizedBox(height: 6),
                      _SpotifyAccountBar(service: service, state: s),
                    ],
                    SizedBox(height: compact ? 6 : 10),
                    if (!service.isDemo && !s.connected)
                      _spotifyUnlinked(s)
                    else ...[
                      _nowPlaying(s),
                      const SizedBox(height: 6),
                      _progress(s),
                    SizedBox(height: compact ? 4 : 8),
                    _transport(s),
                    _volume(s),
                    _deviceRow(context, s),
                    const SizedBox(height: 4),
                    _presets(),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }


  Widget _spotifyUnlinked(SpotifyPlaybackState s) {
    final link = s.link;
    final account = link?.accountDisplayName ?? link?.accountName;
    String text;
    if (s.reason == 'not_allowlisted') {
      text = spotifyNotAllowlistedMessage;
    } else if (s.reason == 'reconnect') {
      text = 'Spotify needs reconnecting.';
    } else if (link != null && !link.accountLinked && link.accountUid != null && link.accountUid != link.meUid) {
      text = '${account ?? 'That person'} has not linked Spotify yet.';
    } else if (s.message != null && s.reason == 'error') {
      text = s.message!;
    } else {
      text = 'Link your Spotify to control the house music from here.';
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Column(
        children: [
          const Icon(Icons.music_off_rounded, color: _spotifyGreen, size: 36),
          const SizedBox(height: 8),
          Text(
            text,
            key: const Key('kiosk-spotify-status'),
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white, fontSize: 14),
          ),
        ],
      ),
    );
  }

  Widget _nowPlaying(SpotifyPlaybackState s) {
    final t = s.track;
    final art = compact ? 52.0 : 72.0;
    return Row(
      children: [
        Container(
          width: art,
          height: art,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(t?.artColor ?? 0xFF7C4DFF), Colors.black],
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: t?.artUrl != null
              ? Image.network(
                  t!.artUrl!,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) =>
                      const Icon(Icons.album_rounded, color: Colors.white70),
                )
              : const Icon(
                  Icons.album_rounded,
                  color: Colors.white70,
                  size: 30,
                ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                t?.title ?? 'Nothing playing',
                key: const Key('kiosk-spotify-title'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: compact ? 16 : 19,
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text(
                t == null ? '' : t.artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: DashboardTheme.inkMuted,
                  fontSize: 13,
                ),
              ),
              if (!compact && t != null)
                Text(
                  t.album,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: DashboardTheme.inkFaint,
                    fontSize: 12,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _progress(SpotifyPlaybackState s) {
    final total = s.track?.duration ?? Duration.zero;
    final value = total.inMilliseconds == 0
        ? 0.0
        : (s.position.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0);
    return Column(
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: value,
            minHeight: 4,
            backgroundColor: Colors.white.withValues(alpha: 0.12),
            color: _spotifyGreen,
          ),
        ),
        const SizedBox(height: 2),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              _mmss(s.position),
              style: const TextStyle(
                color: DashboardTheme.inkFaint,
                fontSize: 11,
              ),
            ),
            Text(
              _mmss(total),
              style: const TextStyle(
                color: DashboardTheme.inkFaint,
                fontSize: 11,
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _transport(SpotifyPlaybackState s) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _RoundButton(
          key: const Key('kiosk-spotify-prev'),
          icon: Icons.skip_previous_rounded,
          tooltip: 'Previous',
          onTap: service.previous,
        ),
        const SizedBox(width: 14),
        _RoundButton(
          key: const Key('kiosk-spotify-play'),
          icon: s.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
          tooltip: s.isPlaying ? 'Pause' : 'Play',
          onTap: s.isPlaying ? service.pause : service.play,
          size: 58,
          filled: true,
          color: _spotifyGreen,
        ),
        const SizedBox(width: 14),
        _RoundButton(
          key: const Key('kiosk-spotify-next'),
          icon: Icons.skip_next_rounded,
          tooltip: 'Next',
          onTap: service.next,
        ),
      ],
    );
  }

  Widget _volume(SpotifyPlaybackState s) {
    return Row(
      children: [
        Icon(
          s.volumePercent == 0
              ? Icons.volume_off_rounded
              : Icons.volume_down_rounded,
          color: DashboardTheme.inkMuted,
          size: 20,
        ),
        Expanded(
          child: SliderTheme(
            data: const SliderThemeData(
              trackHeight: 4,
              thumbShape: RoundSliderThumbShape(enabledThumbRadius: 10),
              overlayShape: RoundSliderOverlayShape(overlayRadius: 22),
            ),
            child: Slider(
              key: const Key('kiosk-spotify-volume'),
              value: s.volumePercent.toDouble().clamp(0, 100),
              min: 0,
              max: 100,
              activeColor: _spotifyGreen,
              inactiveColor: Colors.white.withValues(alpha: 0.14),
              onChanged: (v) => service.setVolume(v.round()),
            ),
          ),
        ),
        SizedBox(
          width: 36,
          child: Text(
            '${s.volumePercent}%',
            textAlign: TextAlign.right,
            style: const TextStyle(
              color: DashboardTheme.inkMuted,
              fontSize: 12,
            ),
          ),
        ),
      ],
    );
  }

  Widget _deviceRow(BuildContext context, SpotifyPlaybackState s) {
    final active = s.activeDevice;
    return Material(
      color: Colors.white.withValues(alpha: 0.06),
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        key: const Key('kiosk-spotify-devices'),
        borderRadius: BorderRadius.circular(12),
        onTap: () => _pickDevice(context, s),
        child: Container(
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(
            children: [
              const Icon(
                Icons.speaker_group_rounded,
                color: _spotifyGreen,
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  active == null
                      ? 'Choose a speaker'
                      : 'Playing on ${active.name}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const Icon(
                Icons.expand_more_rounded,
                color: DashboardTheme.inkMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickDevice(BuildContext context, SpotifyPlaybackState s) async {
    final id = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: DashboardTheme.surface,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text(
                'Spotify Connect speakers',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            for (final d in s.devices)
              ListTile(
                key: Key('kiosk-device-${d.id}'),
                leading: Icon(
                  d.type == 'Smartphone'
                      ? Icons.smartphone_rounded
                      : Icons.speaker_rounded,
                  color: d.isActive ? _spotifyGreen : Colors.white70,
                ),
                title: Text(
                  d.name,
                  style: const TextStyle(color: Colors.white),
                ),
                subtitle: Text(
                  d.type,
                  style: const TextStyle(color: DashboardTheme.inkMuted),
                ),
                trailing: d.isActive
                    ? const Icon(Icons.equalizer_rounded, color: _spotifyGreen)
                    : null,
                onTap: () => Navigator.pop(ctx, d.id),
              ),
          ],
        ),
      ),
    );
    if (id != null) await service.transferTo(id);
  }

  Widget _presets() {
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final p in SpotifyPreset.values)
          _PresetChip(
            key: Key('kiosk-preset-${p.name}'),
            label: p.label,
            tint: _spotifyGreen,
            onTap: () => service.applyPreset(p),
          ),
      ],
    );
  }
}

class _PresetChip extends StatelessWidget {
  const _PresetChip({
    super.key,
    required this.label,
    required this.tint,
    required this.onTap,
    this.selected = false,
  });

  final String label;
  final Color tint;
  final VoidCallback onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected
          ? DashboardTheme.fade(tint, 0.32)
          : Colors.white.withValues(alpha: 0.06),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 36),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: DashboardTheme.fade(tint, selected ? 0.8 : 0.3),
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? Colors.white : DashboardTheme.inkMuted,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ),
    );
  }
}

class _HivePanel extends StatelessWidget {
  const _HivePanel({required this.service, required this.compact});

  final HiveKioskService service;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<HiveHomeState>(
      stream: service.changes,
      initialData: service.state,
      builder: (context, snap) {
        final s = snap.data ?? service.state;
        return _GlassPanel(
          tint: _hiveOrange,
          padding: EdgeInsets.all(compact ? 10 : 14),
          child: LayoutBuilder(
            builder: (context, box) => FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: box.maxWidth,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _PanelHeader(
                      icon: Icons.thermostat_rounded,
                      label: 'HIVE HEATING',
                      tint: _hiveOrange,
                      trailing: service.isDemo
                          ? const _DemoBadge(tint: _hiveOrange)
                          : null,
                    ),
                    SizedBox(height: compact ? 4 : 8),
                    _temps(s),
                    SizedBox(height: compact ? 6 : 10),
                    _modes(s),
                    SizedBox(height: compact ? 6 : 10),
                    _hotWater(s),
                    const SizedBox(height: 8),
                    const Text(
                      'HOME',
                      style: TextStyle(
                        color: DashboardTheme.inkFaint,
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 1.4,
                      ),
                    ),
                    const SizedBox(height: 4),
                    _devices(s),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _temps(HiveHomeState s) {
    final status = s.mode == HiveHeatingMode.off
        ? 'Heating off'
        : (s.heatingOn ? 'Heating' : 'Idle');
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'INSIDE',
                style: TextStyle(
                  color: DashboardTheme.inkFaint,
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.2,
                ),
              ),
              Text(
                '${s.currentTemp.toStringAsFixed(1)}°',
                key: const Key('kiosk-hive-current'),
                style: TextStyle(
                  color: Colors.white,
                  fontSize: compact ? 28 : 36,
                  fontWeight: FontWeight.w300,
                  height: 1.05,
                ),
              ),
              Text(
                status,
                style: TextStyle(
                  color: s.heatingOn ? _hiveOrange : DashboardTheme.inkMuted,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
        _RoundButton(
          key: const Key('kiosk-hive-minus'),
          icon: Icons.remove_rounded,
          tooltip: 'Lower target by 0.5°',
          onTap: () => service.adjustTarget(-0.5),
        ),
        SizedBox(
          width: compact ? 70 : 84,
          child: Column(
            children: [
              const Text(
                'TARGET',
                style: TextStyle(
                  color: DashboardTheme.inkFaint,
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.2,
                ),
              ),
              Text(
                '${s.targetTemp.toStringAsFixed(1)}°',
                key: const Key('kiosk-hive-target'),
                style: TextStyle(
                  color: _hiveOrange,
                  fontSize: compact ? 26 : 32,
                  fontWeight: FontWeight.w700,
                  height: 1.05,
                ),
              ),
            ],
          ),
        ),
        _RoundButton(
          key: const Key('kiosk-hive-plus'),
          icon: Icons.add_rounded,
          tooltip: 'Raise target by 0.5°',
          onTap: () => service.adjustTarget(0.5),
        ),
      ],
    );
  }

  Widget _modes(HiveHomeState s) {
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final m in HiveHeatingMode.values)
          _PresetChip(
            key: Key('kiosk-hive-mode-${m.name}'),
            label: m.label,
            tint: _hiveOrange,
            selected: s.mode == m,
            onTap: () => service.setMode(m),
          ),
      ],
    );
  }

  Widget _hotWater(HiveHomeState s) {
    final label = s.hotWaterBoost
        ? 'Hot water boost on'
        : (s.hotWaterOn ? 'Hot water on' : 'Hot water off');
    return Row(
      children: [
        Expanded(
          child: Material(
            color: Colors.white.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              key: const Key('kiosk-hive-hotwater'),
              borderRadius: BorderRadius.circular(12),
              onTap: () => service.setHotWater(on: !s.hotWaterOn),
              child: Container(
                constraints: const BoxConstraints(minHeight: 44),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Row(
                  children: [
                    Icon(
                      Icons.water_drop_rounded,
                      size: 18,
                      color: s.hotWaterOn
                          ? DashboardTheme.weather
                          : DashboardTheme.inkFaint,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        _PresetChip(
          key: const Key('kiosk-hive-hw-boost'),
          label: 'Boost',
          tint: DashboardTheme.weather,
          selected: s.hotWaterBoost,
          onTap: () => service.setHotWater(boost: !s.hotWaterBoost),
        ),
      ],
    );
  }

  Widget _devices(HiveHomeState s) {
    final tiles = <Widget>[
      for (final d in s.devices)
        Material(
          color: d.isOn
              ? DashboardTheme.fade(_hiveOrange, 0.22)
              : Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            key: Key('kiosk-hive-device-${d.id}'),
            borderRadius: BorderRadius.circular(12),
            onTap: d.readOnly ? null : () => service.setDevice(d.id, !d.isOn),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: [
                  Icon(
                    switch (d.kind) {
                      'light' => Icons.lightbulb_rounded,
                      'sensor' => Icons.sensor_door_rounded,
                      _ => Icons.power_rounded,
                    },
                    size: 18,
                    color: d.isOn ? _hiveOrange : DashboardTheme.inkMuted,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          d.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          d.detail ?? (d.isOn ? 'On' : 'Off'),
                          style: const TextStyle(
                            color: DashboardTheme.inkMuted,
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
    ];
    Widget tile(int i) => i < tiles.length
        ? SizedBox(height: 48, child: tiles[i])
        : const SizedBox.shrink();
    return Column(
      children: [
        for (var row = 0; row * 2 < tiles.length; row++) ...[
          if (row > 0) const SizedBox(height: 6),
          Row(
            children: [
              Expanded(child: tile(row * 2)),
              const SizedBox(width: 6),
              Expanded(child: tile(row * 2 + 1)),
            ],
          ),
        ],
      ],
    );
  }
}

/// Link / unlink / account picker for the live per-user Spotify panel.
class _SpotifyAccountBar extends StatefulWidget {
  const _SpotifyAccountBar({required this.service, required this.state});

  final SpotifyKioskService service;
  final SpotifyPlaybackState state;

  @override
  State<_SpotifyAccountBar> createState() => _SpotifyAccountBarState();
}

class _SpotifyAccountBarState extends State<_SpotifyAccountBar>
    with WidgetsBindingObserver {
  bool _working = false;

  ProxySpotifyKioskService? get _proxy =>
      widget.service is ProxySpotifyKioskService
      ? widget.service as ProxySpotifyKioskService
      : null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Coming back from the Spotify tab: pick up the new link straight away.
    if (state == AppLifecycleState.resumed) widget.service.refresh();
  }

  Future<void> _link() async {
    final proxy = _proxy;
    if (proxy == null) return;
    setState(() => _working = true);
    final url = await proxy.startLink();
    if (!mounted) return;
    setState(() => _working = false);
    if (url == null) return;
    final opened = openKioskLinkPage(url);
    if (!opened && mounted) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Link Spotify'),
          content: SelectableText(url),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Close'),
            ),
          ],
        ),
      );
    }
    if (mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text(
            'Finish signing in to Spotify in the new tab, then come back here.',
          ),
        ),
      );
    }
  }

  Future<void> _unlink() async {
    final proxy = _proxy;
    if (proxy == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Unlink your Spotify?'),
        content: const Text(
          'This removes your own Spotify link from LoveHub. '
          'You can link it again at any time.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Unlink'),
          ),
        ],
      ),
    );
    if (ok == true) await proxy.unlinkMine();
  }

  Future<void> _pickAccount() async {
    final proxy = _proxy;
    final link = widget.state.link;
    if (proxy == null || link == null) return;
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: DashboardTheme.surface,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text(
                'Which Spotify account should the kiosk use?',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            ListTile(
              key: const Key('kiosk-spotify-account-default'),
              leading: Icon(
                link.selectedUid == null
                    ? Icons.radio_button_checked
                    : Icons.radio_button_off,
                color: _spotifyGreen,
              ),
              title: const Text(
                'Whoever is signed in on the kiosk',
                style: TextStyle(color: Colors.white),
              ),
              onTap: () => Navigator.pop(ctx, ''),
            ),
            for (final m in link.members)
              ListTile(
                key: Key('kiosk-spotify-account-${m.uid}'),
                leading: Icon(
                  link.selectedUid == m.uid
                      ? Icons.radio_button_checked
                      : Icons.radio_button_off,
                  color: _spotifyGreen,
                ),
                title: Text(
                  m.name,
                  style: const TextStyle(color: Colors.white),
                ),
                subtitle: Text(
                  m.linked
                      ? 'Linked${m.spotifyDisplayName == null ? '' : ' as ${m.spotifyDisplayName}'}'
                      : 'Not linked yet',
                  style: const TextStyle(color: DashboardTheme.inkMuted),
                ),
                onTap: () => Navigator.pop(ctx, m.uid),
              ),
          ],
        ),
      ),
    );
    if (choice == null) return;
    await proxy.selectAccount(choice.isEmpty ? null : choice);
  }

  @override
  Widget build(BuildContext context) {
    final link = widget.state.link;
    final meLinked = link?.meLinked ?? false;
    final accountLabel = link == null
        ? null
        : (link.accountDisplayName ?? link.accountName);
    final using = link == null
        ? ''
        : link.selectedUid == null
        ? 'Using the signed-in account'
        : 'Kiosk uses ${link.accountName ?? 'a hub member'}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                meLinked
                    ? 'Your Spotify: ${link?.meDisplayName ?? 'linked'}'
                    : 'Your Spotify: not linked',
                key: const Key('kiosk-spotify-me'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: DashboardTheme.inkMuted,
                  fontSize: 12,
                ),
              ),
            ),
            if (!meLinked)
              TextButton(
                key: const Key('kiosk-spotify-link'),
                onPressed: _working ? null : _link,
                style: TextButton.styleFrom(foregroundColor: _spotifyGreen),
                child: const Text('Link my Spotify'),
              )
            else
              TextButton(
                key: const Key('kiosk-spotify-unlink'),
                onPressed: _unlink,
                style: TextButton.styleFrom(
                  foregroundColor: DashboardTheme.inkMuted,
                ),
                child: const Text('Unlink'),
              ),
            if (meLinked && widget.state.reason == 'reconnect')
              TextButton(
                onPressed: _working ? null : _link,
                style: TextButton.styleFrom(foregroundColor: _spotifyGreen),
                child: const Text('Relink'),
              ),
          ],
        ),
        if (link != null && link.members.isNotEmpty)
          InkWell(
            key: const Key('kiosk-spotify-account-picker'),
            onTap: _pickAccount,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  const Icon(
                    Icons.switch_account_rounded,
                    size: 16,
                    color: _spotifyGreen,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      accountLabel == null || accountLabel.isEmpty
                          ? using
                          : '$using · $accountLabel',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: DashboardTheme.inkMuted,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  const Icon(
                    Icons.expand_more_rounded,
                    size: 16,
                    color: DashboardTheme.inkMuted,
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
