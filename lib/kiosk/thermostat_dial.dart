import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../widgets/dashboard/dashboard_theme.dart';
import 'hive_kiosk_service.dart';

bool _continuousMotionAllowed() {
  final name = WidgetsBinding.instance.runtimeType.toString();
  return !name.contains('TestWidgetsFlutterBinding');
}

/// Geometry of the thermostat gauge: a 270° arc that starts at the
/// bottom-left (135°) and sweeps clockwise to the bottom-right (45°).
///
/// Angles are radians in Flutter canvas convention (0 = 3 o'clock,
/// clockwise positive).
class ThermostatDialGeometry {
  const ThermostatDialGeometry._();

  static const double minTemp = 5;
  static const double maxTemp = 32;
  static const double startAngle = math.pi * 0.75;
  static const double sweepAngle = math.pi * 1.5;
  static const double step = 0.5;

  /// 0 at [minTemp], 1 at [maxTemp]; clamped outside the range.
  static double fractionForTemp(double temp) {
    if (temp.isNaN) return 0;
    return ((temp - minTemp) / (maxTemp - minTemp)).clamp(0.0, 1.0);
  }

  /// Canvas angle of [temp] on the gauge.
  static double angleForTemp(double temp) =>
      startAngle + fractionForTemp(temp) * sweepAngle;

  /// Temperature under a touch at [local], relative to the dial [center].
  ///
  /// Touches in the bottom gap snap to whichever end of the gauge is nearer.
  /// Result is rounded to [step] and clamped to the gauge range.
  static double tempForPoint(Offset local, Offset center) {
    final dx = local.dx - center.dx;
    final dy = local.dy - center.dy;
    var angle = math.atan2(dy, dx);
    if (angle < 0) angle += math.pi * 2;
    var rel = angle - startAngle;
    if (rel < 0) rel += math.pi * 2;
    double fraction;
    if (rel <= sweepAngle) {
      fraction = rel / sweepAngle;
    } else {
      // In the gap: past the end -> max, before the start -> min.
      final pastEnd = rel - sweepAngle;
      final beforeStart = math.pi * 2 - rel;
      fraction = pastEnd < beforeStart ? 1.0 : 0.0;
    }
    final raw = minTemp + fraction * (maxTemp - minTemp);
    final snapped = (raw / step).round() * step;
    return snapped.clamp(minTemp, maxTemp);
  }

  static double strokeFor(double side) => side * 0.07;

  /// Room around the ring centre-line for the stroke, the outer glow and the
  /// target knob (including while dragging).
  static double insetFor(double side) {
    final stroke = strokeFor(side);
    final glowExtent = stroke * 0.7 + glowBlur(stroke) * 2.5;
    final knobExtent = stroke * 0.95 * 1.15 + stroke * 0.2 * 2;
    return math.max(glowExtent, knobExtent) + 2;
  }

  static double glowBlur(double stroke) => stroke * 0.3;

  static double radiusFor(double side) => side / 2 - insetFor(side);

  /// The gauge leaves its bottom quarter empty; trim most of that space when
  /// grouping the dial with the controls below it.
  static const double trimmedHeightFactor = 0.9;

  /// Point on the ring centre-line for [temp].
  static Offset pointForTemp(Offset center, double radius, double temp) {
    final a = angleForTemp(temp);
    return Offset(
      center.dx + radius * math.cos(a),
      center.dy + radius * math.sin(a),
    );
  }
}

/// Big circular thermostat dial.
///
/// - The ring fills with a fire gradient (amber → orange → red) from the
///   minimum up to [currentTemp] while heating, or a cool blue gradient when
///   idle.
/// - A knob on the ring marks [targetTemp]. Dragging it previews a new
///   target; [onTargetChanged] fires once, on release.
class ThermostatDial extends StatefulWidget {
  const ThermostatDial({
    super.key,
    required this.currentTemp,
    required this.targetTemp,
    required this.heating,
    required this.status,
    this.onTargetChanged,
    this.dragPreview,
    this.animate = true,
  });

  final double currentTemp;
  final double targetTemp;

  /// Boiler is calling for heat (or boosting): warm fill and pulsing glow.
  final bool heating;
  final Widget status;

  /// Called with the new target (0.5° steps) when a drag ends.
  final ValueChanged<double>? onTargetChanged;

  /// When provided, the target label lives beneath the dial and this notifier
  /// carries the live value while dragging.
  final ValueNotifier<double?>? dragPreview;

  /// False disables the pulse (reduced motion).
  final bool animate;

  @override
  State<ThermostatDial> createState() => _ThermostatDialState();
}

class _ThermostatDialState extends State<ThermostatDial>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );
  double? _dragTarget;

  @override
  void initState() {
    super.initState();
    _syncPulse();
  }

  @override
  void didUpdateWidget(covariant ThermostatDial oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncPulse();
  }

  void _syncPulse() {
    final want = widget.animate && widget.heating && _continuousMotionAllowed();
    if (want && !_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    } else if (!want && _pulse.isAnimating) {
      _pulse.stop();
      _pulse.value = 0;
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  void _updateDrag(Offset local, Size size) {
    if (widget.onTargetChanged == null) return;
    final t = ThermostatDialGeometry.tempForPoint(
      local,
      Offset(size.width / 2, size.height / 2),
    );
    if (t != _dragTarget) {
      setState(() => _dragTarget = t);
      widget.dragPreview?.value = t;
    }
  }

  void _endDrag() {
    final t = _dragTarget;
    if (t == null) return;
    setState(() => _dragTarget = null);
    widget.dragPreview?.value = null;
    if ((t - widget.targetTemp).abs() >= 0.01) widget.onTargetChanged?.call(t);
  }

  @override
  Widget build(BuildContext context) {
    final target = _dragTarget ?? widget.targetTemp;
    return LayoutBuilder(
      builder: (context, box) {
        final side = math.min(
          box.maxWidth.isFinite ? box.maxWidth : 320.0,
          box.maxHeight.isFinite ? box.maxHeight : 320.0,
        );
        final size = Size(side, side);
        final draggable = widget.onTargetChanged != null;
        return Center(
          child: GestureDetector(
            key: const Key('thermostat-dial'),
            behavior: HitTestBehavior.opaque,
            onPanStart: draggable
                ? (d) => _updateDrag(d.localPosition, size)
                : null,
            onPanUpdate: draggable
                ? (d) => _updateDrag(d.localPosition, size)
                : null,
            onPanEnd: draggable ? (_) => _endDrag() : null,
            onPanCancel: draggable
                ? () {
                    setState(() => _dragTarget = null);
                    widget.dragPreview?.value = null;
                  }
                : null,
            child: SizedBox(
              width: side,
              height: side,
              child: AnimatedBuilder(
                animation: _pulse,
                builder: (context, _) => CustomPaint(
                  painter: ThermostatDialPainter(
                    currentTemp: widget.currentTemp,
                    targetTemp: target,
                    heating: widget.heating,
                    pulse: widget.animate && widget.heating
                        ? _pulse.value
                        : 0.35,
                    dragging: _dragTarget != null,
                  ),
                  child: _centerLabel(side, target),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _centerLabel(double side, double target) {
    final big = (side * 0.23).clamp(0.0, 140.0);
    final small = (side * 0.052).clamp(0.0, 28.0);
    final dragging = _dragTarget != null;
    final targetText = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Text(
          'Set to ',
          style: TextStyle(
            color: DashboardTheme.inkMuted,
            fontSize: small * 1.5,
            fontWeight: FontWeight.w600,
          ),
        ),
        Text(
          '${target.toStringAsFixed(1)}°',
          key: const Key('kiosk-hive-target'),
          style: TextStyle(
            color: dragging
                ? Colors.white
                : (widget.heating
                      ? const Color(0xFFFFB74D)
                      : const Color(0xFF90CAF9)),
            fontSize: small * 1.25 * 1.5,
            fontWeight: FontWeight.w800,
          ),
        ),
      ],
    );
    final inner =
        ThermostatDialGeometry.radiusFor(side) -
        ThermostatDialGeometry.strokeFor(side) * 1.5;
    return Stack(
      fit: StackFit.expand,
      children: [
        Center(
          child: SizedBox(
            width: math.max(0.0, inner * 1.75),
            height: math.max(0.0, inner * 1.5),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${widget.currentTemp.toStringAsFixed(1)}°',
                    key: const Key('kiosk-hive-current'),
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: big,
                      fontWeight: FontWeight.w200,
                      height: 1.0,
                      letterSpacing: -1,
                    ),
                  ),
                  if (widget.dragPreview == null) ...[
                    SizedBox(height: side * 0.025),
                    Row(mainAxisSize: MainAxisSize.min, children: [targetText]),
                  ],
                  SizedBox(height: side * 0.025),
                  DefaultTextStyle.merge(
                    style: TextStyle(fontSize: small * 0.9),
                    child: widget.status,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Paints the gauge track, the temperature fill, glow and target knob.
class ThermostatDialPainter extends CustomPainter {
  ThermostatDialPainter({
    required this.currentTemp,
    required this.targetTemp,
    required this.heating,
    required this.pulse,
    this.dragging = false,
  });

  final double currentTemp;
  final double targetTemp;
  final bool heating;

  /// 0..1 pulse phase.
  final double pulse;
  final bool dragging;

  static const fireColors = [
    Color(0xFFFFC107),
    Color(0xFFFF7043),
    Color(0xFFE53935),
  ];
  static const coolColors = [
    Color(0xFF4FC3F7),
    Color(0xFF5C6BC0),
    Color(0xFF7E57C2),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final side = math.min(size.width, size.height);
    if (side <= 0) return;
    final stroke = ThermostatDialGeometry.strokeFor(side);
    final center = Offset(size.width / 2, size.height / 2);
    final radius = ThermostatDialGeometry.radiusFor(side);
    if (radius <= 0) return;
    final rect = Rect.fromCircle(center: center, radius: radius);
    const start = ThermostatDialGeometry.startAngle;
    const sweep = ThermostatDialGeometry.sweepAngle;

    final glowColor = heating
        ? const Color(0xFFFF6D00)
        : const Color(0xFF42A5F5);

    // Soft inner glow behind the dial.
    final innerGlow = Paint()
      ..shader = RadialGradient(
        colors: [
          glowColor.withValues(alpha: heating ? 0.16 + 0.10 * pulse : 0.08),
          glowColor.withValues(alpha: 0),
        ],
      ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas.drawCircle(center, radius, innerGlow);

    // Track.
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = Colors.white.withValues(alpha: 0.08);
    canvas.drawArc(rect, start, sweep, false, track);

    // Tick marks just inside the track.
    final tickPaint = Paint()
      ..strokeWidth = math.max(1.0, stroke * 0.08)
      ..strokeCap = StrokeCap.round
      ..color = Colors.white.withValues(alpha: 0.18);
    for (
      var t = ThermostatDialGeometry.minTemp;
      t <= ThermostatDialGeometry.maxTemp;
      t += 1
    ) {
      final a = ThermostatDialGeometry.angleForTemp(t);
      final outer = radius - stroke * 0.75;
      final inner = outer - (t % 5 == 0 ? stroke * 0.45 : stroke * 0.25);
      canvas.drawLine(
        Offset(
          center.dx + outer * math.cos(a),
          center.dy + outer * math.sin(a),
        ),
        Offset(
          center.dx + inner * math.cos(a),
          center.dy + inner * math.sin(a),
        ),
        tickPaint,
      );
    }

    // Fill up to the current temperature. The colours run along the arc from
    // the minimum (amber/yellow) through orange to red at the current
    // temperature.
    final fillFraction = ThermostatDialGeometry.fractionForTemp(currentTemp);
    if (fillFraction > 0) {
      final fillSweep = math.max(0.001, sweep * fillFraction);
      final colors = heating
          ? ThermostatDialPainter.fireColors
          : ThermostatDialPainter.coolColors;
      final shader = SweepGradient(
        startAngle: 0,
        endAngle: fillSweep,
        colors: colors,
        stops: const [0, 0.5, 1],
        transform: const GradientRotation(ThermostatDialGeometry.startAngle),
      ).createShader(rect);
      final startPoint = ThermostatDialGeometry.pointForTemp(
        center,
        radius,
        ThermostatDialGeometry.minTemp,
      );
      final endAngle = start + fillSweep;
      final endPoint = Offset(
        center.dx + radius * math.cos(endAngle),
        center.dy + radius * math.sin(endAngle),
      );

      // Butt-ended arc plus explicit round caps: a sweep gradient wraps
      // round before the start angle, which would colour the start cap red.
      void drawFill(double width, {MaskFilter? blur}) {
        final arc = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..strokeCap = StrokeCap.butt
          ..shader = shader
          ..maskFilter = blur;
        canvas.drawArc(rect, start, fillSweep, false, arc);
        canvas.drawCircle(
          startPoint,
          width / 2,
          Paint()
            ..color = colors.first
            ..maskFilter = blur,
        );
        canvas.drawCircle(
          endPoint,
          width / 2,
          Paint()
            ..color = colors.last
            ..maskFilter = blur,
        );
      }

      if (heating) {
        // Draw the glow as one opaque layer so the overlapping caps do not
        // create brighter spots.
        canvas.saveLayer(
          Offset.zero & size,
          Paint()..color = Colors.white.withValues(alpha: 0.55 + 0.3 * pulse),
        );
        drawFill(
          stroke * (1.2 + 0.2 * pulse),
          blur: MaskFilter.blur(
            BlurStyle.normal,
            ThermostatDialGeometry.glowBlur(stroke),
          ),
        );
        canvas.restore();
      }
      drawFill(stroke);
    }

    // Target knob.
    final knobCenter = ThermostatDialGeometry.pointForTemp(
      center,
      radius,
      targetTemp,
    );
    final knobR = stroke * (dragging ? 0.95 : 0.78);
    canvas.drawCircle(
      knobCenter,
      knobR * 1.25,
      Paint()
        ..color = Colors.white.withValues(alpha: dragging ? 0.28 : 0.14)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, stroke * 0.2),
    );
    canvas.drawCircle(knobCenter, knobR, Paint()..color = Colors.white);
    canvas.drawCircle(
      knobCenter,
      knobR * 0.55,
      Paint()
        ..color = heating ? const Color(0xFFFF7043) : const Color(0xFF42A5F5),
    );
    canvas.drawCircle(
      knobCenter,
      knobR,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.5, stroke * 0.1)
        ..color = Colors.black.withValues(alpha: 0.35),
    );
  }

  @override
  bool shouldRepaint(covariant ThermostatDialPainter old) =>
      old.currentTemp != currentTemp ||
      old.targetTemp != targetTemp ||
      old.heating != heating ||
      old.pulse != pulse ||
      old.dragging != dragging;
}

/// Heating status line shown under the temperatures in the dial.
class ThermostatStatus extends StatefulWidget {
  const ThermostatStatus({
    super.key,
    required this.label,
    required this.heating,
    this.alert = false,
    this.animate = true,
  });

  final String label;
  final bool heating;
  final bool alert;
  final bool animate;

  @override
  State<ThermostatStatus> createState() => _ThermostatStatusState();
}

class _ThermostatStatusState extends State<ThermostatStatus>
    with SingleTickerProviderStateMixin {
  late final AnimationController _flicker = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(covariant ThermostatStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    final want = widget.animate && widget.heating && _continuousMotionAllowed();
    if (want && !_flicker.isAnimating) {
      _flicker.repeat(reverse: true);
    } else if (!want && _flicker.isAnimating) {
      _flicker.stop();
      _flicker.value = 0;
    }
  }

  @override
  void dispose() {
    _flicker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.alert
        ? const Color(0xFFFF8A80)
        : (widget.heating ? const Color(0xFFFFB74D) : DashboardTheme.inkMuted);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.heating)
          AnimatedBuilder(
            animation: _flicker,
            builder: (context, child) {
              final v = _flicker.value;
              return Transform.scale(
                scale: 1 + 0.12 * v,
                alignment: Alignment.bottomCenter,
                child: Icon(
                  Icons.local_fire_department_rounded,
                  color: Color.lerp(
                    const Color(0xFFFF7043),
                    const Color(0xFFFFD54F),
                    v,
                  ),
                  size: 22,
                ),
              );
            },
          )
        else
          Icon(
            widget.alert ? Icons.cloud_off_rounded : Icons.thermostat_rounded,
            color: color,
            size: 20,
          ),
        const SizedBox(width: 6),
        Text(
          widget.label,
          style: TextStyle(
            color: color,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.3,
          ),
        ),
      ],
    );
  }
}

/// Round +/- button sized for the thermostat.
class ThermostatStepButton extends StatelessWidget {
  const ThermostatStepButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.size = 64,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: 0.08),
        shape: CircleBorder(
          side: BorderSide(color: Colors.white.withValues(alpha: 0.14)),
        ),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: size,
            height: size,
            child: Icon(icon, color: Colors.white, size: size * 0.5),
          ),
        ),
      ),
    );
  }
}

/// Status text for a Hive heating state.
String hiveStatusLabel(HiveHomeState s) {
  if (!s.online) return 'Offline';
  if (s.mode == HiveHeatingMode.boost) {
    final mins = s.boostMinutesRemaining;
    return mins != null ? 'Boost · ${mins}m left' : 'Boosting';
  }
  if (s.mode == HiveHeatingMode.off) return 'Heating off';
  return s.heatingOn ? 'Heating' : 'Idle';
}

bool hiveIsHeating(HiveHomeState s) =>
    s.online &&
    s.mode != HiveHeatingMode.off &&
    (s.heatingOn || s.mode == HiveHeatingMode.boost);

/// Dial plus controls, used by the kiosk Hive panel and the dashboard
/// heating takeover.
class HiveThermostatControls extends StatelessWidget {
  const HiveThermostatControls({
    super.key,
    required this.service,
    required this.state,
    this.compact = false,
    this.showHeader = false,
  });

  final HiveKioskService service;
  final HiveHomeState state;
  final bool compact;
  final bool showHeader;

  @override
  Widget build(BuildContext context) => _ThermostatPreviewHost(
    builder: (context, preview) => _build(context, preview),
  );

  Widget _build(BuildContext context, ValueNotifier<double?> preview) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final heating = hiveIsHeating(state);
    return LayoutBuilder(
      builder: (context, box) {
        final wide =
            box.maxWidth >= 680 &&
            box.maxWidth > box.maxHeight * 1.15 &&
            box.maxHeight.isFinite;
        final dial = ThermostatDial(
          currentTemp: state.currentTemp,
          targetTemp: state.targetTemp,
          heating: heating,
          animate: !reduceMotion,
          onTargetChanged: (t) => service.setTargetTemp(t),
          dragPreview: preview,
          status: ThermostatStatus(
            label: hiveStatusLabel(state),
            heating: heating,
            alert: !state.online,
            animate: !reduceMotion,
          ),
        );
        final controls = _ControlsColumn(
          service: service,
          state: state,
          compact: compact || (!wide && box.maxHeight < 520),
          dialBeside: wide,
          preview: preview,
        );
        if (wide) {
          final margin = (box.maxWidth * 0.035).clamp(12.0, 64.0);
          // Grow controls gradually on larger displays to balance the dial.
          final scale = box.maxWidth >= 1500 && box.maxHeight >= 850
              ? 1.25
              : 1.0;
          return Padding(
            padding: EdgeInsets.symmetric(
              horizontal: margin,
              vertical: box.maxHeight >= 500 ? 12 : 0,
            ),
            child: CustomMultiChildLayout(
              delegate: _WideThermostatLayout(
                gap: (box.maxWidth * 0.035).clamp(16.0, 56.0),
              ),
              children: [
                LayoutId(id: _StackedSlot.dial, child: dial),
                LayoutId(
                  id: _StackedSlot.controls,
                  child: _FixedScale(scale: scale, child: controls),
                ),
              ],
            ),
          );
        }

        final controlsWidth = box.maxWidth.isFinite
            ? math.min(box.maxWidth, 640.0)
            : 320.0;
        final scaledControls = FittedBox(
          fit: BoxFit.scaleDown,
          child: SizedBox(width: controlsWidth, child: controls),
        );
        if (!box.maxWidth.isFinite || !box.maxHeight.isFinite) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: controlsWidth,
                height:
                    controlsWidth * ThermostatDialGeometry.trimmedHeightFactor,
                child: _trimDial(dial),
              ),
              const SizedBox(height: 8),
              scaledControls,
            ],
          );
        }

        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 0),
          child: CustomMultiChildLayout(
            delegate: _StackedThermostatLayout(
              gap: box.maxHeight < 400 ? 2 : 6,
            ),
            children: [
              LayoutId(id: _StackedSlot.dial, child: _trimDial(dial)),
              LayoutId(id: _StackedSlot.controls, child: scaledControls),
            ],
          ),
        );
      },
    );
  }
}

Widget _trimDial(Widget dial) => LayoutBuilder(
  builder: (context, box) {
    final side = math.min(
      box.maxWidth,
      box.maxHeight / ThermostatDialGeometry.trimmedHeightFactor,
    );
    return SizedBox.expand(
      child: Center(
        child: SizedBox(
          width: side,
          height: side * ThermostatDialGeometry.trimmedHeightFactor,
          child: OverflowBox(
            alignment: Alignment.topCenter,
            minWidth: side,
            maxWidth: side,
            minHeight: side,
            maxHeight: side,
            child: dial,
          ),
        ),
      ),
    );
  },
);

class _ThermostatPreviewHost extends StatefulWidget {
  const _ThermostatPreviewHost({required this.builder});

  final Widget Function(BuildContext, ValueNotifier<double?>) builder;

  @override
  State<_ThermostatPreviewHost> createState() => _ThermostatPreviewHostState();
}

class _ThermostatPreviewHostState extends State<_ThermostatPreviewHost> {
  final ValueNotifier<double?> _preview = ValueNotifier<double?>(null);

  @override
  void dispose() {
    _preview.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _preview);
}

/// Side-by-side dial and controls, visually centred as one group.
class _WideThermostatLayout extends MultiChildLayoutDelegate {
  _WideThermostatLayout({required this.gap});

  /// Space between the visible ring and the controls.
  final double gap;

  @override
  void performLayout(Size size) {
    final controls = layoutChild(
      _StackedSlot.controls,
      BoxConstraints(maxWidth: size.width * 0.48, maxHeight: size.height),
    );

    double visibleInset(double side) => side <= 0
        ? 0
        : math.min(
            side / 2,
            ThermostatDialGeometry.insetFor(side) -
                ThermostatDialGeometry.strokeFor(side) / 2,
          );

    // The ring's visible width grows linearly with the dial size.
    final fraction = 1 - 2 * (visibleInset(1000) - visibleInset(100)) / 900;
    final constant = 1000 * fraction - (1000 - 2 * visibleInset(1000));
    final room = size.width - controls.width - gap;
    final widthLimited = math.max(0.0, (room + constant) / fraction);
    final side = math.min(size.height, widthLimited);
    final dial = layoutChild(
      _StackedSlot.dial,
      BoxConstraints.tight(Size.square(math.max(0.0, side))),
    );

    final inset = visibleInset(dial.width);
    final visibleDial = math.max(0.0, dial.width - 2 * inset);
    final total = visibleDial + gap + controls.width;
    final start = math.max(0.0, (size.width - total) / 2);
    positionChild(
      _StackedSlot.dial,
      Offset(start - inset, (size.height - dial.height) / 2),
    );
    positionChild(
      _StackedSlot.controls,
      Offset(start + visibleDial + gap, (size.height - controls.height) / 2),
    );
  }

  @override
  bool shouldRelayout(covariant _WideThermostatLayout oldDelegate) =>
      oldDelegate.gap != gap;
}

/// Scales controls up on large screens and down when space is limited.
class _FixedScale extends SingleChildRenderObjectWidget {
  const _FixedScale({required this.scale, required super.child});

  final double scale;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderFixedScale(scale);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderFixedScale renderObject,
  ) {
    renderObject.scale = scale;
  }
}

class _RenderFixedScale extends RenderProxyBox {
  _RenderFixedScale(this._scale);

  double _scale;
  double _applied = 1;

  set scale(double value) {
    if (_scale == value) return;
    _scale = value;
    markNeedsLayout();
  }

  Matrix4 get _transform => Matrix4.diagonal3Values(_applied, _applied, 1);

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    final natural = child.getMaxIntrinsicWidth(double.infinity);
    var maxWidth = natural.isFinite ? natural : constraints.maxWidth / _scale;
    if (constraints.hasBoundedWidth) {
      maxWidth = math.min(maxWidth, constraints.maxWidth / _scale);
    }
    // If the screen is narrow, allow the natural layout and scale it down as
    // long as the chips still fit on a sensible number of rows.
    if (constraints.hasBoundedWidth &&
        natural > constraints.maxWidth / _scale) {
      maxWidth = math.min(
        natural,
        math.max(constraints.maxWidth / _scale, 400.0),
      );
    }
    child.layout(
      BoxConstraints.tightFor(width: maxWidth),
      parentUsesSize: true,
    );
    final cs = child.size;
    var applied = _scale;
    if (constraints.hasBoundedWidth && cs.width > 0) {
      applied = math.min(applied, constraints.maxWidth / cs.width);
    }
    if (constraints.hasBoundedHeight && cs.height > 0) {
      applied = math.min(applied, constraints.maxHeight / cs.height);
    }
    _applied = applied;
    size = constraints.constrain(cs * applied);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null) return;
    layer = context.pushTransform(
      needsCompositing,
      offset,
      _transform,
      super.paint,
      oldLayer: layer is TransformLayer ? layer as TransformLayer : null,
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      result.addWithPaintTransform(
        transform: _transform,
        position: position,
        hitTest: (BoxHitTestResult result, Offset position) =>
            super.hitTestChildren(result, position: position),
      );

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    transform.multiply(_transform);
  }
}

enum _StackedSlot { dial, controls }

/// Lays out the dial directly above its controls and centres the whole group.
class _StackedThermostatLayout extends MultiChildLayoutDelegate {
  _StackedThermostatLayout({required this.gap});

  final double gap;

  @override
  void performLayout(Size size) {
    final controls = layoutChild(
      _StackedSlot.controls,
      BoxConstraints(maxWidth: size.width, maxHeight: size.height * 0.52),
    );
    final remaining = math.max(0.0, size.height - controls.height - gap);
    const factor = ThermostatDialGeometry.trimmedHeightFactor;
    final side = math.min(size.width, remaining / factor);
    final dial = layoutChild(
      _StackedSlot.dial,
      BoxConstraints.tightFor(width: size.width, height: side * factor),
    );
    final total = dial.height + gap + controls.height;
    final top = math.max(0.0, (size.height - total) / 2);
    positionChild(_StackedSlot.dial, Offset(0, top));
    positionChild(
      _StackedSlot.controls,
      Offset((size.width - controls.width) / 2, top + dial.height + gap),
    );
  }

  @override
  bool shouldRelayout(covariant _StackedThermostatLayout oldDelegate) =>
      oldDelegate.gap != gap;
}

class _ControlsColumn extends StatelessWidget {
  const _ControlsColumn({
    required this.service,
    required this.state,
    required this.compact,
    required this.dialBeside,
    required this.preview,
  });

  final ValueNotifier<double?> preview;

  final HiveKioskService service;
  final HiveHomeState state;
  final bool compact;
  final bool dialBeside;

  // Tighter spacing gives the enlarged target label more room on phones.
  double get _stepGap => dialBeside ? 16 : (compact ? 6 : 8);

  Widget _steps(double target, double button) => Row(
    mainAxisSize: MainAxisSize.min,
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      ThermostatStepButton(
        key: const Key('kiosk-hive-minus'),
        icon: Icons.remove_rounded,
        tooltip: 'Lower target by 0.5°',
        size: button,
        onTap: () => service.adjustTarget(-0.5),
      ),
      SizedBox(width: _stepGap),
      Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Text(
            'Set to ',
            style: TextStyle(
              color: DashboardTheme.inkMuted,
              fontSize: compact ? 25.5 : 34.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          Text(
            '${target.toStringAsFixed(1)}°',
            key: const Key('kiosk-hive-target'),
            style: TextStyle(
              color: hiveIsHeating(state)
                  ? const Color(0xFFFFB74D)
                  : const Color(0xFF90CAF9),
              fontSize: compact ? 25.5 : 34.5,
              fontWeight: FontWeight.w800,
            ),
          ),
        ],
      ),
      SizedBox(width: _stepGap),
      ThermostatStepButton(
        key: const Key('kiosk-hive-plus'),
        icon: Icons.add_rounded,
        tooltip: 'Raise target by 0.5°',
        size: button,
        onTap: () => service.adjustTarget(0.5),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final button = compact ? 68.0 : 90.0;
    final boosting = state.mode == HiveHeatingMode.boost;
    final modes = Wrap(
      alignment: WrapAlignment.center,
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final m in const [
          HiveHeatingMode.schedule,
          HiveHeatingMode.manual,
          HiveHeatingMode.off,
        ])
          _DialChip(
            key: Key('kiosk-hive-mode-${m.name}'),
            label: m.label,
            selected: state.mode == m,
            onTap: () => service.setMode(m),
          ),
      ],
    );

    final boosts = Wrap(
      alignment: WrapAlignment.center,
      spacing: 8,
      runSpacing: 8,
      children: [
        if (!boosting) ...[
          _DialChip(
            key: const Key('kiosk-hive-boost-30'),
            label: 'Boost 30m',
            selected: false,
            onTap: () => service.boostHeating(30),
          ),
          _DialChip(
            key: const Key('kiosk-hive-mode-boost'),
            label: 'Boost 1h',
            selected: false,
            onTap: () => service.boostHeating(60),
          ),
        ] else
          _DialChip(
            key: const Key('kiosk-hive-cancel-boost'),
            label: 'Cancel boost',
            tint: const Color(0xFFFF8A80),
            selected: true,
            onTap: () => service.cancelBoost(),
          ),
      ],
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: EdgeInsets.symmetric(horizontal: dialBeside ? 0 : 4),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: ValueListenableBuilder<double?>(
              valueListenable: preview,
              builder: (context, value, _) =>
                  _steps(value ?? state.targetTemp, button),
            ),
          ),
        ),
        SizedBox(height: compact ? 10 : 18),
        modes,
        SizedBox(height: compact ? 6 : 10),
        boosts,
        if (state.hasHotWater) ...[
          SizedBox(height: compact ? 6 : 12),
          _HotWaterRow(service: service, state: state),
        ],
      ],
    );
  }
}

class _HotWaterRow extends StatelessWidget {
  const _HotWaterRow({required this.service, required this.state});

  final HiveKioskService service;
  final HiveHomeState state;

  @override
  Widget build(BuildContext context) {
    final mins = state.hotWaterBoostMinutes;
    final label = state.hotWaterBoost
        ? (mins != null ? 'Hot water boost · ${mins}m' : 'Hot water boost on')
        : (state.hotWaterOn ? 'Hot water on' : 'Hot water off');
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 8,
      runSpacing: 6,
      children: [
        _DialChip(
          key: const Key('kiosk-hive-hotwater'),
          label: label,
          tint: DashboardTheme.weather,
          selected: state.hotWaterOn || state.hotWaterBoost,
          icon: Icons.water_drop_rounded,
          onTap: () => service.setHotWater(on: !state.hotWaterOn),
        ),
        _DialChip(
          key: const Key('kiosk-hive-hw-boost'),
          label: state.hotWaterBoost ? 'Stop boost' : 'Hot water boost',
          tint: DashboardTheme.weather,
          selected: state.hotWaterBoost,
          onTap: () => service.setHotWater(boost: !state.hotWaterBoost),
        ),
      ],
    );
  }
}

class _DialChip extends StatelessWidget {
  const _DialChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.tint = const Color(0xFFFFB74D),
    this.icon,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color tint;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected
          ? tint.withValues(alpha: 0.26)
          : Colors.white.withValues(alpha: 0.06),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: selected
                  ? tint.withValues(alpha: 0.7)
                  : Colors.white.withValues(alpha: 0.12),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 16, color: selected ? tint : Colors.white70),
                const SizedBox(width: 6),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected ? tint : DashboardTheme.inkMuted,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
