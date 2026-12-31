import 'dart:async';

import 'package:flutter/material.dart';

import '../../widgets/dashboard/dashboard_theme.dart';

/// Shows control failures briefly without changing the playback panel.
class KioskControlErrorListener extends StatefulWidget {
  const KioskControlErrorListener({
    super.key,
    required this.errors,
    required this.child,
  });

  final Stream<String>? errors;
  final Widget child;

  @override
  State<KioskControlErrorListener> createState() =>
      _KioskControlErrorListenerState();
}

class _KioskControlErrorListenerState extends State<KioskControlErrorListener> {
  StreamSubscription<String>? _subscription;

  @override
  void initState() {
    super.initState();
    _subscribe();
  }

  @override
  void didUpdateWidget(KioskControlErrorListener oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.errors, widget.errors)) {
      _subscription?.cancel();
      _subscribe();
    }
  }

  void _subscribe() {
    _subscription = widget.errors?.listen((message) {
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (messenger == null) return;
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(content: Text(message), duration: const Duration(seconds: 3)),
      );
    });
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Volume slider shared by Spotify and Sonos. Dragging only changes the
/// displayed value; the final value is sent when the user releases it.
class KioskVolumeSlider extends StatefulWidget {
  const KioskVolumeSlider({
    super.key,
    required this.sliderKey,
    required this.value,
    required this.onStart,
    required this.onPreview,
    required this.onCommit,
    this.enabled = true,
    this.disabledMessage,
    this.themed = false,
    this.activeColor,
  });

  final Key sliderKey;
  final int value;
  final VoidCallback onStart;
  final ValueChanged<int> onPreview;
  final ValueChanged<int> onCommit;
  final bool enabled;
  final String? disabledMessage;
  final bool themed;
  final Color? activeColor;

  @override
  State<KioskVolumeSlider> createState() => _KioskVolumeSliderState();
}

class _KioskVolumeSliderState extends State<KioskVolumeSlider> {
  @override
  Widget build(BuildContext context) {
    final value = widget.value.clamp(0, 100);
    Widget slider = Slider(
      key: widget.sliderKey,
      value: value.toDouble(),
      min: 0,
      max: 100,
      activeColor: widget.activeColor,
      inactiveColor: widget.themed
          ? Colors.white.withValues(alpha: 0.14)
          : null,
      onChangeStart: widget.enabled ? (_) => widget.onStart() : null,
      onChanged: widget.enabled ? (v) => widget.onPreview(v.round()) : null,
      onChangeEnd: widget.enabled ? (v) => widget.onCommit(v.round()) : null,
    );
    if (widget.themed) {
      slider = SliderTheme(
        data: const SliderThemeData(
          trackHeight: 4,
          thumbShape: RoundSliderThumbShape(enabledThumbRadius: 10),
          overlayShape: RoundSliderOverlayShape(overlayRadius: 22),
        ),
        child: slider,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(
              widget.themed && value == 0
                  ? Icons.volume_off_rounded
                  : Icons.volume_down_rounded,
              color: DashboardTheme.inkMuted,
              size: 20,
            ),
            Expanded(child: slider),
            SizedBox(
              width: 36,
              child: Text(
                '$value%',
                textAlign: TextAlign.right,
                style: const TextStyle(
                  color: DashboardTheme.inkMuted,
                  fontSize: 12,
                ),
              ),
            ),
          ],
        ),
        if (!widget.enabled && widget.disabledMessage != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              widget.disabledMessage!,
              style: const TextStyle(
                color: DashboardTheme.inkMuted,
                fontSize: 12,
              ),
            ),
          ),
      ],
    );
  }
}

/// Shared header for the home-control panels: service icon, the linked
/// account name (or the service name when nothing is linked), and either a
/// `Link <service>` button or a gear menu with Change account / Unlink.
class KioskAccountHeader extends StatelessWidget {
  const KioskAccountHeader({
    super.key,
    required this.service,
    required this.icon,
    required this.tint,
    required this.linked,
    required this.accountName,
    required this.onLink,
    required this.onUnlink,
    this.busy = false,
    this.canLink = true,
    this.trailing,
    this.nameKey,
    this.linkKey,
    this.menuKey,
    this.unlinkKey,
  });

  final String service;
  final IconData icon;
  final Color tint;
  final bool linked;
  final String? accountName;
  final VoidCallback onLink;
  final VoidCallback onUnlink;
  final bool busy;

  /// False when linking is impossible (e.g. Sonos not configured, demo).
  final bool canLink;
  final Widget? trailing;
  final Key? nameKey;
  final Key? linkKey;
  final Key? menuKey;
  final Key? unlinkKey;

  @override
  Widget build(BuildContext context) {
    final name = accountName?.trim() ?? '';
    final label = linked ? (name.isEmpty ? service : name) : service;
    return Row(
      children: [
        Icon(icon, color: tint, size: 20),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            label,
            key: nameKey,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        if (trailing != null) ...[trailing!, const SizedBox(width: 4)],
        if (linked)
          PopupMenuButton<String>(
            key: menuKey,
            tooltip: '$service settings',
            icon: const Icon(Icons.settings_rounded, color: Colors.white70),
            color: const Color(0xFF1C1C24),
            onSelected: (value) {
              if (value == 'change') onLink();
              if (value == 'unlink') onUnlink();
            },
            itemBuilder: (context) => [
              const PopupMenuItem(
                value: 'change',
                child: Text(
                  'Change account',
                  style: TextStyle(color: Colors.white),
                ),
              ),
              PopupMenuItem(
                key: unlinkKey,
                value: 'unlink',
                child: const Text(
                  'Unlink',
                  style: TextStyle(color: Colors.white),
                ),
              ),
            ],
          )
        else if (canLink)
          TextButton(
            key: linkKey,
            onPressed: busy ? null : onLink,
            style: TextButton.styleFrom(foregroundColor: tint),
            child: Text('Link $service'),
          ),
      ],
    );
  }
}
