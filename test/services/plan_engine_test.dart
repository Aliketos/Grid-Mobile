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

/// Starts a drive the way a real one starts: two readings 15 s apart at
/// 13 m/s that moved to match (a speed alone doesn't count). Returns the
/// decision for the second reading, at [at].
PlanDecision _startDrive(PlanEngine e, DateTime at, {double atMeters = 0}) {
  final before = at.subtract(const Duration(seconds: 15));
  e.onFix(_fix(atMeters - 195, before, speed: 13, moving: true), before);
  return e.onFix(_fix(atMeters, at, speed: 13, moving: true), at);
}

/// A killed-app drive as the service delivers it: readings every 15 s,
/// speed from GPS, "moving" = speed > 0.5 m/s, no activity reports.
List<LocationUpdate> _killedDrive() {
  final fixes = <LocationUpdate>[];
  var t = _t0;
  var pos = 0.0;
  // 2 min parked at home, 10 min driving at 13 m/s, 13 min parked.
  for (var i = 0; i < 8; i++) {
    fixes.add(_fix(pos, t));
    t = t.add(const Duration(seconds: 15));
  }
  for (var i = 0; i < 40; i++) {
    pos += 13 * 15;
    fixes.add(_fix(pos, t, speed: 13, moving: true));
    t = t.add(const Duration(seconds: 15));
  }
  for (var i = 0; i < 52; i++) {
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

    test('killed-app drive: GPS during the drive, ends after 10 min parked',
        () {
      final engine = PlanEngine();
      final events = <(PlanDriveEvent, DateTime)>[];
      DateTime? stoppedAt;
      for (final f in _killedDrive()) {
        final d = engine.onFix(f, f.timestamp);
        if (d.driveEvent != null) events.add((d.driveEvent!, f.timestamp));
        if (d.driveEvent == PlanDriveEvent.ended) stoppedAt = d.stoppedAt;
        if (d.driveEvent != PlanDriveEvent.ended) {
          expect(d.stoppedAt, isNull);
        }
      }
      expect(events.map((e) => e.$1),
          [PlanDriveEvent.started, PlanDriveEvent.ended]);
      final parkedAt = _t0.add(const Duration(minutes: 12));
      final endedAfter = events[1].$2.difference(parkedAt);
      expect(endedAfter.inSeconds, inInclusiveRange(600, 630));
      expect(engine.preset, libre.TrackingPreset.low);
      // The decision says when the car really stopped: the first parked
      // reading, not 10 min later.
      expect(stoppedAt, parkedAt);
    });

    test('killed app: a stationary phone stuck at 30 mph never drives',
        () async {
      final prefs = await SharedPreferences.getInstance();
      for (var i = 0; i <= 240; i++) {
        final t = _t0.add(Duration(seconds: 15 * i));
        // Load, decide, save every reading, like the background handler.
        final e = PlanEngine.load(prefs);
        final d = e.onFix(_fix(i.isEven ? 0 : 3, t, speed: 13.4), t,
            endDriveAfterSilence: PlanHeadless.silenceEndsDriveAfter);
        await e.save(prefs);
        expect(d.driveEvent, isNull, reason: 'reading $i');
        expect(d.preset, libre.TrackingPreset.low);
      }
    });

    test('mid-drive state survives a restart', () async {
      final prefs = await SharedPreferences.getInstance();
      final a = PlanEngine();
      _startDrive(a, _t0);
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
      _startDrive(e, _t0);
      final later = _t0.add(const Duration(minutes: 11));
      final d = e.onFix(_fix(5000, later), later,
          endDriveAfterSilence: PlanHeadless.silenceEndsDriveAfter);
      expect(d.driveEvent, PlanDriveEvent.ended);
      expect(d.preset, libre.TrackingPreset.low);
    });

    test('open app: a quiet stretch alone does not end a drive', () {
      final e = PlanEngine();
      _startDrive(e, _t0);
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

  group('Drive start and end send right away', () {
    test('drive start and drive end readings are always sent', () {
      final engine = PlanEngine();
      final sentAt = <DateTime>[];
      final events = <PlanDriveEvent, DateTime>{};
      for (final f in _killedDrive()) {
        final d = engine.onFix(f, f.timestamp);
        if (d.post) sentAt.add(f.timestamp);
        if (d.driveEvent != null) events[d.driveEvent!] = f.timestamp;
      }
      final start = events[PlanDriveEvent.started]!;
      final end = events[PlanDriveEvent.ended]!;
      expect(sentAt, containsAll([start, end]));
      // Neither could go out under the regular rule: the start is 2 min
      // after the first send, and the end is a parked reading (the 15-min
      // rule needs a real move).
      expect(start.difference(_t0), const Duration(minutes: 2));
      final endFix = _killedDrive().firstWhere((f) => f.timestamp == end);
      expect(endFix.isMoving, isFalse);
      final plain = PlanSendPolicy()..recordSent(_fix(0, _t0), _t0);
      expect(plain.shouldPost(endFix, end), isFalse);
    });

    test('a standstill in traffic mid-drive still sends every 15 min', () {
      final engine = PlanEngine();
      final sent = <DateTime>[];
      var t = _t0;
      var pos = 0.0;
      void read({required bool moving}) {
        if (moving) pos += 13 * 15;
        final d = engine.onFix(
            _fix(pos, t, speed: moving ? 13 : 0, moving: moving), t);
        if (d.post) sent.add(t);
        t = t.add(const Duration(seconds: 15));
      }

      // Drive starts on the first reading (sent), then stop-and-go: every
      // 4 min, 3.5 min stopped and 30 s moving. Readings at minutes
      // 14, 28, 42 all fall in a stop, so actuallyMoved is false there.
      for (var cycle = 0; cycle < 12; cycle++) {
        for (var i = 0; i < 2; i++) {
          read(moving: true);
        }
        for (var i = 0; i < 14; i++) {
          read(moving: false);
        }
      }
      expect(engine.isDriving, isTrue, reason: 'stops are under 5 min');
      expect(sent.first, _t0);
      for (var i = 1; i < sent.length; i++) {
        final gap = sent[i].difference(sent[i - 1]);
        expect(gap, lessThanOrEqualTo(const Duration(minutes: 15)),
            reason: 'gap before ${sent[i]}');
      }
      expect(sent.last.difference(_t0),
          greaterThanOrEqualTo(const Duration(minutes: 42)));
    });

    test('isDriving follows the drive (sent as the driving flag)', () {
      final engine = PlanEngine();
      expect(engine.isDriving, isFalse);
      bool? drivingAtStart, drivingAtEnd;
      for (final f in _killedDrive()) {
        final d = engine.onFix(f, f.timestamp);
        if (d.driveEvent == PlanDriveEvent.started) {
          drivingAtStart = engine.isDriving;
        }
        if (d.driveEvent == PlanDriveEvent.ended) {
          drivingAtEnd = engine.isDriving;
        }
      }
      expect(drivingAtStart, isTrue);
      expect(drivingAtEnd, isFalse);
    });

    test('the 15-minute timer counts from a drive-change send', () {
      final engine = PlanEngine();
      engine.onFix(_fix(0, _t0), _t0); // first send
      final start = _t0.add(const Duration(minutes: 10));
      final d = _startDrive(engine, start);
      expect(d.driveEvent, PlanDriveEvent.started);
      expect(d.post, isTrue);
      // 14 min after the first send but only 4 after the drive start.
      final t = _t0.add(const Duration(minutes: 14));
      expect(engine.onFix(_fix(3000, t, speed: 13, moving: true), t).post,
          isFalse);
      final t2 = start.add(const Duration(minutes: 14));
      expect(engine.onFix(_fix(9000, t2, speed: 13, moving: true), t2).post,
          isTrue);
    });

    test('a drive end with no reading (timer) is left to the app to send',
        () {
      final engine = PlanEngine();
      _startDrive(engine, _t0);
      final parked = _t0.add(const Duration(seconds: 15));
      engine.onFix(_fix(200, parked), parked);
      expect(engine.tick(parked.add(const Duration(minutes: 6))).driveEvent,
          isNull);
      final d = engine.tick(parked.add(const Duration(minutes: 11)));
      expect(d.driveEvent, PlanDriveEvent.ended);
      expect(d.stoppedAt, parked);
      expect(d.post, isFalse);
      expect(engine.isDriving, isFalse);
      // The app's send is recorded so the 15-minute rule counts from it.
      final sent = parked.add(const Duration(minutes: 11));
      engine.recordSent(_fix(200, sent), sent);
      final t = sent.add(const Duration(minutes: 10));
      expect(engine.onFix(_fix(900, t, moving: true), t).post, isFalse);
    });
  });
}
