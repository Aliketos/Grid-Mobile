import 'package:flutter_test/flutter_test.dart';
import 'package:grid_frontend/services/location/location_update.dart';
import 'package:grid_frontend/services/location/plan_engine.dart';
import 'package:grid_frontend/services/location/plan_headless.dart';
import 'package:grid_frontend/services/location/plan_reading_level.dart';
import 'package:grid_frontend/services/location/plan_send_policy.dart';
import 'package:libre_location/libre_location.dart' as libre;
import 'package:shared_preferences/shared_preferences.dart';

final _t0 = DateTime(2026, 1, 5, 14);

LocationUpdate _fix(double metersNorth, DateTime at,
        {double speed = 0, bool moving = false, double accuracy = 10}) =>
    LocationUpdate(
      latitude: 40.75 + metersNorth / 111132.0,
      longitude: -73.99,
      accuracy: accuracy,
      speed: speed,
      heading: 0,
      altitude: 0,
      timestamp: at,
      isMoving: moving,
    );

/// A killed-app drive as the service delivers it: readings every 15 s,
/// speed from GPS, "moving" = speed > 0.5 m/s, no activity reports.
List<LocationUpdate> _killedDrive() {
  final fixes = <LocationUpdate>[];
  var t = _t0;
  var pos = 0.0;
  // 2 min parked at home, 10 min driving at 13 m/s, 8 min parked.
  for (var i = 0; i < 8; i++) {
    fixes.add(_fix(pos, t));
    t = t.add(const Duration(seconds: 15));
  }
  for (var i = 0; i < 40; i++) {
    pos += 13 * 15;
    fixes.add(_fix(pos, t, speed: 13, moving: true));
    t = t.add(const Duration(seconds: 15));
  }
  for (var i = 0; i < 32; i++) {
    fixes.add(_fix(pos, t));
    t = t.add(const Duration(seconds: 15));
  }
  return fixes;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('PlanEngine saved state', () {
    test('a fresh save/load each reading decides exactly like one engine',
        () async {
      final prefs = await SharedPreferences.getInstance();
      final memory = PlanEngine();
      for (final f in _killedDrive()) {
        final a = memory.onFix(f, f.timestamp);
        // Background handler: load, decide, save, every reading.
        final loaded = PlanEngine.load(prefs);
        final b = loaded.onFix(f, f.timestamp);
        await loaded.save(prefs);
        expect(b.post, a.post, reason: 'post at ${f.timestamp}');
        expect(b.preset, a.preset, reason: 'level at ${f.timestamp}');
        expect(b.driveEvent, a.driveEvent, reason: 'event at ${f.timestamp}');
      }
    });

    test('killed-app drive: GPS during the drive, ends after 5 min parked',
        () {
      final engine = PlanEngine();
      final events = <(PlanDriveEvent, DateTime)>[];
      for (final f in _killedDrive()) {
        final d = engine.onFix(f, f.timestamp);
        if (d.driveEvent != null) events.add((d.driveEvent!, f.timestamp));
      }
      expect(events.map((e) => e.$1),
          [PlanDriveEvent.started, PlanDriveEvent.ended]);
      final parkedAt = _t0.add(const Duration(minutes: 12));
      final endedAfter = events[1].$2.difference(parkedAt);
      expect(endedAfter.inSeconds, inInclusiveRange(300, 330));
      expect(engine.preset, libre.TrackingPreset.low);
    });

    test('mid-drive state survives a restart', () async {
      final prefs = await SharedPreferences.getInstance();
      final a = PlanEngine();
      a.onFix(_fix(0, _t0, speed: 13, moving: true), _t0);
      expect(a.preset, libre.TrackingPreset.high);
      await a.save(prefs);
      final b = PlanEngine.load(prefs);
      expect(b.drive.isDriving, isTrue);
      expect(b.preset, libre.TrackingPreset.high);
    });

    test('the last send is remembered: no repeat send after reload',
        () async {
      final prefs = await SharedPreferences.getInstance();
      final a = PlanEngine();
      expect(a.onFix(_fix(0, _t0), _t0).post, isTrue); // first reading
      await a.save(prefs);
      final b = PlanEngine.load(prefs);
      final t = _t0.add(const Duration(minutes: 1));
      expect(b.onFix(_fix(0, t), t).post, isFalse);
    });

    test('killed app: a drive with no readings for 10 min ends', () {
      final e = PlanEngine();
      e.onFix(_fix(0, _t0, speed: 13, moving: true), _t0);
      final later = _t0.add(const Duration(minutes: 11));
      final d = e.onFix(_fix(5000, later), later,
          endDriveAfterSilence: PlanHeadless.silenceEndsDriveAfter);
      expect(d.driveEvent, PlanDriveEvent.ended);
      expect(d.preset, libre.TrackingPreset.low);
    });

    test('open app: a quiet stretch alone does not end a drive', () {
      final e = PlanEngine();
      e.onFix(_fix(0, _t0, speed: 13, moving: true), _t0);
      final later = _t0.add(const Duration(minutes: 11));
      final d = e.onFix(_fix(0, later, moving: true), later);
      expect(d.driveEvent, isNull);
      expect(e.drive.isDriving, isTrue);
    });

    test('stale activity reports count as unknown', () {
      final e = PlanEngine();
      e.reportActivity(PlanActivity.driving, _t0);
      expect(e.freshReport(_t0.add(const Duration(minutes: 1))),
          PlanActivity.driving);
      expect(e.freshReport(_t0.add(const Duration(minutes: 3))),
          PlanActivity.unknown);
    });

    test('corrupt saved state starts fresh instead of crashing', () async {
      SharedPreferences.setMockInitialValues(
          {PlanEngine.prefsKey: '{not json'});
      final prefs = await SharedPreferences.getInstance();
      final e = PlanEngine.load(prefs);
      expect(e.drive.isDriving, isFalse);
    });
  });

  group('PlanHeadless', () {
    test('app counts as handling only while its stamp is fresh', () async {
      final prefs = await SharedPreferences.getInstance();
      expect(PlanHeadless.mainIsHandling(prefs, _t0), isFalse);
      await PlanHeadless.markMainAlive(prefs, _t0);
      expect(PlanHeadless.mainIsHandling(
              prefs, _t0.add(const Duration(seconds: 60))),
          isTrue);
      expect(PlanHeadless.mainIsHandling(
              prefs, _t0.add(const Duration(seconds: 91))),
          isFalse);
      await PlanHeadless.clearMainAlive(prefs);
      expect(PlanHeadless.mainIsHandling(prefs, _t0), isFalse);
    });

    test('app stamp clears the level the background engine set', () async {
      SharedPreferences.setMockInitialValues(
          {PlanHeadless.appliedLevelKey: 'high'});
      final prefs = await SharedPreferences.getInstance();
      await PlanHeadless.markMainAlive(prefs, _t0);
      expect(prefs.getString(PlanHeadless.appliedLevelKey), isNull);
    });

    test('no saved start settings: no config, nothing changed', () async {
      final prefs = await SharedPreferences.getInstance();
      expect(PlanHeadless.buildConfig(prefs, libre.TrackingPreset.high),
          isNull);
      expect(
          await PlanHeadless.applyLevel(prefs, libre.TrackingPreset.high),
          isFalse);
    });

    test('killed-app config: 15 s readings driving, 5 min otherwise',
        () async {
      final prefs = await SharedPreferences.getInstance();
      await PlanHeadless.saveStartConfig(
        prefs,
        const libre.LocationConfig(
          stopOnTerminate: false,
          notification: libre.NotificationConfig(title: 'T', text: 'B'),
        ),
      );
      final high =
          PlanHeadless.buildConfig(prefs, libre.TrackingPreset.high)!;
      final low = PlanHeadless.buildConfig(prefs, libre.TrackingPreset.low)!;
      expect(high.heartbeatInterval, 15);
      expect(low.heartbeatInterval, 300);
      expect(high.accuracy, libre.Accuracy.high);
      expect(high.stopOnTerminate, isFalse);
      expect(high.enableHeadless, isTrue);
      expect(high.notification?.title, 'T');
    });
  });
}
