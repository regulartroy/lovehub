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
