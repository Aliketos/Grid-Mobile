import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

import '../location/location_update.dart';
import '../location/plan_reading_level.dart';
import 'trip_math.dart';
import 'trip_models.dart';

/// Finished trips in this isolate (the app), for RoomService to send.
class TripEvents {
  TripEvents._();
  static final StreamController<Trip> _finished =
      StreamController<Trip>.broadcast();
  static Stream<Trip> get finished => _finished.stream;
  static void add(Trip trip) => _finished.add(trip);
}

/// Owner id used for this phone's own trips in local storage.
const selfTripUserId = 'self';

/// Where trips and their points are kept (SQLite in the app, memory in
/// tests). See TripRepository.
abstract class TripStore {
  Future<void> addPoint(String tripId, TripPoint p);
  Future<List<TripPoint>> points(String tripId);
  Future<void> deletePoints(String tripId);
  Future<void> saveTrip(Trip trip);
  Future<void> deleteTrip(String userId, String tripId);
  Future<Trip?> latestTrip(String userId);
}

/// Records this phone's drives, driven by the plan's drive start/end
/// events ([PlanDriveDetector]).
///
/// Runs in both the app and the killed-app handler, like [PlanEngine]:
/// all state is kept in SharedPreferences and the store, never in memory,
/// so a drive started with the app open can finish while it's killed.
///
/// Plan rules:
/// - On battery, a point about every 50 m; charging, every reading.
/// - The reading just before the drive was noticed (within 6 min) is the
///   trip's starting point, so the trail starts where the car did.
/// - A trip ends where and when the car stopped ([PlanDecision.stoppedAt]),
///   not when the end was noticed (10 min parked or 2 min walking later),
///   so durations aren't padded. Readings after the stop are left out.
/// - A new drive starting within 10 min of the last trip's stop time
///   (however it ended: parked, walked away, or silent) continues that trip
///   (gas stop): same id, so the re-upload replaces it on other phones.
/// - Trips under 0.3 mi are discarded.
class TripRecorder {
  TripRecorder(this.store, this.prefs, {DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final TripStore store;
  final SharedPreferences prefs;
  final DateTime Function() _clock;

  static const prefsKey = 'trip_recorder_state';
  static const pointSpacingMeters = 50.0;
  static const mergeGap = Duration(minutes: 10);
  static const startFixMaxAge = Duration(minutes: 6);

  /// Recent readings kept during a drive to find the stop point later:
  /// long enough to reach back past the 10-min parked wait, one reading
  /// per [recentSpacing] (plus every moving/still change).
  static const recentWindow = Duration(minutes: 12);
  static const recentSpacing = Duration(seconds: 15);

  /// The trip being recorded, if any.
  String? get activeTripId => _state()['active'] as String?;

  /// Feed every location reading, after the drive event for it (if any)
  /// has gone to [onDriveEvent].
  Future<void> onFix(LocationUpdate fix) async {
    if (!fix.latitude.isFinite || !fix.longitude.isFinite) return;
    final s = _state();
    final point = TripPoint(
      at: fix.timestamp,
      lat: fix.latitude,
      lng: fix.longitude,
      speed: fix.speed > 0 ? fix.speed : (fix.speed == 0 ? 0 : -1),
      accuracy: fix.accuracy,
      heading: fix.heading,
    );
    final active = s['active'] as String?;
    if (active != null) {
      final last = _point(s['lastRec']);
      final charging = fix.isCharging == true;
      if (last == null ||
          charging ||
          haversineMeters(last.lat, last.lng, point.lat, point.lng) >=
              pointSpacingMeters) {
        await store.addPoint(active, point);
        s['lastRec'] = point.toJson();
      }
      s['recent'] = _withRecent(s['recent'], point, fix.isMoving);
    }
    s['lastFix'] = point.toJson();
    await _save(s);
  }

  /// Returns a finished trip to upload, or null. That's normally on
  /// [PlanDriveEvent.ended]; on [PlanDriveEvent.started] it's an old trip
  /// that never got its end (plan rules switched off mid-drive) and is
  /// closed first.
  ///
  /// [stoppedAt] (with [PlanDriveEvent.ended]): when the car stopped; the
  /// trip ends there. Without it the trip ends at the last reading.
  Future<Trip?> onDriveEvent(PlanDriveEvent event,
      {DateTime? stoppedAt}) async {
    switch (event) {
      case PlanDriveEvent.started:
        return _start();
      case PlanDriveEvent.ended:
        return _finish(stoppedAt: stoppedAt);
    }
  }

  /// A recording with no reading for this long is abandoned.
  static const staleAfter = Duration(minutes: 10);

  Future<Trip?> _start() async {
    final s = _state();
    final now = _clock();
    Trip? closed;
    if (s['active'] != null) {
      final lastFix = _point(s['lastFix']);
      if (lastFix != null && now.difference(lastFix.at) < staleAfter) {
        return null; // already recording this drive
      }
      // Closed late: it ends at its last reading, long before now, so the
      // new drive doesn't merge into it.
      closed = await _finish();
      return _startNew(_state(), now, closed);
    }
    return _startNew(s, now, null);
  }

  Future<Trip?> _startNew(
      Map<String, dynamic> s, DateTime now, Trip? closed) async {
    final last = await store.latestTrip(selfTripUserId);
    // The trip's end is the car's stop time (see _finish).
    if (last != null && now.difference(last.endedAt) <= mergeGap) {
      // Gas stop: carry on with the same trip.
      s['active'] = last.id;
      s['lastRec'] = null;
      s['recent'] = null;
      await _save(s);
      print('[Trip] continuing trip ${last.id}');
      return closed;
    }
    final id = '${now.millisecondsSinceEpoch}-'
        '${math.Random().nextInt(1 << 30).toRadixString(36)}';
    s['active'] = id;
    s['lastRec'] = null;
    s['recent'] = null;
    final before = _point(s['lastFix']);
    if (before != null &&
        now.difference(before.at) <= startFixMaxAge &&
        !now.difference(before.at).isNegative) {
      await store.addPoint(id, before);
      s['lastRec'] = before.toJson();
    }
    await _save(s);
    print('[Trip] recording $id');
    return closed;
  }

  Future<Trip?> _finish({DateTime? stoppedAt}) async {
    final s = _state();
    final id = s['active'] as String?;
    if (id == null) return null;
    // The stop point: the last reading at or before the stop (it may be
    // past the last 50 m point). Without a stop time, the last reading.
    final lastFix = _point(s['lastFix']);
    final lastRec = _point(s['lastRec']);
    TripPoint? end;
    if (stoppedAt == null) {
      end = lastFix;
    } else {
      final candidates = [
        ..._recentPoints(s['recent']),
        if (lastFix != null) lastFix,
      ].where((p) => !p.at.isAfter(stoppedAt));
      for (final p in candidates) {
        if (end == null || p.at.isAfter(end.at)) end = p;
      }
    }
    if (end != null && (lastRec == null || end.at.isAfter(lastRec.at))) {
      await store.addPoint(id, end);
    }
    s['active'] = null;
    s['lastRec'] = null;
    s['recent'] = null;
    await _save(s);

    var points = await store.points(id);
    if (stoppedAt != null) {
      // Readings after the stop (parked jitter, the walk away) aren't
      // part of the drive.
      points = [
        for (final p in points)
          if (!p.at.isAfter(stoppedAt)) p
      ];
    }
    final trip = TripMath.build(
      id: id,
      userId: selfTripUserId,
      points: points,
    );
    if (trip == null) {
      await store.deletePoints(id);
      await store.deleteTrip(selfTripUserId, id);
      print('[Trip] $id discarded (under 0.3 mi or no good readings)');
      return null;
    }
    await store.saveTrip(trip);
    print('[Trip] $id saved: ${trip.distanceMeters.round()} m, '
        '${trip.duration.inMinutes} min');
    return trip;
  }

  Map<String, dynamic> _state() {
    final raw = prefs.getString(prefsKey);
    if (raw == null) return {};
    try {
      return Map<String, dynamic>.from(jsonDecode(raw) as Map);
    } catch (_) {
      return {};
    }
  }

  Future<void> _save(Map<String, dynamic> s) =>
      prefs.setString(prefsKey, jsonEncode(s));

  /// Adds [p] to the recent-readings list: one per [recentSpacing], plus
  /// any reading where moving/still changed, trimmed to [recentWindow].
  static List<Map<String, dynamic>> _withRecent(
      Object? raw, TripPoint p, bool isMoving) {
    final list = <Map<String, dynamic>>[
      if (raw is List)
        for (final e in raw)
          if (e is Map) Map<String, dynamic>.from(e),
    ];
    if (list.isNotEmpty) {
      final last = list.last;
      final lastAt = _point(last['p'])?.at;
      final changed = last['m'] != isMoving;
      if (lastAt != null &&
          !changed &&
          p.at.difference(lastAt) < recentSpacing) {
        return list;
      }
    }
    list.add({'p': p.toJson(), 'm': isMoving});
    final cutoff = p.at.subtract(recentWindow);
    list.removeWhere((e) {
      final at = _point(e['p'])?.at;
      return at == null || at.isBefore(cutoff);
    });
    return list;
  }

  static List<TripPoint> _recentPoints(Object? raw) => [
        if (raw is List)
          for (final e in raw)
            if (e is Map && _point(e['p']) != null) _point(e['p'])!,
      ];

  static TripPoint? _point(Object? j) =>
      j is Map ? TripPoint.fromJson(Map<String, dynamic>.from(j)) : null;
}
