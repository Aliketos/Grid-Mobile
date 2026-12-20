import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libre_location/libre_location.dart' as libre;
import 'package:grid_frontend/services/location/plan_heartbeat_cap.dart';
import 'package:grid_frontend/services/location/plan_reading_level.dart';

/// Records every config the library sends to the native service.
class _FakeServicePlatform extends libre.LibreLocationPlatform {
  final sent = <libre.NativeConfig>[];
  final activity = StreamController<libre.ActivityEvent>.broadcast(sync: true);
  bool tracking = false;

  int get lastHeartbeat => sent.last.heartbeatInterval;

  @override
  Future<void> startTracking(libre.NativeConfig config) async {
    tracking = true;
    sent.add(config);
  }

  @override
  Future<void> setConfig(libre.NativeConfig config) async => sent.add(config);

  @override
  Future<void> stopTracking() async => tracking = false;

  @override
  Future<bool> get isTracking async => tracking;

  @override
  Stream<libre.ActivityEvent> get activityChangeStream => activity.stream;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late libre.LibreLocationPlatform previous;
  late _FakeServicePlatform fake;

  setUp(() {
    previous = libre.LibreLocationPlatform.instance;
    fake = _FakeServicePlatform();
    libre.LibreLocationPlatform.instance = fake;
    PlanReadingLevel.override = null;
  });

  tearDown(() async {
    await libre.LibreLocation.stop();
    // Back to the foreground for the next test.
    TestWidgetsFlutterBinding.instance
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await fake.activity.close();
    libre.LibreLocationPlatform.instance = previous;
    PlanReadingLevel.override = null;
  });

  void goToBackground() => TestWidgetsFlutterBinding.instance
      .handleAppLifecycleStateChanged(AppLifecycleState.inactive);

  void goToForeground() => TestWidgetsFlutterBinding.instance
      .handleAppLifecycleStateChanged(AppLifecycleState.resumed);

  void reportActivity(String a) =>
      fake.activity.add(libre.ActivityEvent(activity: a, confidence: 90));

  group('PlanHeartbeatCap.capSeconds', () {
    test('plan rules off: the library value is kept', () {
      expect(PlanHeartbeatCap.capSeconds(1800), 1800);
    });

    test('plan rules on: anything over 15 min becomes 15 min', () {
      PlanReadingLevel.override = libre.TrackingPreset.low;
      expect(PlanHeartbeatCap.capSeconds(1800), 900);
      expect(PlanHeartbeatCap.capSeconds(1200), 900);
      expect(PlanHeartbeatCap.capSeconds(901), 900);
    });

    test('plan rules on: shorter values and "none" (0) are left alone', () {
      PlanReadingLevel.override = libre.TrackingPreset.high;
      expect(PlanHeartbeatCap.capSeconds(900), 900);
      expect(PlanHeartbeatCap.capSeconds(90), 90);
      expect(PlanHeartbeatCap.capSeconds(0), 0);
    });
  });

  group('wrapped platform with the library AutoAdapter', () {
    test('without plan rules the library still stretches to 30 min', () async {
      PlanHeartbeatCap.install();
      await libre.LibreLocation.start(preset: libre.TrackingPreset.low);
      goToBackground();
      await pumpEventQueue();
      expect(fake.lastHeartbeat, 1800);
    });

    test('plan rules on: going to the background is held at 15 min',
        () async {
      PlanReadingLevel.override = libre.TrackingPreset.low;
      PlanHeartbeatCap.install();
      await libre.LibreLocation.start(preset: libre.TrackingPreset.low);
      await pumpEventQueue();
      expect(fake.lastHeartbeat, lessThanOrEqualTo(900));

      goToBackground();
      await pumpEventQueue();
      expect(fake.lastHeartbeat, 900, reason: 'library asked for 1800');
    });

    test('plan rules on: activity changes in the background stay capped',
        () async {
      PlanReadingLevel.override = libre.TrackingPreset.low;
      PlanHeartbeatCap.install();
      await libre.LibreLocation.start(preset: libre.TrackingPreset.low);
      goToBackground();
      await pumpEventQueue();

      for (final a in ['walking', 'still', 'in_vehicle', 'on_foot']) {
        final before = fake.sent.length;
        reportActivity(a);
        await pumpEventQueue();
        expect(fake.sent.length, greaterThan(before),
            reason: '$a: AutoAdapter re-applied config');
        expect(fake.lastHeartbeat, lessThanOrEqualTo(900), reason: a);
      }
    });

    test('plan rules on: back in the foreground and out again stays capped',
        () async {
      PlanReadingLevel.override = libre.TrackingPreset.low;
      PlanHeartbeatCap.install();
      await libre.LibreLocation.start(preset: libre.TrackingPreset.low);
      for (var i = 0; i < 3; i++) {
        goToBackground();
        await pumpEventQueue();
        expect(fake.lastHeartbeat, 900);
        goToForeground();
        await pumpEventQueue();
        expect(fake.lastHeartbeat, lessThanOrEqualTo(900));
      }
    });

    test('driving (high preset): the short library heartbeat is kept',
        () async {
      PlanReadingLevel.override = libre.TrackingPreset.high;
      PlanHeartbeatCap.install();
      await libre.LibreLocation.start(preset: libre.TrackingPreset.high);
      goToBackground();
      await pumpEventQueue();
      expect(fake.lastHeartbeat, 90);
    });

    test('plan rules turned off: the next preset change is not capped',
        () async {
      PlanReadingLevel.override = libre.TrackingPreset.low;
      PlanHeartbeatCap.install();
      await libre.LibreLocation.start(preset: libre.TrackingPreset.low);
      goToBackground();
      await pumpEventQueue();
      expect(fake.lastHeartbeat, 900);

      // What LocationDispatch.setPlanRules(false) does.
      PlanReadingLevel.override = null;
      await libre.LibreLocation.setPreset(libre.TrackingPreset.low);
      expect(fake.lastHeartbeat, 1800);
    });

    test('plan rules turned on: the next preset change is capped', () async {
      PlanHeartbeatCap.install();
      await libre.LibreLocation.start(preset: libre.TrackingPreset.low);
      goToBackground();
      await pumpEventQueue();
      expect(fake.lastHeartbeat, 1800);

      // What LocationDispatch.setPlanRules(true) does.
      PlanReadingLevel.override = libre.TrackingPreset.low;
      await libre.LibreLocation.setPreset(libre.TrackingPreset.low);
      expect(fake.lastHeartbeat, 900);
    });

    test('install twice wraps once; other calls pass through', () async {
      PlanHeartbeatCap.install();
      PlanHeartbeatCap.install();
      final wrapped = libre.LibreLocationPlatform.instance;
      expect(wrapped, isA<PlanHeartbeatCapPlatform>());
      expect((wrapped as PlanHeartbeatCapPlatform).inner, same(fake));
      expect(await wrapped.isTracking, isFalse);
      await libre.LibreLocation.start(preset: libre.TrackingPreset.low);
      expect(await wrapped.isTracking, isTrue);
    });
  });
}
