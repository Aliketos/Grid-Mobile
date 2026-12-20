import 'package:flutter_test/flutter_test.dart';
import 'package:libre_location/libre_location.dart' as libre;
import 'package:grid_frontend/services/location/plan_reading_level.dart';
import 'package:grid_frontend/services/location/plan_send_policy.dart';

final _t0 = DateTime.utc(2026, 1, 5, 14);
DateTime _at(int seconds) => _t0.add(Duration(seconds: seconds));

void main() {
  group('PlanReadingLevel.presetFor', () {
    test('GPS while driving, cell/Wi-Fi otherwise', () {
      expect(PlanReadingLevel.presetFor(driving: true),
          libre.TrackingPreset.high);
      expect(PlanReadingLevel.presetFor(driving: false),
          libre.TrackingPreset.low);
    });
  });

  group('PlanDriveDetector: starting a drive', () {
    test('walking and still do not start a drive', () {
      final d = PlanDriveDetector();
      expect(d.onFix(reported: PlanActivity.walking, now: _t0, speedMps: 1.4),
          isNull);
      expect(d.onFix(reported: PlanActivity.still, now: _at(30)), isNull);
      expect(d.isDriving, isFalse);
    });

    test('a reported drive starts it', () {
      final d = PlanDriveDetector();
      expect(d.onFix(reported: PlanActivity.driving, now: _t0),
          PlanDriveEvent.started);
      expect(d.isDriving, isTrue);
      expect(d.drivingSince, _t0);
    });

    test('15+ mph starts it even if the library says still', () {
      final d = PlanDriveDetector();
      expect(d.onFix(reported: PlanActivity.still, now: _t0, speedMps: 13),
          PlanDriveEvent.started);
    });
  });

  group('PlanDriveDetector: staying in a drive', () {
    late PlanDriveDetector d;
    setUp(() {
      d = PlanDriveDetector();
      d.onFix(reported: PlanActivity.driving, now: _t0, speedMps: 20);
    });

    test('30 minutes of slow traffic never ends it', () {
      for (var s = 30; s <= 1800; s += 30) {
        expect(
            d.onFix(
                reported: PlanActivity.walking, // library guessing from speed
                now: _at(s),
                speedMps: 3.5, // ~8 mph
                isMoving: true),
            isNull,
            reason: 'second $s');
      }
      expect(d.isDriving, isTrue);
    });

    test('readings without a speed never confirm walking', () {
      for (var s = 30; s <= 600; s += 30) {
        expect(
            d.onFix(reported: PlanActivity.walking, now: _at(s), isMoving: true),
            isNull);
      }
      expect(d.isDriving, isTrue);
    });

    test('a 2-minute red light or drive-thru stop does not end it', () {
      expect(d.onMotion(isMoving: false, now: _at(60)), isNull);
      expect(d.tick(_at(180)), isNull);
      expect(d.onMotion(isMoving: true, now: _at(181)), isNull);
      expect(d.tick(_at(600)), isNull, reason: 'moving again resets the clock');
      expect(d.isDriving, isTrue);
    });
  });

  group('PlanDriveDetector: ending a drive', () {
    late PlanDriveDetector d;
    setUp(() {
      d = PlanDriveDetector();
      d.onFix(reported: PlanActivity.driving, now: _t0, speedMps: 20);
    });

    test('parked: 10 minutes stopped ends it, even with no readings', () {
      d.onMotion(isMoving: false, now: _at(60));
      expect(d.tick(_at(60 + 300)), isNull, reason: '5 min is not enough');
      expect(d.tick(_at(60 + 599)), isNull);
      expect(d.tick(_at(60 + 600)), PlanDriveEvent.ended);
      expect(d.isDriving, isFalse);
      expect(d.stoppedAt, _at(60), reason: 'the car stopped at 60 s');
    });

    test('a 9-minute stop (long light, drive-thru line) does not end it', () {
      d.onMotion(isMoving: false, now: _at(60));
      expect(d.tick(_at(60 + 540)), isNull);
      d.onFix(reported: PlanActivity.unknown, now: _at(60 + 560),
          speedMps: 10, isMoving: true);
      expect(d.tick(_at(60 + 1200)), isNull);
      expect(d.isDriving, isTrue);
    });

    test('walked away: the stop is when the walking began', () {
      for (final s in [60, 150, 180]) {
        d.onFix(
            reported: PlanActivity.walking,
            now: _at(s),
            speedMps: 1.3,
            isMoving: true);
      }
      expect(d.isDriving, isFalse);
      expect(d.stoppedAt, _at(60));
    });

    test('parked then walked away: the earlier one is the stop', () {
      d.onMotion(isMoving: false, now: _at(30));
      for (final s in [60, 120, 180]) {
        d.onFix(
            reported: PlanActivity.walking,
            now: _at(s),
            speedMps: 1.3,
            isMoving: null);
      }
      expect(d.isDriving, isFalse);
      expect(d.stoppedAt, _at(30));
    });

    test('killed app gone silent: the stop is the last reading', () {
      d.onFix(reported: PlanActivity.unknown, now: _at(90), speedMps: 12);
      expect(d.endIfSilent(_at(90 + 600), const Duration(minutes: 10)),
          PlanDriveEvent.ended);
      expect(d.stoppedAt, _at(90));
    });

    test('walked away: 2 minutes of walking at walking pace ends it', () {
      expect(
          d.onFix(
              reported: PlanActivity.walking,
              now: _at(60),
              speedMps: 1.3,
              isMoving: true),
          isNull);
      expect(
          d.onFix(
              reported: PlanActivity.walking,
              now: _at(150),
              speedMps: 1.4,
              isMoving: true),
          isNull);
      expect(
          d.onFix(
              reported: PlanActivity.walking,
              now: _at(180),
              speedMps: 1.2,
              isMoving: true),
          PlanDriveEvent.ended);
    });

    test('a burst of driving speed resets the walk-away clock', () {
      d.onFix(
          reported: PlanActivity.walking,
          now: _at(60),
          speedMps: 1.3,
          isMoving: true);
      d.onFix(reported: PlanActivity.walking, now: _at(120), speedMps: 9);
      expect(
          d.onFix(
              reported: PlanActivity.walking,
              now: _at(200),
              speedMps: 1.3,
              isMoving: true),
          isNull,
          reason: 'walking only just started again');
      expect(d.isDriving, isTrue);
    });

    test('stale driving reports passed as unknown let a parked drive end', () {
      d.onMotion(isMoving: false, now: _at(60));
      // A heartbeat reading while parked: no speed, report is stale.
      expect(
          d.onFix(reported: PlanActivity.unknown, now: _at(240), isMoving: false),
          isNull);
      expect(d.tick(_at(659)), isNull);
      expect(d.tick(_at(660)), PlanDriveEvent.ended);
    });

    test('a new drive can start after one ends', () {
      d.onMotion(isMoving: false, now: _at(60));
      d.tick(_at(700));
      expect(d.isDriving, isFalse);
      expect(d.onFix(reported: PlanActivity.unknown, now: _at(900), speedMps: 15),
          PlanDriveEvent.started);
    });
  });

  group('PlanDriveDetector: restore after restart', () {
    test('a restored drive continues and can still end', () {
      final d = PlanDriveDetector();
      d.restore(since: _t0, lastEvidenceAt: _at(600));
      expect(d.isDriving, isTrue);
      expect(d.drivingSince, _t0);
      d.onMotion(isMoving: false, now: _at(700));
      expect(d.tick(_at(1299)), isNull);
      expect(d.tick(_at(1300)), PlanDriveEvent.ended);
    });
  });

  group('mapLibraryActivity', () {
    test('maps library names onto plan buckets', () {
      expect(PlanDriveDetector.mapLibraryActivity('in_vehicle'),
          PlanActivity.driving);
      expect(PlanDriveDetector.mapLibraryActivity('on_bicycle'),
          PlanActivity.driving);
      expect(PlanDriveDetector.mapLibraryActivity('running'),
          PlanActivity.walking);
      expect(PlanDriveDetector.mapLibraryActivity('still'), PlanActivity.still);
      expect(PlanDriveDetector.mapLibraryActivity(null), PlanActivity.unknown);
      expect(PlanDriveDetector.mapLibraryActivity('tilting'),
          PlanActivity.unknown);
    });
  });
}
