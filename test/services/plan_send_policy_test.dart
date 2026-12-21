import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grid_frontend/services/location/location_update.dart';
import 'package:grid_frontend/services/location/plan_send_policy.dart';

final _t0 = DateTime.utc(2026, 1, 5, 14);

LocationUpdate _fix(
  double lat,
  double lng, {
  bool moving = true,
  double accuracy = 10,
  double speed = 1.4,
  DateTime? at,
}) =>
    LocationUpdate(
      latitude: lat,
      longitude: lng,
      accuracy: accuracy,
      speed: speed,
      heading: 0,
      altitude: 0,
      timestamp: at ?? _t0,
      isMoving: moving,
    );

/// Moves [meters] north of the base point (~111,132 m per degree).
double _north(double meters) => 40.75 + meters / 111132.0;

/// Reads a GPX test route into (lat, lng, time) points.
List<(double, double, DateTime)> _readGpx(String path) {
  final text = File(path).readAsStringSync();
  final re = RegExp(
      r'<trkpt lat="([^"]+)" lon="([^"]+)"><time>([^<]+)</time>');
  return [
    for (final m in re.allMatches(text))
      (
        double.parse(m.group(1)!),
        double.parse(m.group(2)!),
        DateTime.parse(m.group(3)!),
      ),
  ];
}

void main() {
  group('PlanSendPolicy', () {
    test('sends the first fix', () {
      final p = PlanSendPolicy();
      expect(p.shouldPost(_fix(40.75, -73.98), _t0), isTrue);
    });

    test('during a drive the 15-min update goes out without a move', () {
      final p = PlanSendPolicy();
      p.shouldPost(_fix(_north(0), -73.98), _t0);
      // Stuck in traffic: same spot, not moving.
      final stuck = _fix(_north(0), -73.98, moving: false, speed: 0);
      expect(
          p.shouldPost(stuck, _t0.add(const Duration(minutes: 13, seconds: 59)),
              driving: true),
          isFalse);
      expect(p.shouldPost(stuck, _t0.add(const Duration(minutes: 14)),
              driving: true),
          isTrue);
      // And again 14 min after that one, still stuck.
      expect(p.shouldPost(stuck, _t0.add(const Duration(minutes: 27)),
              driving: true),
          isFalse);
      expect(p.shouldPost(stuck, _t0.add(const Duration(minutes: 28)),
              driving: true),
          isTrue);
    });

    test('outside a drive, the same standstill sends nothing', () {
      final p = PlanSendPolicy();
      p.shouldPost(_fix(_north(0), -73.98), _t0);
      final still = _fix(_north(0), -73.98, moving: false, speed: 0);
      for (var min = 14; min <= 60; min++) {
        expect(p.shouldPost(still, _t0.add(Duration(minutes: min))), isFalse,
            reason: 'minute $min');
      }
    });

    test('never sends just because time passed while still', () {
      final p = PlanSendPolicy();
      p.shouldPost(_fix(40.75, -73.98), _t0);
      for (var min = 1; min <= 120; min++) {
        final at = _t0.add(Duration(minutes: min));
        expect(p.shouldPost(_fix(40.75, -73.98, moving: false), at), isFalse,
            reason: 'minute $min');
      }
    });

    test('waits 15 minutes (1 min slack) between latest-location uploads',
        () {
      final p = PlanSendPolicy();
      p.shouldPost(_fix(_north(0), -73.98), _t0);
      // Far away but under 14 min later: not yet.
      expect(
          p.shouldPost(_fix(_north(1000), -73.98),
              _t0.add(const Duration(minutes: 13, seconds: 59))),
          isFalse);
      // 14 min (inside the slack) and moved: send.
      expect(
          p.shouldPost(_fix(_north(1000), -73.98),
              _t0.add(const Duration(minutes: 14))),
          isTrue);
    });

    test('readings a little under 15 min apart still send every reading',
        () {
      // Killed-app style: one reading per check, each landing a bit early.
      // Without the slack each one would be skipped and sends would come
      // every 30 min.
      final p = PlanSendPolicy();
      var at = _t0;
      p.shouldPost(_fix(_north(0), -73.98), at);
      for (var i = 1; i <= 6; i++) {
        at = at.add(const Duration(minutes: 14, seconds: 58));
        expect(p.shouldPost(_fix(_north(500.0 * i), -73.98), at), isTrue,
            reason: 'reading $i');
      }
    });

    test('the slack does not skip the actual-move check', () {
      final p = PlanSendPolicy();
      p.shouldPost(_fix(_north(0), -73.98), _t0);
      final at = _t0.add(const Duration(minutes: 14, seconds: 30));
      expect(p.shouldPost(_fix(_north(10), -73.98), at), isFalse);
      expect(p.shouldPost(_fix(_north(100), -73.98, moving: false), at),
          isFalse);
    });

    test('the slack is kept after a save and load (killed app)', () {
      final p = PlanSendPolicy();
      p.shouldPost(_fix(_north(0), -73.98), _t0);
      final q = PlanSendPolicy()..loadJson(p.toJson());
      expect(
          q.shouldPost(_fix(_north(1000), -73.98),
              _t0.add(const Duration(minutes: 13, seconds: 30))),
          isFalse);
      expect(
          q.shouldPost(_fix(_north(1000), -73.98),
              _t0.add(const Duration(minutes: 14))),
          isTrue);
    });

    test('after 15 minutes, still requires an actual move', () {
      final p = PlanSendPolicy();
      p.shouldPost(_fix(_north(0), -73.98), _t0);
      final later = _t0.add(const Duration(minutes: 20));
      // Moving but only 15 m away: under the 20 m minimum.
      expect(p.shouldPost(_fix(_north(15), -73.98), later), isFalse);
      // 25 m away but sensors say still: GPS drift, not movement.
      expect(p.shouldPost(_fix(_north(25), -73.98, moving: false), later),
          isFalse);
      // 25 m away, moving, but accuracy is 40 m: could be noise.
      expect(p.shouldPost(_fix(_north(25), -73.98, accuracy: 40), later),
          isFalse);
      // 60 m away, moving, accuracy 40 m: a real move.
      expect(p.shouldPost(_fix(_north(60), -73.98, accuracy: 40), later),
          isTrue);
    });

    test('distance is measured from the last SENT point, so slow moves add up',
        () {
      final p = PlanSendPolicy();
      p.shouldPost(_fix(_north(0), -73.98), _t0);
      // Creep 5 m every minute: each step is tiny, the total is not.
      DateTime? sentAt;
      for (var min = 1; min <= 16; min++) {
        final at = _t0.add(Duration(minutes: min));
        if (p.shouldPost(_fix(_north(5.0 * min), -73.98), at)) sentAt ??= at;
      }
      expect(sentAt, _t0.add(const Duration(minutes: 14)),
          reason: '70 m from the last sent point once 14 minutes (15 minus '
              'the slack) have passed');
    });

    test('sends one final update when the person stops', () {
      final p = PlanSendPolicy();
      p.shouldPost(_fix(_north(0), -73.98), _t0);
      p.onMotionChanged(false);
      final at = _t0.add(const Duration(minutes: 3));
      expect(p.shouldPost(_fix(_north(200), -73.98, moving: false), at), isTrue,
          reason: 'arrival spot goes out right away');
      expect(
          p.shouldPost(_fix(_north(200), -73.98, moving: false),
              at.add(const Duration(minutes: 1))),
          isFalse,
          reason: 'only once');
    });

    test('the stop update is an important moment (beats the 10 m filter)',
        () {
      final p = PlanSendPolicy();
      p.shouldPost(_fix(_north(0), -73.98), _t0);
      expect(p.lastPostImportant, isFalse, reason: 'first fix is routine');
      p.onMotionChanged(false);
      // Stopped right where the last update was sent (0 m moved).
      expect(
          p.shouldPost(_fix(_north(0), -73.98, moving: false),
              _t0.add(const Duration(minutes: 3))),
          isTrue);
      expect(p.lastPostImportant, isTrue);
      // A routine 15-minute update after a real move is not.
      expect(
          p.shouldPost(_fix(_north(500), -73.98),
              _t0.add(const Duration(minutes: 20))),
          isTrue);
      expect(p.lastPostImportant, isFalse);
    });

    test('a drive keep-alive without a move is important; with one, not', () {
      final p = PlanSendPolicy();
      p.shouldPost(_fix(_north(0), -73.98), _t0);
      expect(
          p.shouldPost(_fix(_north(0), -73.98, moving: false),
              _t0.add(const Duration(minutes: 15)),
              driving: true),
          isTrue);
      expect(p.lastPostImportant, isTrue);
      expect(
          p.shouldPost(_fix(_north(900), -73.98),
              _t0.add(const Duration(minutes: 30)),
              driving: true),
          isTrue);
      expect(p.lastPostImportant, isFalse);
    });

    test('a stop before anything was sent does not add an extra send', () {
      final p = PlanSendPolicy();
      p.onMotionChanged(false);
      expect(p.shouldPost(_fix(40.75, -73.98), _t0), isTrue); // first fix
      expect(
          p.shouldPost(_fix(40.75, -73.98, moving: false),
              _t0.add(const Duration(minutes: 1))),
          isFalse);
    });
  });

  group('PlanActivityResolver (unknown-activity rule)', () {
    test('a reported activity wins', () {
      final r = PlanActivityResolver();
      expect(r.resolve(reported: PlanActivity.driving, now: _t0),
          PlanActivity.driving);
    });

    test('unknown uses the last activity from the past few minutes', () {
      final r = PlanActivityResolver();
      r.resolve(reported: PlanActivity.driving, now: _t0);
      expect(
          r.resolve(
              reported: PlanActivity.unknown,
              now: _t0.add(const Duration(minutes: 4)),
              speedMps: 1.0),
          PlanActivity.driving);
    });

    test('stale history falls back to speed, then motion', () {
      final r = PlanActivityResolver();
      r.resolve(reported: PlanActivity.driving, now: _t0);
      final later = _t0.add(const Duration(minutes: 10));
      expect(
          r.resolve(reported: PlanActivity.unknown, now: later, speedMps: 9),
          PlanActivity.driving);
      expect(
          r.resolve(
              reported: PlanActivity.unknown,
              now: later,
              speedMps: 1.2,
              isMoving: true),
          PlanActivity.walking);
      expect(
          r.resolve(
              reported: PlanActivity.unknown,
              now: later,
              speedMps: 0,
              isMoving: false),
          PlanActivity.still);
    });

    test('nothing to go on means walking', () {
      final r = PlanActivityResolver();
      expect(r.resolve(reported: PlanActivity.unknown, now: _t0),
          PlanActivity.walking);
    });
  });

  group('PlanSendPolicy on the GPX test routes', () {
    test('01 stationary jitter: only the first fix is sent', () {
      final pts = _readGpx('test_routes/edge_cases/01_stationary_jitter.gpx');
      expect(pts, isNotEmpty);
      final p = PlanSendPolicy();
      var sends = 0;
      for (final (lat, lng, t) in pts) {
        // Sitting still: sensors say not moving; GPS noise around 20 m.
        if (p.shouldPost(_fix(lat, lng, moving: false, accuracy: 25), t)) {
          sends++;
        }
      }
      expect(sends, 1);
    });

    test('02 walk to store: uploads at least 14 min apart (15 minus slack)',
        () {
      final pts = _readGpx('test_routes/normal/02_walk_to_store.gpx');
      final p = PlanSendPolicy();
      final sentAt = <DateTime>[];
      for (final (lat, lng, t) in pts) {
        if (p.shouldPost(_fix(lat, lng), t)) sentAt.add(t);
      }
      final minutes = pts.last.$3.difference(pts.first.$3).inMinutes;
      expect(sentAt.first, pts.first.$3);
      for (var i = 1; i < sentAt.length; i++) {
        expect(sentAt[i].difference(sentAt[i - 1]).inMinutes,
            greaterThanOrEqualTo(14));
      }
      expect(sentAt.length, lessThanOrEqualTo(minutes ~/ 14 + 1));
    });
  });
}
