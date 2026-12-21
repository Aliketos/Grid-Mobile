import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grid_frontend/services/debug/emulator_motion_override.dart';

void main() {
  test('not an emulator: the switch stays off and no GPS reading is taken',
      () async {
    // Tests run like a real phone here: the native "is this a debug
    // emulator" check isn't there, so the helper must refuse.
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    var readings = 0;
    EmulatorMotionOverride.quickReading = () async => readings++;
    try {
      expect(await EmulatorMotionOverride.isAvailable(), isFalse);
      await EmulatorMotionOverride.setEnabled(true);
      expect(EmulatorMotionOverride.enabled.value, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(readings, 0);
    } finally {
      EmulatorMotionOverride.quickReading = null;
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('a reading every 30 s', () {
    expect(EmulatorMotionOverride.gpsEvery, const Duration(seconds: 30));
  });
}
