import 'dart:async';
import 'dart:math' as math;

import 'package:cloud_functions/cloud_functions.dart';

const spotifyVolumeDisabledMessage =
    "This speaker doesn't allow volume control from Spotify";
const sonosVolumeDisabledMessage =
    "This speaker doesn't allow volume control from Sonos";

String? kioskErrorStatus(Object error) {
  if (error is FirebaseFunctionsException) {
    final details = error.details;
    if (details is Map && details['status'] is String) {
      return details['status'] as String;
    }
  }
  return null;
}

bool kioskTransientError(Object error) {
  if (error is FirebaseFunctionsException) {
    final status = kioskErrorStatus(error);
    if (const {
      'not_linked',
      'reconnect',
      'not_configured',
      'not_allowlisted',
    }.contains(status)) {
      return false;
    }
    if ((error.message ?? '').contains('not configured')) return false;
    return !const {
      'unauthenticated',
      'permission-denied',
      'failed-precondition',
      'invalid-argument',
    }.contains(error.code);
  }
  return true;
}

String kioskControlErrorMessage(Object error, String provider) {
  if (error is FirebaseFunctionsException) {
    final status = kioskErrorStatus(error);
    if (status == 'not_allowlisted') {
      return "Spotify hasn't allowed this account yet. Ask Tom to add its email to the LoveHub Spotify app.";
    }
    if (status == 'not_linked') return '$provider is not linked yet.';
    if (error.code == 'internal' || error.code == 'unknown') {
      return 'Could not reach $provider. Please try again.';
    }
    final message = error.message;
    if (message != null && message.isNotEmpty) return message;
  }
  return 'Could not reach $provider. Please try again.';
}

/// Keeps the user's volume choice while dragging and for two seconds after.
class KioskVolumeHold {
  int? value;
  bool dragging = false;
  int pending = 0;
  int revision = 0;
  Timer? _timer;
  void Function()? onExpired;

  bool get active => value != null;

  void start(int current) {
    revision++;
    dragging = true;
    value ??= current.clamp(0, 100);
    _timer?.cancel();
    _timer = null;
  }

  void preview(int next) {
    revision++;
    dragging = true;
    value = next.clamp(0, 100);
    _timer?.cancel();
    _timer = null;
  }

  void release(int next) {
    revision++;
    dragging = false;
    value = next.clamp(0, 100);
    _arm();
  }

  void beginRequest() {
    revision++;
    pending++;
    _timer?.cancel();
    _timer = null;
  }

  void endRequest() {
    revision++;
    if (pending > 0) pending--;
    if (!dragging && pending == 0 && value != null) _arm();
  }

  /// Reverts the displayed value when the provider rejects the change.
  void revert(int previous) {
    if (!dragging && pending == 0) value = previous;
  }

  void _arm() {
    _timer?.cancel();
    if (pending > 0 || dragging) return;
    _timer = Timer(const Duration(seconds: 2), () {
      _timer = null;
      value = null;
      onExpired?.call();
    });
  }

  void clear() {
    revision++;
    _timer?.cancel();
    _timer = null;
    value = null;
    dragging = false;
  }
}

class KioskPollBackoff {
  Timer? _timer;
  int failures = 0;
  DateTime? _until;

  bool get blocked => _timer != null;

  void fail(
    Object error, {
    Duration base = const Duration(seconds: 6),
    void Function()? onReady,
  }) {
    failures++;
    final exponent = math.min(failures - 1, 4);
    var seconds = math.min(60, base.inSeconds * (1 << exponent));
    final rateLimited =
        kioskErrorStatus(error) == 'rate_limited' ||
        (error is FirebaseFunctionsException &&
            error.code == 'resource-exhausted');
    if (rateLimited && error is FirebaseFunctionsException) {
      final details = error.details;
      final retry = details is Map ? details['retryAfter'] : null;
      if (retry is num && retry.isFinite && retry >= 0) {
        seconds = math.max(1, retry.ceil());
      }
    }
    var duration = Duration(seconds: seconds);
    final until = _until;
    if (_timer != null && until != null) {
      final remaining = until.difference(DateTime.now());
      if (remaining > duration) duration = remaining;
    }
    _timer?.cancel();
    _until = DateTime.now().add(duration);
    _timer = Timer(duration, () {
      _timer = null;
      _until = null;
      onReady?.call();
    });
  }

  void succeed() {
    failures = 0;
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}

class KioskControlErrors {
  final _controller = StreamController<String>.broadcast();

  Stream<String> get stream => _controller.stream;

  void add(String message) {
    if (!_controller.isClosed) _controller.add(message);
  }

  void dispose() {
    _controller.close();
  }
}
