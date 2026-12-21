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
// Plan rules: after a drive ends the plan drops to the low (cell/Wi-Fi)
// reading level, which gets no locations at all on an emulator, so the
// next drive was never noticed. While the switch is on, a quick GPS
// reading is also taken every 30 seconds and handed to the app's normal
// reading path ([quickReading], set by RoomService in debug builds only),
// so the plan engine sees the GPX route.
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
  static Timer? _gpsTimer;

  /// How often a quick GPS reading is taken while the switch is on.
  static const gpsEvery = Duration(seconds: 30);

  /// Takes one quick GPS reading and feeds it to the plan engine. Set by
  /// RoomService, in debug builds only.
  static Future<void> Function()? quickReading;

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
    _gpsTimer?.cancel();
    _gpsTimer = null;
    enabled.value = on;
    if (on) {
      await _assertMoving();
      // The library can drift back to "still" on its own, so re-assert.
      _timer = Timer.periodic(
        const Duration(seconds: 15),
        (_) => _assertMoving(),
      );
      _gpsTimer = Timer.periodic(gpsEvery, (_) => _takeQuickReading());
    }
    // When switched off, the library goes back to deciding on its own.
  }

  static bool _reading = false;

  static Future<void> _takeQuickReading() async {
    final take = quickReading;
    if (!kDebugMode || take == null || _reading) return;
    _reading = true;
    try {
      await take();
    } catch (e) {
      debugPrint('[EmulatorMotionOverride] quick GPS reading failed: $e');
    } finally {
      _reading = false;
    }
  }

  static Future<void> _assertMoving() async {
    try {
      await LibreLocation.setMoving(true);
    } catch (e) {
      debugPrint('[EmulatorMotionOverride] setMoving failed: $e');
    }
  }
}
