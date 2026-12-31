import 'dart:async';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';

import '../widgets/dashboard/dashboard_theme.dart';
import 'hive_kiosk_service.dart';

const Color kHiveAccent = Color(0xFFFFB74D);

/// Self-contained, reusable Hive heating & hot-water control panel.
///
/// Works in the kiosk layout or any other screen (e.g. dashboard pop-up)
/// when supplied with a [HiveKioskService] (such as [ProxyHiveKioskService]).
class HivePanel extends StatefulWidget {
  const HivePanel({
    super.key,
    required this.service,
    this.compact = false,
  });

  final HiveKioskService service;
  final bool compact;

  @override
  State<HivePanel> createState() => _HivePanelState();
}

class _HivePanelState extends State<HivePanel> {
  StreamSubscription<String>? _errorSub;
  Timer? _errorClear;
  String? _inlineError;
  bool _unlinking = false;

  @override
  void initState() {
    super.initState();
    _errorSub = widget.service.controlErrors.listen((msg) {
      if (!mounted) return;
      _errorClear?.cancel();
      setState(() => _inlineError = msg);
      _errorClear = Timer(const Duration(seconds: 6), () {
        if (mounted) setState(() => _inlineError = null);
      });
    });
  }

  @override
  void dispose() {
    _errorSub?.cancel();
    _errorClear?.cancel();
    super.dispose();
  }

  Future<void> _openLinkDialog() async {
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => HiveLinkDialog(service: widget.service),
    );
  }

  Future<void> _confirmUnlink(String? email) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Unlink Hive?'),
        content: Text(
          email != null && email.isNotEmpty
              ? 'Disconnect $email from this hub\'s kiosk?'
              : 'Disconnect Hive from this hub\'s kiosk?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Unlink'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _unlinking = true);
    try {
      await widget.service.unlink();
    } catch (_) {
      if (mounted) {
        setState(() => _inlineError = 'Could not unlink Hive. Try again.');
      }
    } finally {
      if (mounted) setState(() => _unlinking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final compact = widget.compact;
    return StreamBuilder<HiveHomeState>(
      stream: widget.service.changes,
      initialData: widget.service.state,
      builder: (context, snap) {
        final s = snap.data ?? widget.service.state;
        return _HiveGlassCard(
          padding: EdgeInsets.all(compact ? 10 : 14),
          child: !s.connected && !widget.service.isDemo
              ? _disconnectedBody(s)
              : LayoutBuilder(
                  builder: (context, box) => FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.topCenter,
                    child: SizedBox(
                      width: box.maxWidth,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _header(s),
                          if (s.zones.length > 1) ...[
                            const SizedBox(height: 6),
                            _zonePicker(s),
                          ],
                          SizedBox(height: compact ? 4 : 8),
                          _temps(s),
                          SizedBox(height: compact ? 6 : 10),
                          _boostAndModes(s),
                          if (s.hasHotWater) ...[
                            SizedBox(height: compact ? 6 : 10),
                            _hotWater(s),
                          ],
                          if (_inlineError != null) ...[
                            const SizedBox(height: 6),
                            Text(
                              _inlineError!,
                              key: const Key('kiosk-hive-error'),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Color(0xFFFF8A80),
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                          if (s.devices.isNotEmpty) ...[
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
                        ],
                      ),
                    ),
                  ),
                ),
        );
      },
    );
  }

  Widget _header(HiveHomeState s) {
    final email = s.link?.email;
    return Row(
      children: [
        const Icon(Icons.thermostat_rounded, size: 16, color: kHiveAccent),
        const SizedBox(width: 6),
        const Expanded(
          child: Text(
            'HIVE HEATING',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: kHiveAccent,
              fontSize: 12,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.3,
            ),
          ),
        ),
        if (widget.service.isDemo)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: DashboardTheme.fade(kHiveAccent, 0.16),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: DashboardTheme.fade(kHiveAccent, 0.45)),
            ),
            child: const Text(
              'PREVIEW / DEMO',
              style: TextStyle(
                color: kHiveAccent,
                fontSize: 10,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.8,
              ),
            ),
          )
        else
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (email != null && email.isNotEmpty)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 130),
                  child: Text(
                    email,
                    key: const Key('kiosk-hive-email'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: DashboardTheme.inkMuted,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              IconButton(
                key: const Key('kiosk-hive-refresh'),
                tooltip: 'Refresh Hive',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                icon: const Icon(
                  Icons.refresh_rounded,
                  size: 16,
                  color: DashboardTheme.inkMuted,
                ),
                onPressed: () => widget.service.refresh(force: true),
              ),
              TextButton(
                key: const Key('kiosk-hive-unlink'),
                onPressed: _unlinking ? null : () => _confirmUnlink(email),
                style: TextButton.styleFrom(
                  foregroundColor: DashboardTheme.inkMuted,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  minimumSize: const Size(0, 28),
                ),
                child: const Text('Unlink', style: TextStyle(fontSize: 11)),
              ),
            ],
          ),
      ],
    );
  }

  Widget _disconnectedBody(HiveHomeState s) {
    final expired = s.reason == 'auth_expired';
    final checking = s.reason == null && (s.message ?? '').contains('Checking');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Row(
          children: [
            Icon(Icons.thermostat_rounded, size: 16, color: kHiveAccent),
            SizedBox(width: 6),
            Text(
              'HIVE HEATING',
              style: TextStyle(
                color: kHiveAccent,
                fontSize: 12,
                fontWeight: FontWeight.w800,
                letterSpacing: 1.3,
              ),
            ),
          ],
        ),
        const Spacer(),
        Icon(
          expired ? Icons.lock_reset_rounded : Icons.thermostat_rounded,
          size: 34,
          color: kHiveAccent,
        ),
        const SizedBox(height: 10),
        Text(
          expired
              ? 'Hive session expired'
              : (checking ? 'Checking Hive…' : 'Hive heating'),
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 17,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          s.message ??
              'Link your Hive account for this hub to see temperatures and boost heating or hot water.',
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: DashboardTheme.inkMuted,
            fontSize: 12,
            height: 1.35,
          ),
        ),
        const SizedBox(height: 14),
        if (!checking)
          Center(
            child: FilledButton.icon(
              key: const Key('kiosk-hive-link'),
              onPressed: _openLinkDialog,
              style: FilledButton.styleFrom(
                backgroundColor: kHiveAccent,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 10,
                ),
              ),
              icon: const Icon(Icons.link_rounded, size: 18),
              label: Text(
                expired ? 'Re-link Hive' : 'Link Hive',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ),
        const Spacer(),
      ],
    );
  }

  Widget _zonePicker(HiveHomeState s) {
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      children: [
        for (final z in s.zones)
          _HiveChip(
            key: Key('kiosk-hive-zone-${z.id}'),
            label: z.name,
            tint: kHiveAccent,
            selected: z.id == s.selectedZoneId,
            onTap: () => widget.service.selectZone(z.id),
          ),
      ],
    );
  }

  Widget _temps(HiveHomeState s) {
    final compact = widget.compact;
    String status;
    if (!s.online) {
      status = 'Offline';
    } else if (s.mode == HiveHeatingMode.boost) {
      final mins = s.boostMinutesRemaining;
      status = mins != null ? 'Boost · ${mins}m left' : 'Boosting';
    } else if (s.mode == HiveHeatingMode.off) {
      status = 'Heating off';
    } else {
      status = s.heatingOn ? 'Heating' : 'At target';
    }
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
                  color: !s.online
                      ? const Color(0xFFFF8A80)
                      : (s.heatingOn || s.mode == HiveHeatingMode.boost
                            ? kHiveAccent
                            : DashboardTheme.inkMuted),
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
        _HiveRoundButton(
          key: const Key('kiosk-hive-minus'),
          icon: Icons.remove_rounded,
          tooltip: 'Lower target by 0.5°',
          onTap: () => widget.service.adjustTarget(-0.5),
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
                  color: kHiveAccent,
                  fontSize: compact ? 26 : 32,
                  fontWeight: FontWeight.w700,
                  height: 1.05,
                ),
              ),
            ],
          ),
        ),
        _HiveRoundButton(
          key: const Key('kiosk-hive-plus'),
          icon: Icons.add_rounded,
          tooltip: 'Raise target by 0.5°',
          onTap: () => widget.service.adjustTarget(0.5),
        ),
      ],
    );
  }

  Widget _boostAndModes(HiveHomeState s) {
    final isBoosting = s.mode == HiveHeatingMode.boost;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final m in HiveHeatingMode.values)
          _HiveChip(
            key: Key('kiosk-hive-mode-${m.name}'),
            label: m.label,
            tint: kHiveAccent,
            selected: s.mode == m,
            onTap: () => widget.service.setMode(m),
          ),
        if (!widget.service.isDemo && !isBoosting)
          _HiveChip(
            key: const Key('kiosk-hive-boost-30'),
            label: 'Boost 30m',
            tint: kHiveAccent,
            selected: false,
            onTap: () => widget.service.boostHeating(30),
          ),
        if (!widget.service.isDemo && isBoosting)
          _HiveChip(
            key: const Key('kiosk-hive-cancel-boost'),
            label: 'Cancel boost',
            tint: const Color(0xFFFF8A80),
            selected: true,
            onTap: () => widget.service.cancelBoost(),
          ),
      ],
    );
  }

  Widget _hotWater(HiveHomeState s) {
    final hwMins = s.hotWaterBoostMinutes;
    final label = s.hotWaterBoost
        ? (hwMins != null
              ? 'Hot water boost · ${hwMins}m'
              : 'Hot water boost on')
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
              onTap: () => widget.service.setHotWater(on: !s.hotWaterOn),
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
        _HiveChip(
          key: const Key('kiosk-hive-hw-boost'),
          label: s.hotWaterBoost ? 'Stop boost' : 'Boost',
          tint: DashboardTheme.weather,
          selected: s.hotWaterBoost,
          onTap: () => widget.service.setHotWater(boost: !s.hotWaterBoost),
        ),
      ],
    );
  }

  Widget _devices(HiveHomeState s) {
    final tiles = <Widget>[
      for (final d in s.devices)
        Material(
          color: d.isOn
              ? DashboardTheme.fade(kHiveAccent, 0.22)
              : Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            key: Key('kiosk-hive-device-${d.id}'),
            borderRadius: BorderRadius.circular(12),
            onTap: d.readOnly ? null : () => widget.service.setDevice(d.id, !d.isOn),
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
                    color: d.isOn ? kHiveAccent : DashboardTheme.inkMuted,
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

/// Two-step dialog to link a hub's Hive account (Email/Password -> SMS code).
///
/// The password is sent once over HTTPS to Cognito SRP and is never stored.
class HiveLinkDialog extends StatefulWidget {
  const HiveLinkDialog({super.key, required this.service});

  final HiveKioskService service;

  @override
  State<HiveLinkDialog> createState() => _HiveLinkDialogState();
}

class _HiveLinkDialogState extends State<HiveLinkDialog> {
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _code = TextEditingController();

  bool _busy = false;
  bool _obscure = true;
  String? _session;
  String? _destination;
  String? _error;

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    _code.dispose();
    super.dispose();
  }

  String _errMsg(Object err, String fallback) {
    if (err is FirebaseFunctionsException &&
        err.message != null &&
        err.message!.trim().isNotEmpty) {
      return err.message!.trim();
    }
    return fallback;
  }

  Future<void> _submitCredentials() async {
    final email = _email.text.trim();
    final password = _password.text;
    if (email.isEmpty || !email.contains('@') || password.isEmpty) {
      setState(() => _error = 'Enter your Hive email and password.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await widget.service.linkStart(email, password);
      if (!mounted) return;
      if (res.linked) {
        Navigator.of(context).pop(true);
      } else if (res.needsSmsCode) {
        _password.clear();
        setState(() {
          _session = res.session;
          _destination = res.destination;
          _busy = false;
        });
      } else {
        setState(() {
          _error = 'Unexpected response from Hive. Try again.';
          _busy = false;
        });
      }
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _error = _errMsg(err, 'Could not sign in to Hive.');
        _busy = false;
      });
    }
  }

  Future<void> _submitCode() async {
    final code = _code.text.replaceAll(RegExp(r'\s+'), '');
    if (code.length < 4) {
      setState(() => _error = 'Enter the SMS code from Hive.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await widget.service.linkVerify(_session!, code);
      if (!mounted) return;
      if (res.linked) {
        Navigator.of(context).pop(true);
      } else {
        setState(() {
          _error = 'Could not verify code. Try again.';
          _busy = false;
        });
      }
    } catch (err) {
      if (!mounted) return;
      setState(() {
        _error = _errMsg(err, 'That SMS code was not accepted.');
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final smsStep = _session != null;
    return AlertDialog(
      title: Text(smsStep ? 'Enter Hive SMS code' : 'Link Hive account'),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!smsStep) ...[
              const Text(
                'Sign in with your Hive account for this hub. LoveHub keeps only a sign-in token — never your password.',
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('kiosk-hive-email-field'),
                controller: _email,
                enabled: !_busy,
                keyboardType: TextInputType.emailAddress,
                autofillHints: const [AutofillHints.email],
                decoration: const InputDecoration(
                  labelText: 'Hive email',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('kiosk-hive-password-field'),
                controller: _password,
                enabled: !_busy,
                obscureText: _obscure,
                autofillHints: const [AutofillHints.password],
                onSubmitted: (_) => _busy ? null : _submitCredentials(),
                decoration: InputDecoration(
                  labelText: 'Password',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    icon: Icon(
                      _obscure
                          ? Icons.visibility_rounded
                          : Icons.visibility_off_rounded,
                    ),
                    onPressed: () => setState(() => _obscure = !_obscure),
                  ),
                ),
              ),
            ] else ...[
              Text(
                _destination != null && _destination!.isNotEmpty
                    ? 'Enter the 6-digit code Hive texted to $_destination.'
                    : 'Enter the 6-digit SMS verification code from Hive.',
                style: const TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('kiosk-hive-sms-field'),
                controller: _code,
                enabled: !_busy,
                keyboardType: TextInputType.number,
                autofocus: true,
                onSubmitted: (_) => _busy ? null : _submitCode(),
                decoration: const InputDecoration(
                  labelText: 'SMS code',
                  hintText: '123456',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                key: const Key('kiosk-hive-dialog-error'),
                style: const TextStyle(color: Colors.redAccent, fontSize: 12),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('kiosk-hive-dialog-submit'),
          onPressed: _busy ? null : (smsStep ? _submitCode : _submitCredentials),
          child: _busy
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(smsStep ? 'Verify' : 'Continue'),
        ),
      ],
    );
  }
}

class _HiveGlassCard extends StatelessWidget {
  const _HiveGlassCard({required this.child, required this.padding});

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: DashboardTheme.glassCard(tint: kHiveAccent),
      child: child,
    );
  }
}

class _HiveRoundButton extends StatelessWidget {
  const _HiveRoundButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: 0.08),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 44,
            height: 44,
            child: Icon(icon, color: Colors.white, size: 22),
          ),
        ),
      ),
    );
  }
}

class _HiveChip extends StatelessWidget {
  const _HiveChip({
    super.key,
    required this.label,
    required this.tint,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final Color tint;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected
          ? DashboardTheme.fade(tint, 0.26)
          : Colors.white.withValues(alpha: 0.06),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: selected
                  ? DashboardTheme.fade(tint, 0.65)
                  : Colors.white.withValues(alpha: 0.1),
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? tint : DashboardTheme.inkMuted,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ),
    );
  }
}
