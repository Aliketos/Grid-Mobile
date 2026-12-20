import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grid_frontend/screens/map/native_drive_trails.dart';
import 'package:grid_frontend/services/location/location_update.dart';
import 'package:grid_frontend/services/location/plan_engine.dart';
import 'package:grid_frontend/services/location/plan_reading_level.dart';
import 'package:grid_frontend/services/trips/trip_math.dart';
import 'package:grid_frontend/services/trips/trip_models.dart';
import 'package:grid_frontend/services/trips/trip_recorder.dart';

const _mph = 0.44704; // m/s per mph
final _t0 = DateTime.utc(2026, 1, 5, 14); // a Monday

/// In-memory [TripStore] for tests.
class _MemStore implements TripStore {
  final pts = <String, List<TripPoint>>{};
  final trips = <String, Trip>{}; // key: user|id

  @override
  Future<void> addPoint(String tripId, TripPoint p) async =>
      pts.putIfAbsent(tripId, () => []).add(p);
  @override
  Future<List<TripPoint>> points(String tripId) async =>
      List.of(pts[tripId] ?? const []);
  @override
  Future<void> deletePoints(String tripId) async => pts.remove(tripId);
  @override
  Future<void> saveTrip(Trip t) async => trips['${t.userId}|${t.id}'] = t;
  @override
  Future<void> deleteTrip(String userId, String tripId) async =>
      trips.remove('$userId|$tripId');
  @override
  Future<Trip?> latestTrip(String userId) async {
    final mine = trips.values.where((t) => t.userId == userId).toList()
      ..sort((a, b) => b.startedAt.compareTo(a.startedAt));
    return mine.isEmpty ? null : mine.first;
  }
}

/// [meters] north of a base point (~111,132 m per degree).
double _north(double meters) => 40.75 + meters / 111132.0;

TripPoint _p(int sec, double northM,
        {double speed = 13, double acc = 5}) =>
    TripPoint(
      at: _t0.add(Duration(seconds: sec)),
      lat: _north(northM),
      lng: -73.98,
      speed: speed,
      accuracy: acc,
    );

LocationUpdate _fix(DateTime at, double lat, double lng,
        {double speed = 0, bool moving = false, double acc = 5,
        bool? charging}) =>
    LocationUpdate(
      latitude: lat,
      longitude: lng,
      accuracy: acc,
      speed: speed,
      heading: 0,
      altitude: 0,
      timestamp: at,
      isMoving: moving,
      isCharging: charging,
    );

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

/// Plays a GPX route through the real plan engine + recorder, like the
/// app does (speed from consecutive points, as GPS would report it), then
/// leaves the phone parked until the drive ends. Returns kept trips.
Future<List<Trip>> _replay(String path, {bool charging = false}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final store = _MemStore();
  var now = _t0;
  final recorder = TripRecorder(store, prefs, clock: () => now);
  final engine = PlanEngine();
  final pts = _readGpx(path);
  final kept = <Trip>[];
  for (var i = 0; i < pts.length; i++) {
    final (lat, lng, t) = pts[i];
    var speed = 0.0;
    if (i > 0) {
      final (plat, plng, pt) = pts[i - 1];
      final secs = t.difference(pt).inMilliseconds / 1000.0;
      if (secs > 0) speed = haversineMeters(plat, plng, lat, lng) / secs;
    }
    now = t;
    final fix = _fix(t, lat, lng,
        speed: speed, moving: speed > 0.5, charging: charging);
    final d = engine.onFix(fix, t);
    if (d.driveEvent != null) {
      final trip =
          await recorder.onDriveEvent(d.driveEvent!, stoppedAt: d.stoppedAt);
      if (trip != null) kept.add(trip);
    }
    await recorder.onFix(fix);
  }
  // Parked: sensors say still, then time passes.
  final last = pts.last.$3;
  now = last;
  engine.onMotion(false, last);
  for (var m = 1; m <= 15; m++) {
    now = last.add(Duration(minutes: m));
    final d = engine.tick(now);
    final e = d.driveEvent;
    if (e != null) {
      final trip = await recorder.onDriveEvent(e, stoppedAt: d.stoppedAt);
      if (trip != null) kept.add(trip);
    }
  }
  return kept;
}

void main() {
  group('TripMath', () {
    test('drops inaccurate points and impossible jumps', () {
      final c = TripMath.clean([
        _p(0, 0),
        _p(2, 26),
        _p(4, 52, acc: 45), // too inaccurate
        _p(6, 600), // 548 m in 4 s: impossible
        _p(8, 104),
      ]);
      expect(c.map((p) => p.at.second), [0, 2, 8]);
    });

    test('distance adds up along the path', () {
      final d = TripMath.distanceMeters([_p(0, 0), _p(10, 100), _p(20, 300)]);
      expect(d, closeTo(300, 1));
    });

    test('jitter between close readings does not add distance', () {
      // 60 readings 5 m apart going north, each 4 m off to alternate sides.
      final pts = [
        for (var i = 0; i <= 60; i++)
          TripPoint(
            at: _t0.add(Duration(seconds: i)),
            lat: _north(i * 5.0),
            lng: -73.98 + (i.isEven ? 4 : -4) / 84400.0,
            speed: 5,
            accuracy: 5,
          ),
      ];
      // Summing every step would give ~566 m.
      var raw = 0.0;
      for (var i = 1; i < pts.length; i++) {
        raw += haversineMeters(
            pts[i - 1].lat, pts[i - 1].lng, pts[i].lat, pts[i].lng);
      }
      expect(raw, greaterThan(500));
      expect(TripMath.distanceMeters(pts), closeTo(300, 25));
    });

    test('top speed must be held 5 s across readings; one spike is ignored',
        () {
      final pts = [
        for (var s = 0; s <= 20; s += 2)
          _p(s, s * 18.0, speed: s == 10 ? 42 : 18),
      ];
      expect(TripMath.topSpeedMps(pts), closeTo(18, 0.01));
    });

    test('top speed is null with only one reading', () {
      expect(TripMath.topSpeedMps([_p(0, 0)]), isNull);
    });

    test('top speed counts readings 15 s apart (killed app)', () {
      final pts = [
        _p(0, 0, speed: 20),
        _p(15, 300, speed: 25),
        _p(30, 675, speed: 24),
      ];
      expect(TripMath.topSpeedMps(pts), closeTo(24, 0.01));
    });

    test('simplify keeps the ends and corners, drops straight stretches',
        () {
      final straight = [for (var i = 0; i <= 50; i++) _p(i, i * 20.0)];
      expect(TripMath.simplify(straight).length, 2);
      // An L-shape: north 500 m, then east 500 m.
      final l = [
        for (var i = 0; i <= 25; i++) _p(i, i * 20.0),
        for (var i = 1; i <= 25; i++)
          TripPoint(
            at: _t0.add(Duration(seconds: 25 + i)),
            lat: _north(500),
            lng: -73.98 + i * 20 / 84400.0,
            speed: 13,
            accuracy: 5,
          ),
      ];
      final s = TripMath.simplify(l);
      expect(s.length, 3);
      expect(s.first.at, l.first.at);
      expect(s.last.at, l.last.at);
    });

    test('trips under 0.3 mi are not kept', () {
      expect(
          TripMath.build(
              id: 'a', userId: 'u', points: [_p(0, 0), _p(30, 400)]),
          isNull);
      expect(
          TripMath.build(
              id: 'a', userId: 'u', points: [_p(0, 0), _p(30, 600)]),
          isNotNull);
    });

    test('weeks start on Monday', () {
      // Sunday Jan 11 2026 belongs to the week of Monday Jan 5.
      final sunday = DateTime(2026, 1, 11, 23, 30);
      expect(TripMath.weekStart(sunday), DateTime(2026, 1, 5));
      expect(TripMath.weekStart(DateTime(2026, 1, 12, 0, 5)),
          DateTime(2026, 1, 12));
    });
  });

  group('TripWeek', () {
    Trip trip(DateTime start, double meters, double? top) => Trip(
          id: '${start.millisecondsSinceEpoch}',
          userId: 'u',
          startedAt: start,
          endedAt: start.add(const Duration(minutes: 20)),
          distanceMeters: meters,
          topSpeedMps: top,
          path: [PathPoint(1, 1, start), PathPoint(1.1, 1, start)],
        );

    test('groups by week, newest first, with totals', () {
      final now = DateTime(2026, 1, 14, 12); // Wednesday
      final weeks = TripWeek.group([
        trip(DateTime(2026, 1, 13, 8), 5000, 20),
        trip(DateTime(2026, 1, 12, 8), 3000, 25),
        trip(DateTime(2026, 1, 7, 8), 1000, null),
      ], now);
      expect(weeks.map((w) => w.start),
          [DateTime(2026, 1, 12), DateTime(2026, 1, 5)]);
      expect(weeks.first.drives, 2);
      expect(weeks.first.totalMeters, 8000);
      expect(weeks.first.topSpeedMps, 25);
      expect(weeks.first.trips.first.startedAt, DateTime(2026, 1, 13, 8));
      expect(weeks.last.topSpeedMps, isNull);
    });

    test('this week is listed even with no drives yet', () {
      final now = DateTime(2026, 1, 14, 12);
      final weeks = TripWeek.group([trip(DateTime(2026, 1, 7), 1000, 9)], now);
      expect(weeks.first.start, DateTime(2026, 1, 12));
      expect(weeks.first.drives, 0);
    });
  });

  group('Trip message', () {
    final trip = TripMath.build(
      id: 'abc',
      userId: 'me',
      points: [for (var s = 0; s <= 120; s += 2) _p(s, s * 13.0)],
    )!;

    test('round trip keeps the summary and path', () {
      final content = trip.toMessageContent();
      expect(content['msgtype'], 'm.grid.trip');
      final back = Trip.fromMessageContent(content, userId: '@a:x');
      expect(back, isNotNull);
      expect(back!.id, 'abc');
      expect(back.userId, '@a:x');
      expect(back.startedAt, trip.startedAt);
      expect(back.endedAt, trip.endedAt);
      expect(back.distanceMeters, closeTo(trip.distanceMeters, 1));
      expect(back.topSpeedMps, closeTo(13, 0.1));
      expect(back.path.length, trip.path.length);
      expect(back.end.lat, closeTo(trip.end.lat, 0.00001));
    });

    test('malformed messages are ignored, not crashed on', () {
      Map<String, dynamic> withTrip(Map<String, dynamic> change) {
        final c = trip.toMessageContent();
        final t = Map<String, dynamic>.from(c['trip'] as Map)..addAll(change);
        return {...c, 'trip': t};
      }

      for (final bad in [
        <String, dynamic>{},
        {'trip': 'nope'},
        withTrip({'id': ''}),
        withTrip({'start': 'yesterday'}),
        withTrip({'end': '2020-01-01T00:00:00Z'}), // before start
        withTrip({'dist_m': -5}),
        withTrip({'path': []}),
        withTrip({
          'path': [
            [91, 0, 0]
          ]
        }),
        withTrip({
          'path': [
            ['a', 0, 0]
          ]
        }),
        withTrip({
          'path': [
            [0, 0]
          ]
        }),
      ]) {
        expect(Trip.fromMessageContent(bad, userId: 'u'), isNull,
            reason: '$bad');
      }
    });

    test('an absurd top speed is dropped, the trip is kept', () {
      final c = trip.toMessageContent();
      (c['trip'] as Map)['top_mps'] = 9999;
      final back = Trip.fromMessageContent(c, userId: 'u')!;
      expect(back.topSpeedMps, isNull);
    });
  });

  group('TripRecorder', () {
    late SharedPreferences prefs;
    late _MemStore store;
    late DateTime now;
    late TripRecorder rec;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      store = _MemStore();
      now = _t0;
      rec = TripRecorder(store, prefs, clock: () => now);
    });

    Future<void> drive(int fromSec, int toSec, double fromM,
        {int step = 2, double mps = 13, bool? charging}) async {
      for (var s = fromSec; s <= toSec; s += step) {
        now = _t0.add(Duration(seconds: s));
        await rec.onFix(_fix(now, _north(fromM + (s - fromSec) * mps), -73.98,
            speed: mps, moving: true, charging: charging));
      }
    }

    test('records a drive and keeps it', () async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0);
      now = _t0.add(const Duration(minutes: 7));
      final trip = await rec.onDriveEvent(PlanDriveEvent.ended);
      expect(trip, isNotNull);
      expect(trip!.userId, selfTripUserId);
      expect(trip.distanceMeters, closeTo(1560, 60));
      expect(store.trips, hasLength(1));
      expect(rec.activeTripId, isNull);
    });

    test('on battery a point about every 50 m; charging every reading',
        () async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0); // 13 m every 2 s
      final id = rec.activeTripId!;
      final battery = store.pts[id]!.length;
      expect(battery, inInclusiveRange(30, 34)); // 1560 m / 50 m

      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      store = _MemStore();
      rec = TripRecorder(store, prefs, clock: () => now);
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0, charging: true);
      expect(store.pts[rec.activeTripId!]!.length, 61);
    });

    test('the reading before the drive was noticed is the start', () async {
      now = _t0.subtract(const Duration(minutes: 3));
      await rec.onFix(_fix(now, _north(-200), -73.98));
      now = _t0;
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0);
      final trip = (await rec.onDriveEvent(PlanDriveEvent.ended))!;
      expect(trip.start.lat, closeTo(_north(-200), 0.00001));
    });

    test('an old reading (over 6 min) is not used as the start', () async {
      now = _t0.subtract(const Duration(minutes: 20));
      await rec.onFix(_fix(now, _north(-5000), -73.98));
      now = _t0;
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0);
      final trip = (await rec.onDriveEvent(PlanDriveEvent.ended))!;
      expect(trip.start.lat, closeTo(_north(0), 0.00001));
    });

    test('a drive starting within 10 min of the last stop continues it',
        () async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0);
      final first = (await rec.onDriveEvent(PlanDriveEvent.ended))!;
      // 4 minutes after the last point, drive on.
      now = _t0.add(const Duration(seconds: 120 + 240));
      await rec.onDriveEvent(PlanDriveEvent.started);
      expect(rec.activeTripId, first.id);
      await drive(360, 480, 1560);
      final merged = (await rec.onDriveEvent(PlanDriveEvent.ended))!;
      expect(merged.id, first.id);
      expect(merged.distanceMeters, greaterThan(first.distanceMeters * 1.8));
      expect(store.trips, hasLength(1), reason: 'replaced, not added');
    });

    // Drive 0-120 s (1560 m north), then parked at 1560 m until 720 s
    // with readings every 15 s, one of them a 70 m GPS jump at 400 s.
    Future<void> driveThenPark() async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0);
      for (var sec = 135; sec <= 720; sec += 15) {
        now = _t0.add(Duration(seconds: sec));
        final jump = sec == 400 ? 70.0 : 0.0;
        await rec.onFix(_fix(now, _north(1560 + jump), -73.98));
      }
    }

    test('a parked trip ends where and when the car stopped', () async {
      await driveThenPark();
      // Noticed at 720 s (10 min parked); the car stopped at 135 s.
      final trip = (await rec.onDriveEvent(PlanDriveEvent.ended,
          stoppedAt: _t0.add(const Duration(seconds: 135))))!;
      expect(trip.endedAt.toUtc(), _t0.add(const Duration(seconds: 135)));
      expect(trip.duration, const Duration(seconds: 135));
      expect(trip.distanceMeters, closeTo(1560, 60),
          reason: 'the parked GPS jump is left out');
      expect(trip.path.last.lat, closeTo(_north(1560), 1e-4));
    });

    test('without a stop time it ends at the last reading (as before)',
        () async {
      await driveThenPark();
      final trip = (await rec.onDriveEvent(PlanDriveEvent.ended))!;
      expect(trip.endedAt.toUtc(), _t0.add(const Duration(seconds: 720)));
    });

    test('walked away: the trip ends at the car, not where the walk went',
        () async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0);
      // Walk on north at 1.4 m/s for 2.5 min (about 210 m).
      for (var sec = 122; sec <= 270; sec += 4) {
        now = _t0.add(Duration(seconds: sec));
        await rec.onFix(_fix(now, _north(1560 + (sec - 120) * 1.4), -73.98,
            speed: 1.4, moving: true));
      }
      final trip = (await rec.onDriveEvent(PlanDriveEvent.ended,
          stoppedAt: _t0.add(const Duration(seconds: 122))))!;
      // The kept reading at or just before the stop (one per 15 s).
      final endSec = trip.endedAt.difference(_t0).inSeconds;
      expect(endSec, inInclusiveRange(107, 122));
      expect(trip.distanceMeters, closeTo(1560, 60));
    });

    test('the recent-readings list stays small on a long charging drive',
        () async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 3600, 0, step: 1, mps: 20, charging: true);
      final state = jsonDecode(prefs.getString(TripRecorder.prefsKey)!) as Map;
      // 12 min at one per 15 s.
      expect((state['recent'] as List).length, inInclusiveRange(48, 50));
    });

    // One merge rule: a new drive starting within 10 min of the last
    // trip's stop time continues it, however that trip ended.

    // Drive 0-120 s, then walk away; the walk-away end is noticed 2 min
    // after the walking began (at 120 s).
    Future<Trip> driveThenWalkAway() async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0);
      for (var sec = 135; sec <= 240; sec += 15) {
        now = _t0.add(Duration(seconds: sec));
        await rec.onFix(_fix(now, _north(1560 + (sec - 120) * 1.4), -73.98,
            speed: 1.4, moving: true));
      }
      return (await rec.onDriveEvent(PlanDriveEvent.ended,
          stoppedAt: _t0.add(const Duration(seconds: 120))))!;
    }

    test('walk-away, back in 8 min: one trip', () async {
      final first = await driveThenWalkAway();
      expect(first.endedAt.toUtc(), _t0.add(const Duration(seconds: 120)));
      now = first.endedAt.add(const Duration(minutes: 8));
      await rec.onDriveEvent(PlanDriveEvent.started);
      expect(rec.activeTripId, first.id);
      await drive(600, 720, 1560);
      final merged = (await rec.onDriveEvent(PlanDriveEvent.ended))!;
      expect(merged.id, first.id);
      expect(store.trips, hasLength(1));
    });

    test('walk-away, back in 12 min: two trips', () async {
      final first = await driveThenWalkAway();
      now = first.endedAt.add(const Duration(minutes: 12));
      await rec.onDriveEvent(PlanDriveEvent.started);
      expect(rec.activeTripId, isNot(first.id));
      await drive(840, 960, 1560);
      await rec.onDriveEvent(PlanDriveEvent.ended);
      expect(store.trips, hasLength(2));
    });

    test('the merge counts from the stop, not when the end was noticed',
        () async {
      // Parked: stopped at 135 s, end noticed at 720 s (10 min later).
      await driveThenPark();
      now = _t0.add(const Duration(seconds: 720));
      final first = (await rec.onDriveEvent(PlanDriveEvent.ended,
          stoppedAt: _t0.add(const Duration(seconds: 135))))!;
      // 2 min after the end was noticed is 11.75 min after the stop.
      now = _t0.add(const Duration(seconds: 720 + 120));
      await rec.onDriveEvent(PlanDriveEvent.started);
      expect(rec.activeTripId, isNot(first.id));
    });

    test('silent end (killed app): same rule, counted from the last reading',
        () async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0);
      // No readings; the end is noticed 10 min after the last one.
      now = _t0.add(const Duration(seconds: 720));
      final first = (await rec.onDriveEvent(PlanDriveEvent.ended,
          stoppedAt: _t0.add(const Duration(seconds: 120))))!;
      expect(first.endedAt.toUtc(), _t0.add(const Duration(seconds: 120)));
      // The reading that noticed the silence also starts a drive: exactly
      // 10 min after the stop, still within the rule.
      await rec.onDriveEvent(PlanDriveEvent.started);
      expect(rec.activeTripId, first.id);
    });

    test('a drive 10+ min after the last stop is a new trip', () async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0);
      final first = (await rec.onDriveEvent(PlanDriveEvent.ended))!;
      now = _t0.add(const Duration(seconds: 120 + 601));
      await rec.onDriveEvent(PlanDriveEvent.started);
      expect(rec.activeTripId, isNot(first.id));
    });

    test('a short shuffle is discarded with its points', () async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 20, 0); // 260 m
      final id = rec.activeTripId!;
      expect(await rec.onDriveEvent(PlanDriveEvent.ended), isNull);
      expect(store.trips, isEmpty);
      expect(store.pts[id], isNull);
    });

    test('state survives a new recorder (app killed mid-drive)', () async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 60, 0);
      // Killed-app handler: new recorder, same prefs and store.
      final rec2 = TripRecorder(store, prefs, clock: () => now);
      expect(rec2.activeTripId, rec.activeTripId);
      for (var s = 62; s <= 120; s += 2) {
        now = _t0.add(Duration(seconds: s));
        await rec2.onFix(_fix(now, _north(s * 13.0), -73.98,
            speed: 13, moving: true));
      }
      final trip = (await rec2.onDriveEvent(PlanDriveEvent.ended))!;
      expect(trip.distanceMeters, closeTo(1560, 60));
    });

    test('a drive that never ended is closed when the next one starts',
        () async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 120, 0);
      final stale = rec.activeTripId;
      // No "ended" (plan rules switched off). Two days later, a new drive.
      now = _t0.add(const Duration(days: 2));
      final closed = await rec.onDriveEvent(PlanDriveEvent.started);
      expect(closed?.id, stale, reason: 'old trip kept and returned to send');
      expect(rec.activeTripId, isNot(stale));
      expect(closed!.endedAt, _t0.add(const Duration(seconds: 120)));
    });

    test('a start during the same drive keeps recording it', () async {
      await rec.onDriveEvent(PlanDriveEvent.started);
      await drive(0, 60, 0);
      final id = rec.activeTripId;
      expect(await rec.onDriveEvent(PlanDriveEvent.started), isNull);
      expect(rec.activeTripId, id);
    });

    test('ended without a start does nothing', () async {
      expect(await rec.onDriveEvent(PlanDriveEvent.ended), isNull);
    });
  });

  group('GPX routes through the plan engine and recorder', () {
    // The route's own description says 2.7 mi; its points measure 2.57 mi
    // including ~380 m of side-to-side GPS jitter, and 2.25 mi end to end
    // on a nearly straight avenue. A clean measure lands in between.
    test('04 city drive with red lights: one trip, about 2.4 mi', () async {
      final trips =
          await _replay('test_routes/normal/04_city_drive_red_lights.gpx');
      expect(trips, hasLength(1));
      expect(trips.single.distanceMeters / 1609.344, inInclusiveRange(2.25, 2.5));
      expect(trips.single.topSpeedMps! / _mph, closeTo(25, 4));
    });

    test('a trip ends at the route\'s last point, not 10 min later',
        () async {
      const route = 'test_routes/normal/09_sustained_65mph.gpx';
      final trip = (await _replay(route)).single;
      final pts = _readGpx(route);
      expect(trip.endedAt.toUtc(), pts.last.$3.toUtc());
      expect(trip.duration, pts.last.$3.difference(pts.first.$3));
    });

    test('05 drive with a 4 min gas stop: one trip', () async {
      final trips =
          await _replay('test_routes/edge_cases/05_drive_with_gas_stop.gpx');
      expect(trips, hasLength(1));
    });

    // The description says "steady 40 mph"; the points themselves hold
    // about 45 mph. What matters: the 95 mph burst and the 500 m jump
    // don't count.
    test('07 GPS spikes: top speed is the steady ~45 mph, not 95', () async {
      final trips =
          await _replay('test_routes/edge_cases/07_drive_gps_spikes.gpx');
      expect(trips, hasLength(1));
      expect(trips.single.topSpeedMps! / _mph, closeTo(45, 3));
    });

    test('08 driveway shuffle: no trip', () async {
      final trips =
          await _replay('test_routes/edge_cases/08_driveway_shuffle.gpx');
      expect(trips, isEmpty);
    });

    test('09 sustained 65 mph: top speed about 65', () async {
      final trips = await _replay('test_routes/normal/09_sustained_65mph.gpx');
      expect(trips, hasLength(1));
      expect(trips.single.topSpeedMps! / _mph, closeTo(65, 4));
      // Described as "about 4 mi"; the points measure 5.56 mi.
      expect(trips.single.distanceMeters / 1609.344, closeTo(5.5, 0.3));
    });

    test('charging (every reading kept) measures the same as battery',
        () async {
      for (final route in [
        'test_routes/normal/04_city_drive_red_lights.gpx',
        'test_routes/normal/09_sustained_65mph.gpx',
      ]) {
        final battery = (await _replay(route)).single;
        final charging = (await _replay(route, charging: true)).single;
        expect(charging.distanceMeters,
            closeTo(battery.distanceMeters, battery.distanceMeters * 0.05),
            reason: route);
        expect(charging.topSpeedMps,
            closeTo(battery.topSpeedMps!, 2 * _mph), reason: route);
      }
    });

    test('shared paths stay small', () async {
      final trips = await _replay('test_routes/normal/09_sustained_65mph.gpx');
      final content = trips.single.toMessageContent().toString();
      expect(trips.single.path.length, lessThan(100));
      expect(content.length, lessThan(10000));
    });
  });

  group('NativeDriveTrails.geoJsonFor', () {
    Trip ended(Duration ago, {String user = '@a:x'}) {
      final end = _t0.subtract(ago);
      return Trip(
        id: 'trip-${ago.inMinutes}',
        userId: user,
        startedAt: end.subtract(const Duration(minutes: 10)),
        endedAt: end,
        distanceMeters: 3000,
        topSpeedMps: 15,
        path: [
          PathPoint(40.75, -73.98, end.subtract(const Duration(minutes: 10))),
          PathPoint(40.76, -73.97, end),
        ],
      );
    }

    test('shows drives that ended in the last 15 minutes', () {
      final data = NativeDriveTrails.geoJsonFor([
        ended(const Duration(minutes: 2)),
        ended(const Duration(minutes: 14)),
        ended(const Duration(minutes: 16)),
      ], _t0);
      final features = data['features'] as List;
      // Two trips, each a line plus a start dot.
      expect(features, hasLength(4));
      final line = features.first as Map;
      expect(line['geometry']['type'], 'LineString');
      // GeoJSON is [lng, lat].
      expect(line['geometry']['coordinates'].first, [-73.98, 40.75]);
      final dot = features[1] as Map;
      expect(dot['geometry']['type'], 'Point');
      expect(dot['geometry']['coordinates'], [-73.98, 40.75]);
    });

    test('nothing to show is an empty collection', () {
      final data = NativeDriveTrails.geoJsonFor(const [], _t0);
      expect(data['type'], 'FeatureCollection');
      expect(data['features'], isEmpty);
    });
  });
}
