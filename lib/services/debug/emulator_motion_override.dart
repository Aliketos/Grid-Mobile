// DEBUG + EMULATOR ONLY. Does nothing in release builds or on real phones.
//
// Why this exists: Grid's location library decides "moving vs. still"
// mostly from the accelerometer. An emulator's accelerometer never moves,
// so during GPX playback the library thinks the phone is standing still,
// pauses GPS and sends almost no updates (seen in logs as
// "Motion change: isMoving = false"). This switch tells the library
// "you are moving" every 15 seconds so emulator tests behave like a real
// phone in a pocket or car.
//
// It is never saved: it switches off whenever the app restarts.
// Listed in DEV_NOTES.md.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:libre_location/libre_location.dart';

class EmulatorMotionOverride {
  EmulatorMotionOverride._();

  /// Current switch state, for the Developer settings screen.
  static final ValueNotifier<bool> enabled = ValueNotifier<bool>(false);

  // Must match the channel in MainActivity.kt.
  static const MethodChannel _channel =
      MethodChannel('app.mygrid.grid/lifecycle');

  static bool? _isEmulator;
  static Timer? _timer;

  /// True only in a debug build running on an Android emulator.
  static Future<bool> isAvailable() async {
    if (!kDebugMode) return false; // Compiled out of release builds.
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    if (_isEmulator != null) return _isEmulator!;
    try {
      _isEmulator =
          await _channel.invokeMethod<bool>('isDebugEmulator') ?? false;
    } catch (_) {
      _isEmulator = false; // Older native build or channel missing.
    }
    return _isEmulator!;
  }

  static Future<void> setEnabled(bool on) async {
    if (!await isAvailable()) return;
    _timer?.cancel();
    _timer = null;
    enabled.value = on;
    if (on) {
      await _assertMoving();
      // The library can drift back to "still" on its own, so re-assert.
      _timer = Timer.periodic(
        const Duration(seconds: 15),
        (_) => _assertMoving(),
      );
    }
    // When switched off, the library goes back to deciding on its own.
  }

  static Future<void> _assertMoving() async {
    try {
      await LibreLocation.setMoving(true);
    } catch (e) {
      debugPrint('[EmulatorMotionOverride] setMoving failed: $e');
    }
  }
}
