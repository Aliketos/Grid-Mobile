import 'package:flutter_test/flutter_test.dart';
import 'package:libre_location/libre_location.dart' as libre;
import 'package:grid_frontend/services/location/plan_reading_level.dart';
import 'package:grid_frontend/services/location/plan_send_policy.dart';

final _t0 = DateTime.utc(2026, 1, 5, 14);
DateTime _at(int seconds) => _t0.add(Duration(seconds: seconds));

/// Latitude [meters] north of a base point (~111,132 m per degree).
double _north(double meters) => 40.75 + meters / 111132.0;

/// One reading at [sec] s, [meters] north, with a GPS [speed].
PlanDriveEvent? _read(PlanDriveDetector d, int sec, double meters,
        {double? speed,
        bool? moving,
        double acc = 10,
        PlanActivity reported = PlanActivity.unknown}) =>
    d.onFix(
      reported: reported,
      now: _at(sec),
      speedMps: speed,
      isMoving: moving,
      lat: _north(meters),
      lng: -73.98,
      accuracy: acc,
    );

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

    test('15+ mph that the move confirms starts it, even if the library '
        'says still', () {
      final d = PlanDriveDetector();
      expect(_read(d, 0, 0, speed: 13, reported: PlanActivity.still), isNull,
          reason: 'nothing to confirm the first reading against');
      expect(_read(d, 15, 195, speed: 13, reported: PlanActivity.still),
          PlanDriveEvent.started);
    });
  });

  group('PlanDriveDetector: a speed must match the move', () {
    test('stuck at 30 mph while standing still: no drive', () {
      final d = PlanDriveDetector();
      for (var sec = 0; sec <= 3600; sec += 15) {
        // GPS jitter of a few meters, speed stuck at 13.4 m/s.
        expect(_read(d, sec, (sec % 30 == 0) ? 0 : 4, speed: 13.4), isNull,
            reason: 'at $sec s');
      }
      expect(d.isDriving, isFalse);
    });

    test('a single speed spike: no drive', () {
      final d = PlanDriveDetector();
      _read(d, 0, 0, speed: 0.5, moving: true);
      expect(_read(d, 15, 12, speed: 25, moving: true), isNull);
      expect(_read(d, 30, 24, speed: 1.4, moving: true), isNull);
      expect(d.isDriving, isFalse);
    });

    test('a real drive starts as before (second reading confirms)', () {
      final d = PlanDriveDetector();
      expect(_read(d, 0, 0, speed: 13, moving: true), isNull);
      expect(_read(d, 15, 195, speed: 13, moving: true),
          PlanDriveEvent.started);
    });

    test('a slow move under half the speed does not count', () {
      final d = PlanDriveDetector();
      _read(d, 0, 0, speed: 13);
      // 13 m/s for 15 s claims 195 m; half is 97.5 m.
      expect(_read(d, 15, 95, speed: 13), isNull);
      expect(_read(d, 30, 195, speed: 13), PlanDriveEvent.started);
    });

    test('a move inside both readings\' accuracy does not count', () {
      final d = PlanDriveDetector();
      // 1 s apart at 13 m/s: 13 m moved, but accuracy 10 + 10 m.
      _read(d, 0, 0, speed: 13);
      expect(_read(d, 1, 13, speed: 13), isNull);
      // With 5 m readings the same move counts.
      final sharp = PlanDriveDetector();
      _read(sharp, 0, 0, speed: 13, acc: 5);
      expect(_read(sharp, 1, 13, speed: 13, acc: 5), PlanDriveEvent.started);
    });

    test('previous reading over 10 min old: wait for the next to confirm',
        () {
      final d = PlanDriveDetector();
      _read(d, 0, 0);
      // 11 min later, 8.6 km away at 13 m/s: too old to confirm.
      expect(_read(d, 660, 8600, speed: 13), isNull);
      expect(d.unconfirmedDrivingSpeed, isTrue);
      // The next reading, 15 s later, confirms it.
      expect(_read(d, 675, 8795, speed: 13), PlanDriveEvent.started);
      expect(d.unconfirmedDrivingSpeed, isFalse);
    });

    test('readings 2 min 5 s apart during a real drive: the drive starts',
        () {
      final d = PlanDriveDetector();
      _read(d, 0, 0, speed: 13, moving: true);
      // 125 s at 13 m/s = 1625 m.
      expect(_read(d, 125, 1625, speed: 13, moving: true),
          PlanDriveEvent.started);
    });

    test('stuck speed on a still phone, readings 2 min apart: no drive', () {
      final d = PlanDriveDetector();
      for (var sec = 0; sec <= 7200; sec += 120) {
        // Cell/Wi-Fi jitter up to 40 m, accuracy 30 m, speed stuck.
        expect(
            _read(d, sec, (sec ~/ 120).isEven ? 0 : 40,
                speed: 13.4, acc: 30),
            isNull,
            reason: 'at $sec s');
        expect(d.unconfirmedDrivingSpeed, isTrue,
            reason: 'asks for a GPS check (the engine limits how often)');
      }
      expect(d.isDriving, isFalse);
    });

    test('a jump that would match the speed over 10 min still needs half',
        () {
      // 9 min apart at a claimed 13.4 m/s needs 3.6 km; a 1 km cell jump
      // doesn't count.
      final d = PlanDriveDetector();
      _read(d, 0, 0, acc: 30);
      expect(_read(d, 540, 1000, speed: 13.4, acc: 30), isNull);
    });

    test('a speed without a position never counts', () {
      final d = PlanDriveDetector();
      expect(d.onFix(reported: PlanActivity.unknown, now: _t0, speedMps: 20),
          isNull);
      expect(d.onFix(reported: PlanActivity.unknown, now: _at(15), speedMps: 20),
          isNull);
      expect(d.isDriving, isFalse);
    });

    test('stuck speed after parking: the drive still ends after 10 min', () {
      final d = PlanDriveDetector();
      _read(d, 0, 0, speed: 13, moving: true);
      _read(d, 15, 195, speed: 13, moving: true);
      expect(d.isDriving, isTrue);
      // Parked at 195 m from 30 s on; GPS speed stuck at 13 m/s.
      PlanDriveEvent? ended;
      int? endedAt;
      for (var sec = 30; sec <= 30 + 900; sec += 15) {
        final e = _read(d, sec, 195, speed: 13, moving: false);
        if (e == PlanDriveEvent.ended) {
          ended = e;
          endedAt = sec;
          break;
        }
      }
      expect(ended, PlanDriveEvent.ended);
      expect(endedAt, 30 + 600);
      expect(d.stoppedAt, _at(30));
    });

    test('the previous reading survives save and load (killed app)', () {
      final a = PlanDriveDetector();
      _read(a, 0, 0, speed: 13);
      final b = PlanDriveDetector()..loadJson(a.toJson());
      expect(_read(b, 15, 195, speed: 13), PlanDriveEvent.started);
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
      expect(_read(d, 900, 0, speed: 15), isNull);
      expect(_read(d, 915, 225, speed: 15), PlanDriveEvent.started);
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
