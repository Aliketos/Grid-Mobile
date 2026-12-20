import 'dart:math' as math;

import 'trip_models.dart';

/// Trip numbers from the plan ("Driving: trips, recording and stats").
/// Pure Dart, unit-tested.
class TripMath {
  TripMath._();

  /// Points less accurate than this are dropped before stats.
  static const maxAccuracyMeters = 30.0;

  /// A jump implying more than this (about 120 mph) is a bad reading.
  static const maxSpeedMps = 53.6;

  /// Top speed must be held at least this long.
  static const sustainFor = Duration(seconds: 5);

  /// Trips shorter than this (0.3 mi) are driveway shuffles: discarded.
  static const minTripMeters = 482.8;

  /// Path simplification: drop points closer than this to the line.
  static const simplifyToleranceMeters = 15.0;

  /// Most points a shared path may have.
  static const maxPathPoints = 1500;

  /// Drops inaccurate readings and impossible jumps. Input in time order.
  static List<TripPoint> clean(List<TripPoint> points) {
    final out = <TripPoint>[];
    for (final p in points) {
      if (!p.lat.isFinite || !p.lng.isFinite) continue;
      if (p.accuracy > maxAccuracyMeters) continue;
      if (out.isNotEmpty) {
        final prev = out.last;
        final secs = p.at.difference(prev.at).inMilliseconds / 1000.0;
        if (secs <= 0) continue;
        final m = haversineMeters(prev.lat, prev.lng, p.lat, p.lng);
        if (m / secs > maxSpeedMps) continue;
      }
      out.add(p);
    }
    return out;
  }

  /// Distance only counts once the car is this far from the last counted
  /// point, so GPS jitter between close readings (charging: every reading
  /// is kept) doesn't add up to phantom distance.
  static const minStepMeters = 25.0;

  /// Distance along the path, measured between points at least
  /// [minStepMeters] apart, plus the final stretch to the last point.
  static double distanceMeters(List<TripPoint> clean) {
    if (clean.length < 2) return 0;
    var total = 0.0;
    var anchor = clean.first;
    for (var i = 1; i < clean.length; i++) {
      final p = clean[i];
      final m = haversineMeters(anchor.lat, anchor.lng, p.lat, p.lng);
      if (m >= minStepMeters || i == clean.length - 1) {
        total += m;
        anchor = p;
      }
    }
    return total;
  }

  /// Highest speed held for [sustainFor] across at least 2 readings:
  /// for every run of readings spanning 5+ s, the run's lowest speed;
  /// the answer is the best of those. A one-reading spike never counts.
  /// Null when no such run exists (too few readings with a speed).
  static double? topSpeedMps(List<TripPoint> clean) {
    final pts = clean.where((p) => p.hasSpeed).toList();
    double? best;
    var j = 0;
    for (var i = 0; i < pts.length; i++) {
      // Shortest run starting at i that spans the sustain time.
      if (j < i) j = i;
      while (j < pts.length && pts[j].at.difference(pts[i].at) < sustainFor) {
        j++;
      }
      if (j >= pts.length) break;
      var low = double.infinity;
      for (var k = i; k <= j; k++) {
        low = math.min(low, pts[k].speed);
      }
      if (best == null || low > best) best = low;
    }
    return best;
  }

  /// Douglas-Peucker: keeps the points that give the path its shape.
  static List<TripPoint> simplify(List<TripPoint> pts,
      {double toleranceMeters = simplifyToleranceMeters}) {
    if (pts.length <= 2) return List.of(pts);
    final keep = List<bool>.filled(pts.length, false);
    keep[0] = true;
    keep[pts.length - 1] = true;
    final stack = <(int, int)>[(0, pts.length - 1)];
    while (stack.isNotEmpty) {
      final (a, b) = stack.removeLast();
      var maxD = 0.0;
      var idx = -1;
      for (var i = a + 1; i < b; i++) {
        final d = _distToSegment(pts[i], pts[a], pts[b]);
        if (d > maxD) {
          maxD = d;
          idx = i;
        }
      }
      if (idx != -1 && maxD > toleranceMeters) {
        keep[idx] = true;
        stack.add((a, idx));
        stack.add((idx, b));
      }
    }
    return [
      for (var i = 0; i < pts.length; i++)
        if (keep[i]) pts[i],
    ];
  }

  /// Simplified path for sharing, loosened until it fits [maxPathPoints].
  static List<TripPoint> sharedPath(List<TripPoint> clean) {
    var tol = simplifyToleranceMeters;
    var out = simplify(clean, toleranceMeters: tol);
    while (out.length > maxPathPoints) {
      tol *= 2;
      out = simplify(clean, toleranceMeters: tol);
    }
    return out;
  }

  /// Builds a trip from recorded points, or null if it's too short to keep
  /// (under 0.3 mi) or has no usable points.
  static Trip? build({
    required String id,
    required String userId,
    required List<TripPoint> points,
  }) {
    final sorted = List.of(points)..sort((a, b) => a.at.compareTo(b.at));
    final c = clean(sorted);
    if (c.length < 2) return null;
    final dist = distanceMeters(c);
    if (dist < minTripMeters) return null;
    return Trip(
      id: id,
      userId: userId,
      startedAt: c.first.at,
      endedAt: c.last.at,
      distanceMeters: dist,
      topSpeedMps: topSpeedMps(c),
      path: [for (final p in sharedPath(c)) PathPoint(p.lat, p.lng, p.at)],
    );
  }

  /// Monday 00:00 (local) of the week containing [t]. Weeks run Monday to
  /// Sunday.
  static DateTime weekStart(DateTime t) {
    final local = t.toLocal();
    final day = DateTime(local.year, local.month, local.day);
    return DateTime(day.year, day.month, day.day - (day.weekday - 1));
  }

  /// Meters from [p] to the segment [a]-[b], on a flat local projection
  /// (fine at trip scale).
  static double _distToSegment(TripPoint p, TripPoint a, TripPoint b) {
    const mPerDegLat = 111320.0;
    final mPerDegLng = mPerDegLat * math.cos(a.lat * math.pi / 180.0);
    final ax = 0.0, ay = 0.0;
    final bx = (b.lng - a.lng) * mPerDegLng, by = (b.lat - a.lat) * mPerDegLat;
    final px = (p.lng - a.lng) * mPerDegLng, py = (p.lat - a.lat) * mPerDegLat;
    final dx = bx - ax, dy = by - ay;
    final len2 = dx * dx + dy * dy;
    var t = len2 == 0 ? 0.0 : ((px - ax) * dx + (py - ay) * dy) / len2;
    t = t.clamp(0.0, 1.0);
    final cx = ax + t * dx, cy = ay + t * dy;
    return math.sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy));
  }
}

/// One Monday-to-Sunday week of trips, for the driving report.
class TripWeek {
  TripWeek(this.start, this.trips);

  /// Monday 00:00 local.
  final DateTime start;

  /// Newest first.
  final List<Trip> trips;

  int get drives => trips.length;
  double get totalMeters =>
      trips.fold(0.0, (sum, t) => sum + t.distanceMeters);
  double? get topSpeedMps {
    double? best;
    for (final t in trips) {
      final s = t.topSpeedMps;
      if (s != null && (best == null || s > best)) best = s;
    }
    return best;
  }

  /// Groups [trips] by the week they started in, newest week first. The
  /// current week is always included (it may be empty) so "This week"
  /// shows even before the first drive.
  static List<TripWeek> group(List<Trip> trips, DateTime now) {
    final byWeek = <DateTime, List<Trip>>{};
    byWeek[TripMath.weekStart(now)] = [];
    for (final t in trips) {
      byWeek.putIfAbsent(TripMath.weekStart(t.startedAt), () => []).add(t);
    }
    final weeks = byWeek.entries
        .map((e) => TripWeek(
            e.key, e.value..sort((a, b) => b.startedAt.compareTo(a.startedAt))))
        .toList()
      ..sort((a, b) => b.start.compareTo(a.start));
    return weeks;
  }
}
