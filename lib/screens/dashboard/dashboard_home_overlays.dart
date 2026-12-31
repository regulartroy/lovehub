import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../kiosk/dashboard_takeover.dart';
import '../../kiosk/kiosk_media_state.dart';
import '../../kiosk/hive_kiosk_service.dart';
import '../../kiosk/hive_panel.dart';
import '../../kiosk/thermostat_dial.dart';
import '../../kiosk/spotify_kiosk_service.dart';
import '../../widgets/dashboard/dashboard_theme.dart';
import '../kiosk/kiosk_media_controls.dart';

const _spotifyGreen = Color(0xFF1ED760);
const _hiveOrange = Color(0xFFFFB74D);

String spotifyTrackKey(SpotifyTrack? t) => t == null
    ? ''
    : '${t.title}|${t.artist}|${t.album}|${t.duration.inMilliseconds}';

/// Heating snapshot the dashboard needs for the temperature takeover.
/// Filled in from the Hive service once Hive is wired.
class DashboardHeatingSnapshot {
  const DashboardHeatingSnapshot({
    required this.connected,
    required this.currentTemp,
    required this.targetTemp,
    required this.mode,
    required this.heatingOn,
    required this.boostActive,
  });

  final bool connected;
  final double currentTemp;
  final double targetTemp;
  final String mode;
  final bool heatingOn;
  final bool boostActive;

  /// Target, mode and boost only: current temperature drift is ignored.
  String get signature =>
      '${targetTemp.toStringAsFixed(1)}|$mode|${boostActive ? 'boost' : '-'}';
}

/// Source of heating state for the dashboard. Null until Hive is wired.
abstract class DashboardHeatingSource {
  DashboardHeatingSnapshot get snapshot;
  Stream<DashboardHeatingSnapshot> get changes;
  Future<void> adjustTarget(double delta);
  void dispose();
}

/// Owns the Spotify and heating takeover state for the dashboard.
class DashboardHomeController extends ChangeNotifier {
  DashboardHomeController({
    required this.spotify,
    this.heating,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    _spotifySub = spotify.changes.listen((_) => _onSpotify());
    _onSpotify();
    final h = heating;
    if (h != null) {
      _heatingSub = h.changes.listen((_) => _onHeating());
      _onHeating();
    }
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _schedule());
  }

  final SpotifyKioskService spotify;
  final DashboardHeatingSource? heating;
  final DateTime Function() _clock;
  final spotifyLogic = SpotifyTakeoverLogic();
  final heatingLogic = HeatingTakeoverLogic();

  StreamSubscription<SpotifyPlaybackState>? _spotifySub;
  StreamSubscription<DashboardHeatingSnapshot>? _heatingSub;
  Timer? _ticker;
  Timer? _deadline;

  DateTime get now => _clock();
  SpotifyPlaybackState get spotifyState => spotify.state;
  DashboardHeatingSnapshot? get heatingState => heating?.snapshot;

  TakeoverPhase get spotifyPhase => spotifyLogic.phase(now);
  TakeoverPhase get heatingPhase => heatingLogic.phase(now);

  void _onSpotify() {
    final s = spotify.state;
    final t = s.track;
    spotifyLogic.update(
      playing: s.connected && s.isPlaying,
      trackKey: t == null ? null : spotifyTrackKey(t),
      now: now,
    );
    _schedule();
  }

  void _onHeating() {
    final h = heating?.snapshot;
    heatingLogic.update(
      connected: h?.connected ?? false,
      signature: h?.signature,
      now: now,
    );
    _schedule();
  }

  void _schedule() {
    notifyListeners();
    _deadline?.cancel();
    final n = now;
    final deadlines = [
      spotifyLogic.nextDeadline(),
      heatingLogic.nextDeadline(),
    ].whereType<DateTime>().where((d) => d.isAfter(n)).toList()..sort();
    if (deadlines.isEmpty) return;
    _deadline = Timer(deadlines.first.difference(n), _schedule);
  }

  void openSpotify() {
    spotifyLogic.openManually(now);
    _schedule();
  }

  void minimiseSpotify() {
    spotifyLogic.minimise(now);
    _schedule();
  }

  void openHeating() {
    heatingLogic.openManually(now);
    _schedule();
  }

  void minimiseHeating() {
    heatingLogic.minimise(now);
    _schedule();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _deadline?.cancel();
    _spotifySub?.cancel();
    _heatingSub?.cancel();
    super.dispose();
  }
}

String _mmss(Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

Widget _art(SpotifyTrack? t, double size, double radius) {
  return Container(
    width: size,
    height: size,
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(radius),
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(t?.artColor ?? 0xFF7C4DFF), Colors.black],
      ),
    ),
    child: t?.artUrl != null
        ? Image.network(
            t!.artUrl!,
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => Icon(
              Icons.album_rounded,
              color: Colors.white70,
              size: size / 3,
            ),
          )
        : Icon(Icons.album_rounded, color: Colors.white70, size: size / 3),
  );
}

/// Full-screen Spotify now-playing overlay.
class SpotifyTakeoverOverlay extends StatelessWidget {
  const SpotifyTakeoverOverlay({
    super.key,
    required this.service,
    required this.state,
    required this.onMinimise,
  });

  final SpotifyKioskService service;
  final SpotifyPlaybackState state;
  final VoidCallback onMinimise;

  @override
  Widget build(BuildContext context) {
    final t = state.track;
    final total = t?.duration ?? Duration.zero;
    final value = total.inMilliseconds == 0
        ? 0.0
        : (state.position.inMilliseconds / total.inMilliseconds).clamp(
            0.0,
            1.0,
          );
    final live = service;
    final size = MediaQuery.sizeOf(context);
    final artSize = (size.shortestSide * 0.62).clamp(160.0, 420.0);
    return Material(
      key: const Key('dashboard-spotify-overlay'),
      color: Colors.black.withValues(alpha: 0.92),
      child: SafeArea(
        child: Stack(
          children: [
            Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(28, 56, 28, 24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 520),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _art(t, artSize, 24),
                      const SizedBox(height: 24),
                      Text(
                        t?.title ?? 'Nothing playing',
                        key: const Key('dashboard-spotify-title'),
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 28,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        t?.artist ?? '',
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: DashboardTheme.inkMuted,
                          fontSize: 18,
                        ),
                      ),
                      const SizedBox(height: 18),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(
                          value: value,
                          minHeight: 5,
                          backgroundColor: Colors.white.withValues(alpha: 0.12),
                          color: _spotifyGreen,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            _mmss(state.position),
                            style: const TextStyle(
                              color: DashboardTheme.inkFaint,
                              fontSize: 12,
                            ),
                          ),
                          Text(
                            _mmss(total),
                            style: const TextStyle(
                              color: DashboardTheme.inkFaint,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          IconButton(
                            key: const Key('dashboard-spotify-prev'),
                            tooltip: 'Previous',
                            iconSize: 44,
                            color: Colors.white,
                            icon: const Icon(Icons.skip_previous_rounded),
                            onPressed: service.previous,
                          ),
                          const SizedBox(width: 18),
                          IconButton.filled(
                            key: const Key('dashboard-spotify-play'),
                            tooltip: state.isPlaying ? 'Pause' : 'Play',
                            iconSize: 52,
                            style: IconButton.styleFrom(
                              backgroundColor: _spotifyGreen,
                              foregroundColor: Colors.black,
                            ),
                            icon: Icon(
                              state.isPlaying
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                            ),
                            onPressed: state.isPlaying
                                ? service.pause
                                : service.play,
                          ),
                          const SizedBox(width: 18),
                          IconButton(
                            key: const Key('dashboard-spotify-next'),
                            tooltip: 'Next',
                            iconSize: 44,
                            color: Colors.white,
                            icon: const Icon(Icons.skip_next_rounded),
                            onPressed: service.next,
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      KioskVolumeSlider(
                        sliderKey: const Key('dashboard-spotify-volume'),
                        value: state.volumePercent,
                        enabled: state.supportsVolume,
                        disabledMessage: spotifyVolumeDisabledMessage,
                        themed: true,
                        activeColor: _spotifyGreen,
                        onStart: () {
                          if (live is ProxySpotifyKioskService) {
                            live.startVolumeDrag();
                          }
                        },
                        onPreview: (v) {
                          if (live is ProxySpotifyKioskService) {
                            live.previewVolume(v);
                          }
                        },
                        onCommit: (v) => unawaited(live.setVolume(v)),
                      ),
                      if (state.activeDeviceName != null)
                        Text(
                          'Playing on ${state.activeDeviceName}',
                          style: const TextStyle(
                            color: DashboardTheme.inkFaint,
                            fontSize: 13,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            Positioned(
              top: 8,
              right: 8,
              child: IconButton(
                key: const Key('dashboard-spotify-minimise'),
                tooltip: 'Minimise',
                iconSize: 30,
                color: Colors.white70,
                icon: const Icon(Icons.keyboard_arrow_down_rounded),
                onPressed: onMinimise,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Slim now-playing bar at the bottom of the dashboard.
class SpotifyMiniBar extends StatelessWidget {
  const SpotifyMiniBar({
    super.key,
    required this.service,
    required this.state,
    required this.onOpen,
  });

  final SpotifyKioskService service;
  final SpotifyPlaybackState state;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final t = state.track;
    return Material(
      key: const Key('dashboard-spotify-mini'),
      color: const Color(0xE6121218),
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpen,
        child: Container(
          height: 60,
          padding: const EdgeInsets.fromLTRB(8, 6, 6, 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: Colors.white12),
          ),
          child: Row(
            children: [
              _art(t, 46, 10),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t?.title ?? 'Nothing playing',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      t?.artist ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: DashboardTheme.inkMuted,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                key: const Key('dashboard-spotify-mini-play'),
                tooltip: state.isPlaying ? 'Pause' : 'Play',
                iconSize: 34,
                color: _spotifyGreen,
                icon: Icon(
                  state.isPlaying
                      ? Icons.pause_circle_filled_rounded
                      : Icons.play_circle_fill_rounded,
                ),
                onPressed: state.isPlaying ? service.pause : service.play,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Small temperature chip shown next to the weather.
class HeatingChip extends StatelessWidget {
  const HeatingChip({super.key, required this.state, required this.onTap});

  final DashboardHeatingSnapshot state;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      key: const Key('dashboard-heating-chip'),
      color: DashboardTheme.fade(Colors.white, 0.07),
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Colors.white12),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (state.heatingOn)
                const Padding(
                  padding: EdgeInsets.only(right: 4),
                  child: Icon(
                    Icons.local_fire_department_rounded,
                    color: _hiveOrange,
                    size: 20,
                  ),
                ),
              Text(
                '${state.currentTemp.toStringAsFixed(1)}°',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Full-screen temperature controls shell. Target controls call [onAdjust]
/// when a heating source is wired.
class HeatingTakeoverOverlay extends StatelessWidget {
  const HeatingTakeoverOverlay({
    super.key,
    required this.state,
    required this.onMinimise,
    this.onAdjust,
    this.hiveService,
  });

  final DashboardHeatingSnapshot state;
  final VoidCallback onMinimise;
  final ValueChanged<double>? onAdjust;

  /// When set, the full Hive panel (target, modes, boost, hot water) is shown.
  final HiveKioskService? hiveService;

  @override
  Widget build(BuildContext context) {
    final hive = hiveService;
    if (hive != null) {
      return Material(
        key: const Key('dashboard-heating-overlay'),
        color: Colors.transparent,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
          child: ColoredBox(
            color: Colors.black.withValues(alpha: 0.74),
            child: SafeArea(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 52, 20, 20),
                      child: StreamBuilder<HiveHomeState>(
                        stream: hive.changes,
                        initialData: hive.state,
                        builder: (context, snap) {
                          final s = snap.data ?? hive.state;
                          if (!s.connected && !hive.isDemo) {
                            return Center(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 460,
                                ),
                                child: HivePanel(service: hive),
                              ),
                            );
                          }
                          return HiveThermostatControls(
                            service: hive,
                            state: s,
                          );
                        },
                      ),
                    ),
                  ),
                  Positioned(
                    top: 8,
                    right: 8,
                    child: IconButton(
                      key: const Key('dashboard-heating-minimise'),
                      tooltip: 'Minimise',
                      iconSize: 30,
                      color: Colors.white70,
                      icon: const Icon(Icons.keyboard_arrow_down_rounded),
                      onPressed: onMinimise,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    return Material(
      key: const Key('dashboard-heating-overlay'),
      color: Colors.black.withValues(alpha: 0.92),
      child: SafeArea(
        child: Stack(
          children: [
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'HEATING',
                    style: TextStyle(
                      color: _hiveOrange,
                      fontSize: 14,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 2,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '${state.currentTemp.toStringAsFixed(1)}°',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 84,
                      fontWeight: FontWeight.w300,
                    ),
                  ),
                  Text(
                    'Target ${state.targetTemp.toStringAsFixed(1)}° · ${state.mode}'
                    '${state.boostActive ? ' · Boost' : ''}',
                    style: const TextStyle(
                      color: DashboardTheme.inkMuted,
                      fontSize: 18,
                    ),
                  ),
                  const SizedBox(height: 24),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton.filledTonal(
                        key: const Key('dashboard-heating-minus'),
                        iconSize: 40,
                        onPressed: onAdjust == null
                            ? null
                            : () => onAdjust!(-0.5),
                        icon: const Icon(Icons.remove_rounded),
                      ),
                      const SizedBox(width: 28),
                      IconButton.filledTonal(
                        key: const Key('dashboard-heating-plus'),
                        iconSize: 40,
                        onPressed: onAdjust == null
                            ? null
                            : () => onAdjust!(0.5),
                        icon: const Icon(Icons.add_rounded),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Positioned(
              top: 8,
              right: 8,
              child: IconButton(
                key: const Key('dashboard-heating-minimise'),
                tooltip: 'Minimise',
                iconSize: 30,
                color: Colors.white70,
                icon: const Icon(Icons.keyboard_arrow_down_rounded),
                onPressed: onMinimise,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
